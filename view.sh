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

if [ "$J" = 0 ]; then
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtph264depay ! h264parse ! avdec_h264 ! videoconvert ! autovideosink sync=false
else
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtpjitterbuffer latency="$J" drop-on-latency=true \
        ! rtph264depay ! h264parse ! avdec_h264 ! videoconvert ! autovideosink sync=false
fi
