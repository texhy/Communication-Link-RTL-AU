#!/bin/bash
# Inject the track+telemetry stream. Radio port 1.
set -u
cd "$(dirname "$0")" && . ./config.sh
[ "$EUID" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
export PATH=$PATH:/usr/sbin:/sbin
iw dev "$IFACE" info 2>/dev/null | grep -q 'type monitor' || { echo "$IFACE not in monitor mode"; exit 1; }
echo "telem: UDP $UDP_TELEM -> $IFACE  port $PORT_TELEM  FEC $FEC_K/$FEC_N  MCS $MCS"
exec wfb_tx -p "$PORT_TELEM" -i "$LINK_ID" -u "$UDP_TELEM" -K "$KEYS/drone.key" \
     -R 26214400 -k "$FEC_K" -n "$FEC_N" -M "$MCS" -B "$WFB_BW" -T "$FEC_TIMEOUT" "$IFACE"
