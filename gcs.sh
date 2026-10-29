#!/bin/bash
# STEP 2 — GROUND STATION. Listens on the radio, writes video to UDP 5600.
# Leave it running. Silence is normal until the drone transmits.
#
# The stats line it prints is your instrument:
#   all_bytes / out_bytes   traffic in and out
#   fec_rec                 packets REBUILT by FEC — climbing = eating your margin
#   lost                    packets gone for good — climbing = past the cliff
#   rssi / snr              signal, per antenna
set -u
source "$(dirname "$0")/lib.sh"
need_root
IFACE="${1:-$(find_radio 1 || true)}"
[ -n "$IFACE" ] || die "no radio found"
iw dev "$IFACE" info | grep -q 'type monitor' || die "$IFACE is not in monitor mode — run sudo ./radio.sh first"

echo "ground station : $IFACE -> UDP $UDP_RX"
echo "radio port $RADIO_PORT, link id $LINK_ID"
echo
# Stats also go to wfb_rx.log (truncated each run) for ./dashboard.py, and
# linklog.py keeps a permanent timestamped record of every run in logs/.
LOG="${WFB_LOG:-$HERE/wfb_rx.log}"
echo "stats log : $LOG   (live plots: ./dashboard.py --open)"
echo "run logs  : $HERE/logs/   (follow loss: tail -f logs/latest-loss.txt)"
echo
"$BIN/wfb_rx" -p "$RADIO_PORT" -i "$LINK_ID" -u "$UDP_RX" -K "$KEYS/gs.key" "$IFACE" 2>&1 \
    | python3 -u "$HERE/linklog.py" --dir "$HERE/logs" \
    | tee "$LOG"
exit "${PIPESTATUS[0]}"
