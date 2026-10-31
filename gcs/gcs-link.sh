#!/bin/bash
# GROUND STATION for the Hailo tracker downlink.
#
# The drone (Pi 5 + Hailo) transmits two independent streams on one adapter:
#   radio port 0 -> annotated H.264 video, boxes already drawn into the pixels
#   radio port 1 -> track rows + FC telemetry as JSON
#
# Usage:  sudo ./gcs-link.sh            start both receivers
#         ./gcs-link.sh view            the video window
#         ./gcs-link.sh telem           print the track stream
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
export PATH=$PATH:/usr/sbin:/sbin

CHANNEL="${CHANNEL:-165}"      # MUST match the drone
BANDWIDTH="${BANDWIDTH:-HT20}"
LINK_ID="${LINK_ID:-0}"
UDP_VIDEO=5600
# Local only -- the radio contract is "port 1", not this number. NOT 5601: an
# RTP receiver on 5600 opens 5601 for RTCP, and ffmpeg/ffplay fail outright
# ("bind failed: Address already in use") when telem already holds it.
UDP_TELEM="${UDP_TELEM:-5610}"
KEY="$HERE/gs.key"
# wfb_rx: the system one if installed, else the per-machine build from
# ../build-wfb.sh (Arch has no wfb-ng package).
WFB_RX="${WFB_RX:-$(command -v wfb_rx || echo "$HERE/../bin/wfb_rx")}"
VIDEO_LOG=/tmp/gcs-video.log

find_radio() {
  for d in /sys/class/net/*; do
    local i=$(basename "$d"); [ -d "$d/wireless" ] || continue
    case "$(basename "$(readlink -f "$d/device/driver" 2>/dev/null)")" in
      88XXau*|rtl88*) echo "$i"; return 0 ;;
    esac
  done; return 1
}

case "${1:-start}" in
view)
  # No gstreamer plugins here? ../view.sh falls back to ffplay on the same port.
  if ! gst-inspect-1.0 avdec_h264 >/dev/null 2>&1 && [ -x "$HERE/../view.sh" ]; then
    UDP_RX=$UDP_VIDEO exec "$HERE/../view.sh" 0
  fi
  CAPS='application/x-rtp,media=(string)video,clock-rate=(int)90000,encoding-name=(string)H264'
  # thread-type=slice is the single biggest latency win available here. The
  # default 'auto' picks FRAME threading, which holds one frame per core before
  # emitting the first -- ~260 ms on an 8-core laptop, and nothing logs it.
  exec gst-launch-1.0 udpsrc port=$UDP_VIDEO caps="$CAPS" \
    ! rtpjitterbuffer latency=10 drop-on-latency=true \
    ! rtph264depay ! h264parse \
    ! avdec_h264 thread-type=slice max-threads=1 output-corrupt=false \
    ! videoconvert ! autovideosink sync=false
  ;;
telem)
  exec python3 -c "
import socket,json,sys
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('0.0.0.0',$UDP_TELEM))
print('listening on UDP $UDP_TELEM for track rows', flush=True)
while True:
    d,_=s.recvfrom(8192)
    try:
        t=json.loads(d)
        print(f\"frame {t['frame']:>7} id {t['track_id']:>3} \"
              f\"box ({float(t['x1']):6.1f},{float(t['y1']):6.1f})-({float(t['x2']):6.1f},{float(t['y2']):6.1f}) \"
              f\"conf {float(t['conf']):.3f} v=({float(t['vx']):+.2f},{float(t['vy']):+.2f}) \"
              f\"moving={t['moving']} gmc={t['gmc_reliable']}\", flush=True)
    except Exception:
        print(d[:120], flush=True)
"
  ;;
start)
  [ "$EUID" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
  IFACE="${IFACE:-$(find_radio)}"
  [ -n "$IFACE" ] || { echo "no RTL8812AU found"; exit 1; }
  [ -r "$KEY" ] || { echo "missing $KEY -- copy it from the drone"; exit 1; }
  [ -x "$WFB_RX" ] || { echo "no wfb_rx -- run ../build-wfb.sh first"; exit 1; }

  echo "radio: $IFACE  channel $CHANNEL $BANDWIDTH"
  rfkill unblock all 2>/dev/null
  timeout 8 nmcli device set "$IFACE" managed no >/dev/null 2>&1
  for try in 1 2 3; do
    ip link set "$IFACE" down
    iw dev "$IFACE" set monitor otherbss
    ip link set "$IFACE" up
    iw dev "$IFACE" set channel "$CHANNEL" "$BANDWIDTH"
    sleep 1
    iw dev "$IFACE" info | grep -q 'type monitor' && break
    echo "  pass $try did not stick, retrying"
  done
  iw dev "$IFACE" info | grep -E 'type|channel' | sed 's/^/  /'
  iw dev "$IFACE" info | grep -q 'type monitor' || { echo "  NOT in monitor mode"; exit 1; }

  pkill -f 'wfb_rx -p' 2>/dev/null; sleep 1
  # video stats also go through linklog.py: permanent per-run logs in ../logs/
  if [ -f "$HERE/../linklog.py" ]; then
    ( "$WFB_RX" -p 0 -i "$LINK_ID" -u $UDP_VIDEO -K "$KEY" -R 26214400 "$IFACE" 2>&1 \
        | python3 -u "$HERE/../linklog.py" --dir "$HERE/../logs" > $VIDEO_LOG 2>&1 ) </dev/null >/dev/null 2>&1 &
  else
    "$WFB_RX" -p 0 -i "$LINK_ID" -u $UDP_VIDEO -K "$KEY" -R 26214400 "$IFACE" > $VIDEO_LOG 2>&1 &
  fi
  "$WFB_RX" -p 1 -i "$LINK_ID" -u $UDP_TELEM -K "$KEY" -R 26214400 "$IFACE" > /tmp/gcs-telem.log 2>&1 &
  sleep 2
  pgrep -f 'wfb_rx -p 0' >/dev/null && echo "  video  receiver up -> UDP $UDP_VIDEO" || echo "  video receiver FAILED: $(head -2 /tmp/gcs-video.log)"
  pgrep -f 'wfb_rx -p 1' >/dev/null && echo "  telem  receiver up -> UDP $UDP_TELEM" || echo "  telem receiver FAILED: $(head -2 /tmp/gcs-telem.log)"
  echo
  echo "now, in two more terminals:"
  echo "   ./gcs-link.sh view"
  echo "   ./gcs-link.sh telem"
  echo
  echo "watch the link quality with:  tail -f $VIDEO_LOG"
  echo "packet loss, kept per run:     tail -f $(cd "$HERE/.." && pwd)/logs/latest-loss.txt"
  echo "live plots:                    ../dashboard.py --log $VIDEO_LOG --open"
  ;;
*) echo "usage: $0 [start|view|telem]"; exit 1 ;;
esac
