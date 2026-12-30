#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# shellcheck disable=SC2015  # intentional: the ok/bad lines are not an if-then-else
# Checks kas_clone_depth() of _kas_runtime_args.sh: which value of KAS_CLONE_DEPTH a kas run gets. No kas, no network.
# Usage: ci/scripts/clone-depth_test.sh [file]
set -u
f="${1:-$(dirname "$0")/_kas_runtime_args.sh}"; fail=0
blk="$(sed -n '/^# --- begin clone depth/,/^# --- end clone depth/p' "$f")"
[ -n "$blk" ] || { echo "FAIL  no clone depth block in $f" >&2; exit 1; }
ok() { echo "ok    $1"; }; bad() { echo "FAIL  $1" >&2; fail=1; }

# depth [VAR=value ...]: run the block in a clean environment and print the resulting KAS_CLONE_DEPTH ("unset" if none)
depth() { env -i PATH="$PATH" "$@" bash -c "$blk"$'\nkas_clone_depth; echo "${KAS_CLONE_DEPTH-unset}"'; }

[ "$(depth CI=true)" = 1 ] && ok "CI=true: depth 1" || bad "CI=true did not give depth 1"
[ "$(depth)" = unset ] && ok "outside CI: nothing is set" || bad "outside CI a depth was set"
[ "$(depth CI=true AGL_GIT_MIRROR=1)" = unset ] && ok "with the git mirror: nothing is set (plain HTTP cannot serve a shallow request)" || bad "depth set with the git mirror"
# fetch.sh unsets AGL_GIT_MIRROR but keeps KAS_PREMIRRORS for its kas run: that is still the mirror (the nightly of 2026-12-29 failed here)
[ "$(depth CI=true KAS_PREMIRRORS=x)" = unset ] && ok "with KAS_PREMIRRORS only (fetch mode): nothing is set" || bad "depth set although KAS_PREMIRRORS is set"
[ "$(depth CI=true KAS_CLONE_DEPTH=0)" = 0 ] && ok "KAS_CLONE_DEPTH=0 of the caller wins (full clones)" || bad "the caller's 0 was overwritten"
[ "$(depth CI=true KAS_CLONE_DEPTH=5)" = 5 ] && ok "KAS_CLONE_DEPTH=5 of the caller wins" || bad "the caller's 5 was overwritten"
[ "$(depth CI=false)" = unset ] && ok "CI=false: nothing is set" || bad "CI=false set a depth"
# the fallback of kas_checkout runs kas_run without AGL_GIT_MIRROR: it gets depth 1 again
[ "$(env -i PATH="$PATH" CI=true AGL_GIT_MIRROR=1 bash -c "$blk"$'\nkas_clone_depth; unset AGL_GIT_MIRROR; kas_clone_depth; echo "${KAS_CLONE_DEPTH-unset}"')" = 1 ] && ok "the fallback without the mirror gets depth 1" || bad "the fallback did not get depth 1"
# kas_run calls it
grep -q '^  kas_clone_depth' "$f" && ok "kas_run calls kas_clone_depth" || bad "kas_run does not call kas_clone_depth"

[ "$fail" -eq 0 ] && echo "all tests passed" || { echo "$fail"; exit 1; }
