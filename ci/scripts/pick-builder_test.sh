#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Test ci/scripts/pick-builder.sh with a stub docker (no daemon, no network): no cache gives the original reference, a cache that
# serves the image gives the cache reference with the same path and digest, and every kind of trouble gives the original again.
#   ci/scripts/pick-builder_test.sh      Flow: 1. stub docker  2. one line per case
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; t="$(mktemp -d)"; bad=0
ok() { echo "ok   $1"; }; no() { echo "FAIL $1"; bad=1; }
# The stub logs what it was asked to pull and succeeds, unless STUB_FAIL is set (then it fails like a refused pull).
mkdir "$t/bin"
cat > "$t/bin/docker" <<'STUB'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
[ -z "${STUB_FAIL:-}" ]
STUB
chmod +x "$t/bin/docker"
export PATH="$t/bin:$PATH" STUB_LOG="$t/log"
d=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
ref="ghcr.io/dl9pf-agl/agl-ci/builder@$d"

# pick <env...> -- <reference>: run the script with the given environment; print its stdout.
pick() { : > "$t/log"; env -u AGL_IMAGE_CACHE -u STUB_FAIL "$@"; }

got="$(pick "$here/pick-builder.sh" "$ref" 2>/dev/null)"
if [ "$got" = "$ref" ] && [ ! -s "$t/log" ]; then ok "no cache: the original, docker not asked"; else no "no cache: $got"; fi
got="$(pick AGL_IMAGE_CACHE=c.example:5000 "$here/pick-builder.sh" "$ref" 2>/dev/null)"
if [ "$got" = "c.example:5000/dl9pf-agl/agl-ci/builder@$d" ]; then ok "cache serves: same path and digest below the cache"; else no "cache serves: $got"; fi
if grep -qx "pull -q c.example:5000/dl9pf-agl/agl-ci/builder@$d" "$t/log"; then ok "the pull is by digest"; else no "pull: $(cat "$t/log")"; fi
got="$(pick AGL_IMAGE_CACHE=c.example:5000 STUB_FAIL=1 "$here/pick-builder.sh" "$ref" 2>/dev/null)"
if [ "$got" = "$ref" ]; then ok "a refused pull falls back to ghcr.io"; else no "fallback: $got"; fi
got="$(pick AGL_IMAGE_CACHE=c.example:5000 "$here/pick-builder.sh" "ghcr.io/dl9pf-agl/agl-ci/builder:latest" 2>/dev/null)"
if [ "$got" = "ghcr.io/dl9pf-agl/agl-ci/builder:latest" ] && [ ! -s "$t/log" ]; then ok "a tag (no digest) never goes to the cache"; else no "tag: $got"; fi
# shellcheck disable=SC2016  # the literal text $(id) is a hostile value: it must be ignored, not run
for bad_addr in 'c.example' 'c.example:5000/x' 'a b:5000' '$(id):5000' 'c.example:port'; do
  got="$(pick AGL_IMAGE_CACHE="$bad_addr" "$here/pick-builder.sh" "$ref" 2>/dev/null)"
  if [ "$got" = "$ref" ] && [ ! -s "$t/log" ]; then ok "malformed cache '$bad_addr' is ignored"; else no "malformed '$bad_addr': $got"; fi
done
got="$(pick AGL_IMAGE_CACHE=c.example:5000 "$here/pick-builder.sh" "other.io/x@$d" 2>/dev/null)"
if [ "$got" = "other.io/x@$d" ] && [ ! -s "$t/log" ]; then ok "a reference of another registry is left alone"; else no "other registry: $got"; fi
exit "$bad"
