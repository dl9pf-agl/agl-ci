#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Start the pull-through cache for the agl-ci images (zot container). PREPARED, NOT ACTIVE: nothing calls this script yet, and
# no build points at the cache (chapter 15, M8 and M9).
#
# What it does: zot answers a pull of dl9pf-agl/agl-ci/<image> from its own disk. The first pull of an image that it does not
# hold is fetched from ghcr.io, stored, and served; every later pull stays inside this network (10 Gbit). The images are
# pinned by digest, so the cache cannot change their content: the client checks the digest. It is READ-ONLY for everybody
# (zot.json: anonymous read, no write policy; only the sync of zot itself writes) and serves only the prefix
# dl9pf-agl/agl-ci/ (it is no open proxy for ghcr.io).
#
#   kit/registry/run.sh      env: REGISTRY_ROOT (storage on the host; default /srv/agl-permanent/registry, owned by uid 65532)
#                            REGISTRY_BIND (the ONE address to listen on; default 127.0.0.1; set the internal address of the
#                            download server). It publishes IPv4 only: check IPv6 and the firewall before you widen it.
#                            PORT (5000) ENGINE (docker) REGISTRY_NAME (agl-registry; another name lets a test run next to the
#                            real one) ZOT_IMAGE (pinned below; bump by PR)
#
# Flow: 1. root (the storage is owned by the container user)  2. storage folder  3. replace the old container  4. start
set -euo pipefail
[ "$(id -u)" = 0 ] || exec sudo -E "$0" "$@"
here="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
# The settings of this host (REGISTRY_BIND=..., PORT=...), so that a rerun keeps them. The file WINS over the environment;
# delete it to go back to 127.0.0.1. No address is written in this repository.
# shellcheck source=/dev/null
[ ! -r /etc/agl-registry/registry.env ] || . /etc/agl-registry/registry.env
ROOT="${REGISTRY_ROOT:-/srv/agl-permanent/registry}"; PORT="${PORT:-5000}"; BIND="${REGISTRY_BIND:-127.0.0.1}"
E="${ENGINE:-docker}"; NAME="${REGISTRY_NAME:-agl-registry}"
# zot v2.1.24, the variant that runs as uid 65532 (not root). The digest is the one that was tested (2026-12-29).
IMAGE="${ZOT_IMAGE:-ghcr.io/project-zot/zot-linux-amd64:v2.1.24-nonroot@sha256:5c28eb570d00ed949e740bc4cfde4ee596e65f88322c8027d115fdc8179a0635}"
install -d -m 0750 -o 65532 -g 65532 "$ROOT"
"$E" rm -f "$NAME" >/dev/null 2>&1 || true
"$E" run -d --name "$NAME" --restart unless-stopped -p "$BIND:$PORT:5000" \
  --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
  -v "$here/zot.json:/etc/zot/config.json:ro" -v "$ROOT:/var/lib/zot" "$IMAGE" >/dev/null
echo "registry up: $BIND:$PORT (logs: $E logs $NAME). Fill it with kit/registry/warm.sh."
