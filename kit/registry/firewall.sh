#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Limit the image cache (kit/registry/run.sh) to the build hosts. Docker publishes a port around the INPUT rules of the host,
# so only the chain DOCKER-USER can limit it (chapter 15, M8 and M9). PREPARED: nothing runs this until the unit
# agl-registry-firewall.service is enabled on the download server.
#
#   kit/registry/firewall.sh [apply|remove|status]     (default: apply)
#   env: ALLOW_FILE        the build hosts, one IPv4 address per line, # starts a comment (default /etc/agl-registry/allow.txt).
#                          The addresses live ONLY there, never in this repository.
#        REGISTRY_IFACE    the public network interface (default: the one of the default IPv4 route)
#        IPTABLES          the iptables program (default iptables; the test puts a fake here)
#
# What apply builds: a chain AGL-REGISTRY with one ACCEPT per listed address and a final DROP, and one jump to it at the top of
# DOCKER-USER for TCP port 5000 arriving on the public interface. The port is the CONTAINER port (DOCKER-USER sees the packet
# after Docker's address translation); run.sh publishes 5000 as 5000, so both are the same. Traffic from this host itself
# (127.0.0.1) and from other containers does not arrive on the public interface and is not touched. The rules of other ports in
# DOCKER-USER stay as they are. IPv4 only: run.sh publishes the cache on IPv4 only.
#
# Flow: 1. read and check the allow file (nothing is changed when it is wrong)  2. fill the chain: a new run replaces the old
# content  3. make sure that the jump exists, exactly once.
# shortcut: the chain is flushed and refilled, so for a few microseconds it is empty and lets a packet pass; upgrade to
# iptables-restore if that ever matters (the cache serves public images).
set -euo pipefail
cmd="${1:-apply}"
ipt="${IPTABLES:-iptables}"
allow="${ALLOW_FILE:-/etc/agl-registry/allow.txt}"
chain=AGL-REGISTRY
port=5000

# iface: the public interface, from REGISTRY_IFACE or from the default route.
iface() {
  if [ -n "${REGISTRY_IFACE:-}" ]; then echo "$REGISTRY_IFACE"; return; fi
  ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

# addresses: print the addresses of the allow file, one per line; fail (and print why) on a line that is no IPv4 address.
addresses() {
  [ -r "$allow" ] || { echo "firewall.sh: cannot read $allow" >&2; return 1; }
  python3 -I -c '
import ipaddress, sys
for n, line in enumerate(open(sys.argv[1]), 1):
    line = line.split("#")[0].strip()
    if not line:
        continue
    try:
        print(ipaddress.IPv4Address(line))
    except ValueError:
        sys.exit("firewall.sh: %s line %d is not an IPv4 address: %s" % (sys.argv[1], n, line))
' "$allow"
}

# apply: the whole job; see the header.
apply() {
  local list if_ a
  list="$(addresses)" || return 1            # 1. a wrong file stops here, nothing is changed
  if_="$(iface)"; [ -n "$if_" ] || { echo "firewall.sh: no public interface found, set REGISTRY_IFACE" >&2; return 1; }
  "$ipt" -N "$chain" 2>/dev/null || "$ipt" -F "$chain"   # 2. new chain, or empty the old one
  for a in $list; do "$ipt" -A "$chain" -s "$a" -j ACCEPT; done
  "$ipt" -A "$chain" -j DROP
  "$ipt" -C DOCKER-USER -i "$if_" -p tcp --dport "$port" -j "$chain" 2>/dev/null ||   # 3. the jump, once
    "$ipt" -I DOCKER-USER 1 -i "$if_" -p tcp --dport "$port" -j "$chain"
  echo "cache port $port on $if_: $(echo "$list" | wc -l) address(es) allowed, everything else dropped"
}

# remove: take the jump and the chain away (also when they are not there).
remove() {
  local if_
  if_="$(iface)"
  while "$ipt" -D DOCKER-USER -i "$if_" -p tcp --dport "$port" -j "$chain" 2>/dev/null; do :; done
  "$ipt" -F "$chain" 2>/dev/null || true
  "$ipt" -X "$chain" 2>/dev/null || true
  echo "cache port $port: limit removed"
}

case "$cmd" in
  apply) apply ;;
  remove) remove ;;
  status) "$ipt" -S "$chain"; "$ipt" -S DOCKER-USER ;;
  *) echo "usage: firewall.sh [apply|remove|status]" >&2; exit 2 ;;
esac
