#!/bin/bash
# STEP 3 — DRONE. Reads UDP 5602, injects it over the radio.
# Leave it running.
set -u
source "$(dirname "$0")/lib.sh"
need_root
IFACE="${1:-$(find_radio 1 || true)}"
[ -n "$IFACE" ] || die "no radio found"
iw dev "$IFACE" info | grep -q 'type monitor' || die "$IFACE is not in monitor mode — run sudo ./radio.sh first"

echo "drone : UDP $UDP_TX -> $IFACE"
echo "FEC $FEC_K/$FEC_N   MCS $MCS   ${WFB_BW} MHz   radio port $RADIO_PORT"
echo "FEC flush timeout ${FEC_TIMEOUT} ms"
echo
exec "$BIN/wfb_tx" -p "$RADIO_PORT" -i "$LINK_ID" -u "$UDP_TX" -K "$KEYS/drone.key" \
     -k "$FEC_K" -n "$FEC_N" -M "$MCS" -B "$WFB_BW" -T "$FEC_TIMEOUT" "$IFACE"
