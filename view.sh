#!/bin/bash
# GROUND. UDP 5600 -> decode -> window.
#
# LATENCY NOTES — this script is where most of the end-to-end delay lives.
#
#   avdec_h264 defaults to thread-type=auto, and auto means FRAME threading:
#   the decoder holds N frames (N = core count) before emitting the first, so
#   on an 8-core laptop that is ~8 frames = 260 ms at 30 fps, invisible in any
#   log. thread-type=slice parallelises WITHIN a frame instead and emits
#   immediately. This is usually the single biggest win available.
#
#   The jitter buffer is pure added delay, traded for tolerance of reordering.
#   Every ms set here is a ms of latency.
#
#   sync=false on the sink means "show it the moment it arrives" rather than
#   honouring timestamps, which would re-add the delay we just removed.
#
# Usage:  ./view.sh [jitter_ms]     0 = lowest, 10 = default, 30 = smooth
set -u
source "$(dirname "$0")/lib.sh"
J="${1:-$JITTER_MS}"
CAPS='application/x-rtp,media=(string)video,clock-rate=(int)90000,encoding-name=(string)H264'

# Prefer a sink that does not add its own buffering. autovideosink picks for us
# and may land on one that does.
for s in xvimagesink ximagesink glimagesink autovideosink; do
    gst-inspect-1.0 "$s" >/dev/null 2>&1 && { SINK="$s"; break; }
done
SINK="${SINK:-autovideosink}"

DEC="avdec_h264 thread-type=slice max-threads=1 output-corrupt=false"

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
    echo "viewer : UDP $UDP_RX via ffplay (gstreamer plugins missing; jitter setting does not apply)"
    # -threads 1: same reason as max-threads=1 below. ffmpeg's default frame
    # threading holds one frame per core before showing the first (~260 ms).
    exec ffplay -hide_banner -loglevel warning -protocol_whitelist file,udp,rtp \
         -fflags nobuffer -flags low_delay -framedrop -sync ext -threads 1 \
         -window_title "wfb-ng ground" -i "$SDP"
fi

gst-inspect-1.0 avdec_h264 >/dev/null 2>&1 || die "avdec_h264 missing and no ffplay"

echo "viewer  : UDP $UDP_RX"
echo "jitter  : ${J} ms"
echo "decoder : $DEC"
echo "sink    : $SINK (sync=false)"
echo


if [ "$J" = 0 ]; then
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtph264depay ! h264parse ! $DEC \
        ! videoconvert ! $SINK sync=false
else
    exec gst-launch-1.0 udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtpjitterbuffer latency="$J" drop-on-latency=true \
        ! rtph264depay ! h264parse ! $DEC \
        ! videoconvert ! $SINK sync=false
fi
