#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Start the LAVA agent containers on a TRUSTED build host (agl-ci chapter 21). They test the nightly images of the cache and
# write the results beside them; the download server pulls those like any new file.
#   sudo kit/lava/run.sh                start (or replace) the containers
#   sudo kit/lava/run.sh stop           remove them
#
# Settings: a variable of the environment wins over the same key in the settings file (kit/lava/agent.env.example).
#   LAVA_ENV           default /etc/agl-lava/agent.env: the settings file of this host (owner root, not writable by others)
#   LAVA_ARTIFACT_URL  REQUIRED for a start: the download server as the LAVA lab reaches it (nightly/ lies below it). It is a
#                      setting of the host and is never committed
#   LAVA_SLOTS         number of containers, 1 to 9, default 2
#   LAVA_LAB           default /etc/agl-lava/lab.toml (url, username, token): owner uid 1001, mode 0400 or 0600, in a folder of
#                      root that nobody else can enter
#   CACHE_DIR          default: the one of the runner settings, else /srv/agl-cache
#   LAVA_IMAGE         default: the signed lava image pinned in kit/lava/image.digest, verified with cosign before use
#
# Why a script of its own: the agents are long-running services of one host, not part of a runner slot, so that no workflow
# code runs in a container that holds the lab token.
# Failure: every check stops the script before a container is changed; a failed start leaves the agents already started.
#
# Flow, in the order it runs:
#   0. become root; "stop" removes the agents and ends here
#   1. refuse an untrusted host, and a host whose build jobs run in privileged sidecars (they could read the token)
#   2. read and check the settings and the lab file; the lab file is never read here
#   3. the image: LAVA_IMAGE as given, else the pinned digest after its signature is verified
#   4. remove the old agl-lava containers and start the new ones, without privileges and with a read-only root file system
# stop at the first error, unset variable or failed pipe: a half-checked start is worse than none
set -euo pipefail
# root is needed for Docker and to look at the root-only folder of the lab file
[ "$(id -u)" = 0 ] || exec sudo -E "$0" "$@"
here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
envf="${AGL_ROOT:-}/etc/agl-runner/runner.env"   # AGL_ROOT is for kit/lava/run_test.sh only
# die: stop with a message. stored: one setting of the runner settings (the file holds a token, so only single keys are read).
# agents: the names of our containers, running or not; never anything else.
die() { echo "lava: $*" >&2; exit 1; }
stored() { sed -n "s/^$1=//p" "$envf" 2>/dev/null || true; }
# setting KEY: the value of a key of the settings file, empty when the file or the key is missing. Single keys only; the file
# is never sourced, so that nothing in it can run.
setting() { sed -n "s/^$1=//p" "$settings" 2>/dev/null | head -n 1 || true; }
agents() { docker ps -a --format '{{.Names}}' | grep -x 'agl-lava[1-9]' || true; }

# "stop" only removes the containers and needs none of the checks below; any other word is a mistake.
case "${1:-}" in
  "") ;;
  stop) for n in $(agents); do docker rm -f "$n" >/dev/null; echo "removed $n"; done; exit 0 ;;
  *) die "usage: run.sh [stop]" ;;
esac

# 1. Who may run the agents.
[ "$(stored POOL)" = trusted ] || die "only a trusted build host runs the agents (POOL in $envf)"
[ "$(stored SIDECAR_RUNTIME)" = sysbox-runc ] ||
  die "build jobs run in privileged sidecars here and could read the token: move to Sysbox first (chapter 20)"

# 2. Settings and the lab file. The URL is where the LAB downloads the images, so it is a host setting and never committed: it
#    comes from the environment or from the settings file. A file that others can change could send the lab to another server.
settings="${LAVA_ENV:-/etc/agl-lava/agent.env}"
if [ -e "$settings" ]; then
  [ -f "$settings" ] && [ ! -L "$settings" ] || die "$settings must be a plain file"
  case "$(stat -c '%u %a' "$settings")" in "0 400"|"0 600"|"0 640"|"0 644") ;; *) die "$settings must belong to root and not be writable by others" ;; esac
fi
url="${LAVA_ARTIFACT_URL:-$(setting LAVA_ARTIFACT_URL)}"
re='^https?://[][A-Za-z0-9._:/-]+$'   # no "@": a user or password does not belong in it
[[ "$url" =~ $re ]] || die "set LAVA_ARTIFACT_URL (environment or $settings) to the http(s) address of the download server, no user in it"
slots="${LAVA_SLOTS:-$(setting LAVA_SLOTS)}"; slots="${slots:-2}"
[[ "$slots" =~ ^[1-9]$ ]] || die "LAVA_SLOTS must be 1 to 9: $slots"
cache="${CACHE_DIR:-$(stored CACHE_DIR)}"; cache="${cache:-/srv/agl-cache}"
[ -d "$cache/nightly" ] || die "no nightly area $cache/nightly"
lab="${LAVA_LAB:-/etc/agl-lava/lab.toml}"
[ -f "$lab" ] && [ ! -L "$lab" ] || die "no lab file $lab (url, username, token)"
# Owner and mode only: the agent (uid 1001) must read the file, nobody else, and the folder keeps other users out.
case "$(stat -c '%u %a' "$lab")" in "1001 400"|"1001 600") ;; *) die "$lab must belong to uid 1001 with mode 0400" ;; esac
case "$(stat -c '%u %a' "$(dirname "$lab")")" in "0 700"|"0 500") ;; *) die "$(dirname "$lab") must belong to root with mode 0700" ;; esac

# 3. The image. LAVA_IMAGE is for trials with another image and is NOT verified; the normal way takes the digest pinned in
#    this checkout and starts it only if cosign confirms that our images workflow signed exactly that digest.
image="${LAVA_IMAGE:-}"
if [ -z "$image" ]; then
  # shellcheck source=../../policy/project.env disable=SC1091
  . "$here/../../policy/project.env"
  digest="$(tr -d '[:space:]' < "$here/image.digest" 2>/dev/null || true)"
  [ -n "$digest" ] || die "kit/lava/image.digest is missing or empty: publish the lava image first, then pin its digest"
  image="$REGISTRY/$PROJECT_REPO/lava@$digest"
  cosign verify --certificate-identity-regexp "$CI_IDENTITY_REGEXP" --certificate-oidc-issuer "$OIDC_ISSUER" "$image" >/dev/null ||
    die "the signature of $image does not verify"
  echo "verified: $image"
fi
docker pull -q "$image" >/dev/null

# 4. Replace the containers. An agent that is replaced during a submit reports "error" for that image (chapter 21).
for n in $(agents); do docker rm -f "$n" >/dev/null; done
# What each option is for:
#   --restart unless-stopped     the agents come back after a reboot
#   --network agl-lava           a network of their own: no job container shares it
#   --user 1001:1001             the owner of the result folders and of the lab file
#   --read-only, --tmpfs /tmp    nothing can be changed in the container; lavacli's configuration (with the token) stays in memory
#   --cap-drop ALL, no-new-privileges, --memory   it needs no privilege and little memory
#   the two mounts               the nightly area (results are written there) and the lab file, read-only
docker network inspect agl-lava >/dev/null 2>&1 || docker network create agl-lava >/dev/null
for i in $(seq 1 "$slots"); do
  docker run -d --name "agl-lava$i" --restart unless-stopped --network agl-lava --user 1001:1001 \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --memory 1g \
    -v "$cache/nightly:/nightly" -v "$lab:/etc/agl-lava/lab.toml:ro" \
    -e AGL_LAVA_NIGHTLY=/nightly -e AGL_LAVA_ARTIFACT_URL="$url" "$image" >/dev/null
done
echo "lava agents up: $slots (logs: docker logs agl-lava1; stop: $0 stop)"
