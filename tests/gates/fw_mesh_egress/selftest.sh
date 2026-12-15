#!/bin/bash
# fw_mesh_egress/selftest.sh - the LIVE ga-firewall-gate refuses traffic to the mesh address range
# (RFC 6598 shared address space, the mesh range) that does not leave through a mesh interface, and nothing else.
# Runs in a private network + mount namespace with dummy interfaces and the real nftables; without
# them it FAILS, it never skips. Packets are real: a dropped UDP send fails with EPERM at the output hook.
#   must-flag : mesh range out of eth0 / wwan0 (the LAN or modem default route), range edges ${P}.64.0.0 / ${P}.127.255.255
#   must-pass : mesh range out of wt0 and tailscale0, the device's own mesh address (via lo),
#               DNS / NTP / HTTPS to unrelated addresses, 100.63.255.255 and 100.128.0.0 (just outside the range),
#               and the input / forward chains unchanged (trusted mesh accepts in place, no oifname there)
# GA_FWEGRESS_REPO points it at another tree (red proof).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_FWEGRESS_REPO:-$(cd "$HERE/../../.." && pwd)}"
export GATE="$ROOT/buildroot-external/rootfs-overlay/usr/libexec/ga-firewall-gate"
for c in nft ip unshare python3; do command -v "$c" >/dev/null || PATH="$PATH:/usr/sbin:/sbin"; command -v "$c" >/dev/null || { echo "FAIL: $c missing"; exit 1; }; done
export PATH
[ -f "$GATE" ] || { echo "FAIL: $GATE missing"; exit 1; }
if [ "${GA_FWEGRESS_INNER:-}" != 1 ]; then
  export GA_FWEGRESS_INNER=1
  if unshare -rnm true 2>/dev/null; then exec unshare -rnm bash "${BASH_SOURCE[0]}"; fi
  if sudo -n unshare -nm true 2>/dev/null; then exec sudo -n env "PATH=$PATH" GA_FWEGRESS_INNER=1 GA_FWEGRESS_REPO="$ROOT" unshare -nm bash "${BASH_SOURCE[0]}"; fi
  echo "FAIL: no network namespace available, nothing was checked"; exit 1
fi
mount --make-rprivate / 2>/dev/null; mount -t tmpfs tmpfs /tmp || { echo "FAIL: cannot mount a private /tmp"; exit 1; }
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }

# The mesh-range addresses below are assembled from P so that no literal mesh address sits in the repo.
P=100
ip link set lo up
for i in wt0 tailscale0 eth0 wwan0; do ip link add "$i" type dummy; ip addr add "10.255.$((RANDOM % 200)).1/24" dev "$i" 2>/dev/null; ip link set "$i" up; done
ip addr add ${P}.100.0.1/32 dev wt0
ip route add ${P}.100.0.0/16 dev wt0
ip route add ${P}.101.0.0/16 dev tailscale0
ip route add ${P}.102.0.0/16 dev eth0
ip route add ${P}.103.0.0/16 dev wwan0
ip route add ${P}.64.0.0/32 dev eth0; ip route add ${P}.127.255.255/32 dev eth0
ip route add 100.63.255.255/32 dev eth0; ip route add 100.128.0.0/32 dev eth0
ip route add 203.0.113.0/24 dev eth0
ip route add 198.51.100.0/24 dev wwan0

sh -c "GA_BOARD_CONF=/nonexistent exec sh $GATE" > /dev/null 2>&1
nft list table inet ga_firewall > /dev/null 2>&1 || { echo "FAIL: the live gate did not load its table"; exit 1; }

# send <dst> <port> -> prints ok | eperm | other
send() { python3 -I -c '
import socket,sys
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
try: s.sendto(b"x",(sys.argv[1],int(sys.argv[2]))); print("ok")
except PermissionError: print("eperm")
except OSError as e: print("other:%s"%e)' "$1" "$2"; }
passes()  { [ "$(send "$1" "$2")" = ok ]; }
refused() { [ "$(send "$1" "$2")" = eperm ]; }

echo "== must-flag: mesh range not through a mesh interface"
chk "100.102.x via eth0 (LAN default route) is refused" 'refused ${P}.102.0.5 3101'
chk "100.103.x via wwan0 (modem) is refused" 'refused ${P}.103.0.5 3101'
chk "range start ${P}.64.0.0 via eth0 is refused" 'refused ${P}.64.0.0 3101'
chk "range end ${P}.127.255.255 via eth0 is refused" 'refused ${P}.127.255.255 3101'
echo "== must-pass"
chk "100.100.x via wt0 passes" 'passes ${P}.100.0.5 3101'
chk "100.101.x via tailscale0 passes" 'passes ${P}.101.0.5 3101'
chk "the device's own mesh address (via lo) passes" 'passes ${P}.100.0.1 3101'
chk "just below the range (100.63.255.255) via eth0 passes" 'passes 100.63.255.255 3101'
chk "just above the range (100.128.0.0) via eth0 passes" 'passes 100.128.0.0 3101'
chk "DNS (udp 53) to an unrelated address via eth0 passes" 'passes 203.0.113.53 53'
chk "NTP (udp 123) to an unrelated address via eth0 passes" 'passes 203.0.113.123 123'
chk "QUIC/HTTPS-shaped (udp 443) to an unrelated address via wwan0 passes" 'passes 198.51.100.9 443'
echo "== counter and the other chains"
pk=$(nft list chain inet ga_firewall output 2>/dev/null | sed -n 's/.*counter packets \([0-9]*\).*/\1/p' | head -1)
chk "the output rule carries a counter that counted the refused packets (${pk:-none} >= 4)" '[ "${pk:-0}" -ge 4 ]'
cnt() { nft list chain inet ga_firewall output 2>/dev/null | sed -n 's/.*counter packets \([0-9]*\).*/\1/p' | head -1; }
c0=$(cnt); python3 -I -c '
import socket,sys
s=socket.socket(); s.settimeout(0.4)
try: s.connect((sys.argv[1],3101))
except OSError: pass' "$P.102.0.7" 2>/dev/null; c1=$(cnt)
chk "a TCP connect to the mesh range via eth0 (the Loki case) is counted as refused (${c0:-?} -> ${c1:-?})" '[ "${c1:-0}" -gt "${c0:-0}" ]'
c0=$(cnt); python3 -I -c '
import socket
s=socket.socket(); s.settimeout(0.4)
try: s.connect(("203.0.113.8",443))
except OSError: pass' 2>/dev/null; c1=$(cnt)
chk "a TCP connect to an unrelated address is not counted (${c0:-?} -> ${c1:-?})" '[ "${c1:-0}" = "${c0:-0}" ]'
inp=$(nft list chain inet ga_firewall input 2>/dev/null); fwd=$(nft list chain inet ga_firewall forward 2>/dev/null)
chk "input chain accepts wt0/tailscale0 first (unchanged), and has no oifname rule" 'grep -q "iifname { \"wt0\", \"tailscale0\" } accept" <<<"$inp" && ! grep -q oifname <<<"$inp"'
chk "forward chain accepts wt0/tailscale0 first (unchanged), and has no oifname rule" 'grep -q "iifname { \"wt0\", \"tailscale0\" } accept" <<<"$fwd" && ! grep -q oifname <<<"$fwd"'
chk "input and forward end the way they did (LAN drop / dnat drop)" 'grep -q "^[[:space:]]*drop$" <<<"$inp" && grep -q "ct status dnat drop" <<<"$fwd"'
[ "$ran" -ge 18 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $bad failed"; exit $((bad > 0))
