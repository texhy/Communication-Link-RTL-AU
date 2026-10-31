#!/bin/bash
# Read the tracker's annotated H.264 from the FIFO and send it as RTP.
#
# WHY GSTREAMER AND NOT FFMPEG:
#   ffmpeg's RTP muxer advertises SPS/PPS in the SDP once at startup. wfb-ng is
#   stateless broadcast, so a receiver that starts later never sees them and
#   every frame dies with "non-existing PPS 0 referenced".
#   MPEG-TS fixed that but cost about a second of latency: the TS demuxer
#   buffers to find PAT/PMT and align PCR before emitting anything. Wrong tool
#   -- TS is built for broadcast television, not a low-latency link.
#   h264parse config-interval=-1 is the right tool: it re-inserts SPS/PPS
#   before EVERY IDR frame, in-band, with no added buffering.
#
# sync=false everywhere: send frames the moment they exist, never hold one back
# to match a timestamp.
set -u
cd "$(dirname "$0")" && . ./config.sh
OUT="${1:-}"
[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }
echo "reading : $FIFO"
echo "udp     : 127.0.0.1:$UDP_VIDEO  (RTP, pt 96, SPS/PPS every keyframe)"

if [ -n "$OUT" ] && gst-inspect-1.0 mp4mux >/dev/null 2>&1; then
  echo "disk    : $OUT"
  exec gst-launch-1.0 -q fdsrc fd=0 ! qtdemux ! h264parse config-interval=-1 ! tee name=t \
    t. ! queue max-size-buffers=4 leaky=downstream \
       ! rtph264pay config-interval=-1 pt=96 mtu=1400 \
       ! udpsink host=127.0.0.1 port="$UDP_VIDEO" sync=false async=false \
    t. ! queue max-size-buffers=120 \
       ! mp4mux fragment-duration=1000 ! filesink location="$OUT" sync=false \
    < "$FIFO"
else
  exec gst-launch-1.0 -q fdsrc fd=0 ! qtdemux ! h264parse config-interval=-1 \
    ! rtph264pay config-interval=-1 pt=96 mtu=1400 \
    ! udpsink host=127.0.0.1 port="$UDP_VIDEO" sync=false async=false \
    < "$FIFO"
fi
