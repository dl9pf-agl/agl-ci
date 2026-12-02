#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Checks kit/lava/run.sh with stub commands (no container is started): a good host, every refusal, stop, and that the lab file
# is never read. Usage: kit/lava/run_test.sh
#
# How: the script is copied into a throw-away tree; id, cosign, stat and docker are replaced by one stub. A "host" is a folder
# with its own runner settings, lab file and nightly area. A case runs the script and compares its exit status and the calls it
# made. A failed case prints the script's output; the test exits 1 if any case failed.
set -u
src="$(cd "$(dirname "$0")/../.." && pwd)"; fail=0; t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
mkdir -p "$t/repo/kit/lava" "$t/repo/policy" "$t/bin"
cp "$src/kit/lava/run.sh" "$t/repo/kit/lava/"; cp "$src/policy/project.env" "$t/repo/policy/"
# One stub plays id, cosign, stat and docker: it records changing calls in $H/calls; variables of a test change its answers.
cat > "$t/bin/stub" <<'EOS'
#!/bin/bash
case "${0##*/}" in
  id) echo 0 ;;
  cosign) echo "cosign $*" >> "$H/calls"; [ -z "${BAD_SIG:-}" ] ;;
  stat) case "${*: -1}" in *.toml) echo "${FILE_STAT:-1001 400}" ;; *.env) echo "${ENV_STAT:-0 600}" ;; *) echo "${DIR_STAT:-0 700}" ;; esac ;;
  docker) case "$1" in
      ps) [ ! -f "$H/old" ] || printf 'agl-lava1\nagl-r1\n' ;;
      network) [ "$2" = create ] && echo "docker $*" >> "$H/calls"; [ "$2" = create ] ;;
      *) echo "docker $*" >> "$H/calls" ;;
    esac ;;
esac
EOS
chmod +x "$t/bin/stub"; for c in id cosign stat docker; do ln -s stub "$t/bin/$c"; done

# host NAME [pool [sidecar runtime]]: a fresh fake host in $h, with a lab file that nobody can read
host() { h="$t/$1"; mkdir -p "$h/etc/agl-runner" "$h/etc/agl-lava" "$h/cache/nightly"; : > "$h/calls"
  printf 'POOL=%s\nSIDECAR_RUNTIME=%s\nCACHE_DIR=%s\n' "${2:-trusted}" "${3-sysbox-runc}" "$h/cache" > "$h/etc/agl-runner/runner.env"
  echo 'token = "do-not-show"' > "$h/etc/agl-lava/lab.toml"; chmod 000 "$h/etc/agl-lava/lab.toml"; rm -f "$t/repo/kit/lava/image.digest"; }
# result [VAR=value ...]: run the script on the fake host and print its exit status; $arg, when set, is its argument
result() { env "$@" PATH="$t/bin:$PATH" H="$h" AGL_ROOT="$h" LAVA_LAB="$h/etc/agl-lava/lab.toml" LAVA_ENV="$h/etc/agl-lava/agent.env" bash "$t/repo/kit/lava/run.sh" ${arg:+"$arg"} > "$h/out" 2>&1; echo $?; }
# check NAME GOT WANT: one line per case, with the output of the script when it fails. count PATTERN: matching calls.
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: got '$2', want '$3'"; sed 's/^/      /' "$h/out"; fail=1; fi; }
count() { grep -c -- "$1" "$h/calls"; }
u=LAVA_ARTIFACT_URL=https://download.example.org

# A trusted Sysbox host with a pinned digest: the signature is checked and the default two agents start.
host good; echo sha256:abc > "$t/repo/kit/lava/image.digest"
check "a good host: verified and two agents"       "$(result $u) $(count '^cosign verify') $(count 'docker run')" "0 1 2"
# ... each of them with the protective options (a lost option would show here)
check "no privileges, read-only, lab file mounted" "$(count 'read-only --tmpfs /tmp --cap-drop ALL.*lab.toml:ro')" 2
# the token in the lab file appears neither in the output nor in any command line (both files count 0 matches)
check "nothing of the lab file is shown"           "$(grep -c do-not-show "$h/out" "$h/calls" | grep -c ':0')" 2
# A chosen number and an image given by hand: no signature check
host slots; check "LAVA_SLOTS and a given image, no cosign" "$(result $u LAVA_SLOTS=3 LAVA_IMAGE=x) $(count 'docker run') $(count cosign)" "0 3 0"
# A second start replaces the agents and leaves the runner container alone
host old; touch "$h/old"; check "old agents are replaced, other containers stay" "$(result $u LAVA_IMAGE=x) $(count 'rm -f agl-lava1') $(count agl-r1)" "0 1 0"
# "stop" removes the agents only
arg=stop; check "stop removes the agents only"     "$(: > "$h/calls"; result) $(count 'rm -f agl-lava1') $(count agl-r1)" "0 1 0"; unset arg
# The address from the settings file: used when the environment has none; the environment wins; a slot count from the file
host file; echo sha256:abc > "$t/repo/kit/lava/image.digest"; printf 'LAVA_ARTIFACT_URL=https://file.example.org\nLAVA_SLOTS=3\n' > "$h/etc/agl-lava/agent.env"
check "URL and slots from the settings file"       "$(result) $(count 'docker run') $(count 'AGL_LAVA_ARTIFACT_URL=https://file.example.org')" "0 3 3"
check "the environment wins over the file"         "$(result $u) $(count 'AGL_LAVA_ARTIFACT_URL=https://download.example.org')" "0 3"
# Every refusal ends with status 1 and starts nothing. In order: wrong pool; privileged sidecars; address missing or with a
# user (also in the settings file, which must be root's and not writable by others); slot number; lab file or its folder open to others; no digest; signature fails; no place for results.
# refused NAME [VAR=value ...]: run on the current fake host and expect status 1 and no "docker run"
refused() { local name="$1"; shift; check "$name" "$(result "$@") $(count 'docker run')" "1 0"; }
host fork untrusted;     refused "an untrusted host"                 $u LAVA_IMAGE=x
host priv trusted "";    refused "privileged sidecars"               $u LAVA_IMAGE=x
host nourl;              refused "no URL"                            LAVA_IMAGE=x
host userurl;            refused "a user in the URL"                 LAVA_ARTIFACT_URL=https://a@b LAVA_IMAGE=x
host many;               refused "too many slots"                    $u LAVA_IMAGE=x LAVA_SLOTS=20
host open;               refused "a readable lab file"               $u LAVA_IMAGE=x FILE_STAT="0 644"
host opendir;            refused "an open lab folder"                $u LAVA_IMAGE=x DIR_STAT="0 755"
host badenv; echo 'LAVA_ARTIFACT_URL=https://a@b' > "$h/etc/agl-lava/agent.env"; refused "a user in the URL of the file" LAVA_IMAGE=x
host envowner; echo "LAVA_ARTIFACT_URL=https://file.example.org" > "$h/etc/agl-lava/agent.env"; refused "a settings file of another owner" LAVA_IMAGE=x ENV_STAT="1000 600"
host envopen; echo "LAVA_ARTIFACT_URL=https://file.example.org" > "$h/etc/agl-lava/agent.env"; refused "a settings file others can write" LAVA_IMAGE=x ENV_STAT="0 666"
host nodigest;           refused "no pinned digest"                  $u
host badsig; echo sha256:abc > "$t/repo/kit/lava/image.digest"; refused "a bad signature" $u BAD_SIG=1
host nonight; rmdir "$h/cache/nightly"; refused "no nightly area"    $u LAVA_IMAGE=x
exit "$fail"
