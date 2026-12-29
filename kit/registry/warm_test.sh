#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Test kit/registry/warm.sh with a stub curl (no network, no registry): it must ask for the manifest, the .sig and the .att tag of
# builder, runner and lava (nine requests, the right paths), and it must exit 1 when one request fails while still asking the rest.
#   kit/registry/warm_test.sh      Flow: 1. stub curl  2. good run  3. run with one failing request
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; t="$(mktemp -d)"; bad=0
ok() { echo "ok   $1"; }; no() { echo "FAIL $1"; bad=1; }
# The stub logs every URL (last argument) and fails (exit 22, like curl -f) for a URL that matches $STUB_FAIL.
mkdir "$t/bin"
cat > "$t/bin/curl" <<'STUB'
#!/bin/sh
for a; do u="$a"; done
echo "$u" >> "$STUB_LOG"
[ -z "${STUB_FAIL:-}" ] || case "$u" in *"$STUB_FAIL"*) exit 22 ;; esac
STUB
chmod +x "$t/bin/curl"
export PATH="$t/bin:$PATH" STUB_LOG="$t/log" REGISTRY_URL=http://r:1

: > "$t/log"; out="$("$here/warm.sh" 2>&1)"; rc=$?
if [ "$rc" = 0 ]; then ok "good run exits 0"; else no "good run exited $rc: $out"; fi
if [ "$(wc -l < "$t/log")" = 9 ]; then ok "nine requests"; else no "requests: $(wc -l < "$t/log")"; fi
b="$(tr -d '[:space:]' < "$here/../../ci/builder.digest")"
if grep -qx "http://r:1/v2/dl9pf-agl/agl-ci/builder/manifests/$b" "$t/log"; then ok "builder manifest by digest"; else no "builder manifest path"; fi
if grep -qx "http://r:1/v2/dl9pf-agl/agl-ci/builder/manifests/sha256-${b#sha256:}.sig" "$t/log"; then ok "builder .sig tag"; else no ".sig path"; fi
if grep -qx "http://r:1/v2/dl9pf-agl/agl-ci/lava/manifests/sha256-$(tr -d '[:space:]' < "$here/../lava/image.digest" | sed 's/^sha256://').att" "$t/log"; then ok "lava .att tag"; else no ".att path"; fi

: > "$t/log"; out="$(STUB_FAIL=/runner/ "$here/warm.sh" 2>&1)"; rc=$?
if [ "$rc" = 1 ]; then ok "a failing request exits 1"; else no "failing run exited $rc"; fi
if [ "$(wc -l < "$t/log")" = 9 ]; then ok "the other images are still asked"; else no "stopped early: $(wc -l < "$t/log") requests"; fi
if grep -q '^FAIL runner' <<<"$out"; then ok "the failure is named"; else no "no FAIL line: $out"; fi
exit "$bad"
