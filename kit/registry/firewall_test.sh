#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Test kit/registry/firewall.sh with a fake iptables that keeps its chains as files (no root, no real firewall). It checks:
# the chain gets one ACCEPT per address and a DROP, the jump is inserted once at the top of DOCKER-USER and leaves the old rule
# alone, a second run changes nothing, a changed allow file replaces the addresses, a wrong or missing file stops before
# anything is changed, and remove takes the jump and the chain away.
#   kit/registry/firewall_test.sh      Flow: 1. fake iptables  2. each case on a fresh state directory
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; t="$(mktemp -d)"; bad=0
ok() { echo "ok   $1"; }; no() { echo "FAIL $1"; bad=1; }

# The fake keeps chain C as the file $FAKE/C with one rule per line. It knows -N -F -X -A -I(position 1) -C -D -S, which is all
# that firewall.sh uses; -N fails when the chain exists, -C and -D fail when the rule is not there (like the real one).
cat > "$t/iptables" <<'FAKE'
#!/bin/bash
op="$1"; c="$2"; shift 2
f="$FAKE/$c"
case "$op" in
  -N) [ ! -e "$f" ] || exit 1; : > "$f" ;;
  -F) [ -e "$f" ] || exit 1; : > "$f" ;;
  -X) [ -e "$f" ] || exit 1; rm "$f" ;;
  -A) [ -e "$f" ] || exit 1; echo "$*" >> "$f" ;;
  -I) shift; [ -e "$f" ] || exit 1; { echo "$*"; cat "$f"; } > "$f.n"; mv "$f.n" "$f" ;;
  -C) grep -Fxq -- "$*" "$f" ;;
  -D) grep -Fxq -- "$*" "$f" || exit 1; awk -v r="$*" '$0 == r && !d { d = 1; next } { print }' "$f" > "$f.n"; mv "$f.n" "$f" ;;
  -S) cat "$f" ;;
esac
FAKE
chmod +x "$t/iptables"

# fresh <name>: a new state with the rule of the real host in DOCKER-USER; sets FAKE and the environment of the script.
fresh() {
  export FAKE="$t/$1"; mkdir -p "$FAKE"
  printf '%s\n' '-i eth0 -p tcp -m multiport --dports 9191,9393 -j DROP' '-j RETURN' > "$FAKE/DOCKER-USER"
  export IPTABLES="$t/iptables" REGISTRY_IFACE=eth0 ALLOW_FILE="$FAKE/allow.txt"
  printf '# the build hosts\n192.0.2.10\n198.51.100.7   # second\n\n' > "$ALLOW_FILE"
}

fresh a; "$here/firewall.sh" apply > /dev/null; rc=$?
if [ "$rc" = 0 ]; then ok "apply succeeds"; else no "apply exited $rc"; fi
want=$'-s 192.0.2.10 -j ACCEPT\n-s 198.51.100.7 -j ACCEPT\n-j DROP'
if [ "$(cat "$FAKE/AGL-REGISTRY")" = "$want" ]; then ok "chain: one ACCEPT per address, then DROP"; else no "chain: $(cat "$FAKE/AGL-REGISTRY")"; fi
if [ "$(sed -n 1p "$FAKE/DOCKER-USER")" = '-i eth0 -p tcp --dport 5000 -j AGL-REGISTRY' ]; then ok "jump is the first rule"; else no "first rule: $(sed -n 1p "$FAKE/DOCKER-USER")"; fi
if [ "$(wc -l < "$FAKE/DOCKER-USER")" = 3 ] && grep -q 'dports 9191,9393 -j DROP' "$FAKE/DOCKER-USER"; then ok "the old rules stay"; else no "DOCKER-USER: $(cat "$FAKE/DOCKER-USER")"; fi

before="$(cat "$FAKE"/*)"; "$here/firewall.sh" apply > /dev/null
if [ "$before" = "$(cat "$FAKE"/*)" ]; then ok "a second run changes nothing"; else no "second run changed the rules"; fi

printf '203.0.113.9\n' > "$ALLOW_FILE"; "$here/firewall.sh" apply > /dev/null
if [ "$(cat "$FAKE/AGL-REGISTRY")" = $'-s 203.0.113.9 -j ACCEPT\n-j DROP' ]; then ok "a changed file replaces the addresses"; else no "after change: $(cat "$FAKE/AGL-REGISTRY")"; fi

fresh b; printf '192.0.2.10\nnot-an-address\n' > "$ALLOW_FILE"; out="$("$here/firewall.sh" apply 2>&1)"; rc=$?
if [ "$rc" != 0 ] && [ ! -e "$FAKE/AGL-REGISTRY" ] && grep -q 'line 2' <<<"$out"; then ok "a bad line stops before any change and names the line"; else no "bad line: rc=$rc $out"; fi
printf '2001:db8::1\n' > "$ALLOW_FILE"; "$here/firewall.sh" apply > /dev/null 2>&1; rc=$?
if [ "$rc" != 0 ]; then ok "an IPv6 address is refused (the cache is IPv4 only)"; else no "IPv6 accepted"; fi
rm "$ALLOW_FILE"; "$here/firewall.sh" apply > /dev/null 2>&1; rc=$?
if [ "$rc" != 0 ] && [ ! -e "$FAKE/AGL-REGISTRY" ]; then ok "a missing file stops before any change"; else no "missing file: rc=$rc"; fi

fresh c; "$here/firewall.sh" apply > /dev/null; "$here/firewall.sh" remove > /dev/null; rc=$?
if [ "$rc" = 0 ] && [ ! -e "$FAKE/AGL-REGISTRY" ] && [ "$(wc -l < "$FAKE/DOCKER-USER")" = 2 ]; then ok "remove takes the jump and the chain away"; else no "remove: rc=$rc $(cat "$FAKE/DOCKER-USER")"; fi
"$here/firewall.sh" remove > /dev/null; rc=$?
if [ "$rc" = 0 ]; then ok "remove without a chain is no error"; else no "second remove exited $rc"; fi
exit "$bad"
