#!/bin/bash
# Give the adapter back to NetworkManager so it is an ordinary wifi card again.
set -u
source "$(dirname "$0")/lib.sh"
need_root
IFACE="${1:-$(find_radio 1 || true)}"
pkill -f "$HERE/bin(-local)?/wfb_rx" 2>/dev/null || true
pkill -f "$HERE/bin(-local)?/wfb_tx" 2>/dev/null || true
[ -n "$IFACE" ] || exit 0
ip link set "$IFACE" down 2>/dev/null || true
iw dev "$IFACE" set type managed 2>/dev/null || true
ip link set "$IFACE" up 2>/dev/null || true
rm -f "/etc/NetworkManager/conf.d/wfb-$IFACE.conf"
timeout 8 nmcli device set "$IFACE" managed yes 2>/dev/null || true
echo "$IFACE returned to normal wifi."
