#!/bin/bash
# STEP 5 — GROUND. UDP 5600 -> decode -> window.
# Usage:  ./view.sh [jitter_ms]     0 = lowest latency, 30 = good default
set -u
source "$(dirname "$0")/lib.sh"
J="${1:-$JITTER_MS}"
CAPS='application/x-rtp,media=(string)video,clock-rate=(int)90000,encoding-name=(string)H264'

echo "viewer : UDP $UDP_RX, jitter buffer ${J} ms"
echo "(the window opens once the first frames arrive)"
echo

# Fallback when the gstreamer plugins are not installed: ffplay can take the
# same RTP stream, described by a small SDP file. camera.sh repeats SPS/PPS
# in-band (config-interval=-1), so no sprop-parameter-sets are needed here.
need_gst=0
for e in udpsrc rtpjitterbuffer rtph264depay h264parse avdec_h264 autovideosink; do
    gst-inspect-1.0 "$e" >/dev/null 2>&1 || need_gst=1
done
if [ "$need_gst" = 1 ] && command -v ffplay >/dev/null; then
    SDP="${XDG_RUNTIME_DIR:-/tmp}/wfb-view-$UDP_RX.sdp"
    cat > "$SDP" <<SDP
v=0
o=- 0 0 IN IP4 127.0.0.1
s=wfb-ng
c=IN IP4 127.0.0.1
t=0 0
m=video $UDP_RX RTP/AVP 96
a=rtpmap:96 H264/90000
SDP
    echo "(gstreamer plugins missing — using ffplay; jitter setting does not apply)"
    exec ffplay -hide_banner -loglevel warning -protocol_whitelist file,udp,rtp \
         -fflags nobuffer -flags low_delay -framedrop -sync ext \
         -window_title "wfb-ng ground" -i "$SDP"
fi

if [ "$J" = 0 ]; then
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtph264depay ! h264parse ! avdec_h264 ! videoconvert ! autovideosink sync=false
else
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtpjitterbuffer latency="$J" drop-on-latency=true \
        ! rtph264depay ! h264parse ! avdec_h264 ! videoconvert ! autovideosink sync=false
fi
