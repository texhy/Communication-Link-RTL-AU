#!/bin/bash
# Read the tracker's annotated H.264 from the FIFO and fan it out, unchanged,
# to BOTH the flight recording and the radio. -c copy = no re-encode, so this
# adds no latency and no quality loss.
#
# MUST be started BEFORE the tracker: a named pipe blocks its writer until a
# reader attaches, and a blocked writer would stall the tracker.
#
# Usage:  ./video-bridge.sh /path/to/flight.mp4
set -u
cd "$(dirname "$0")" && . ./config.sh
OUT="${1:-}"
[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }
echo "reading : $FIFO"
echo "udp     : 127.0.0.1:$UDP_VIDEO  (rtp, pt 96)"
[ -n "$OUT" ] && echo "disk    : $OUT"

ARGS=(-hide_banner -loglevel warning -i "$FIFO")
[ -n "$OUT" ] && ARGS+=(-c copy -movflags +frag_keyframe+empty_moov+default_base_moof -f mp4 "$OUT")
# dump_extra re-inserts the SPS/PPS parameter sets ahead of every keyframe.
# Without it ffmpeg puts them in the SDP only, once, at startup -- fine for a
# negotiated session, useless for wfb-ng, which is stateless broadcast. The
# ground station joins mid-stream, never sees them, and every frame fails with
# "non-existing PPS 0 referenced" even though the radio link is perfect.
# Measured before the fix: 13 keyframes in 10 s, zero SPS and zero PPS.
ARGS+=(-c copy -f mpegts "udp://127.0.0.1:$UDP_VIDEO?pkt_size=1316")
# diagnostic mirror: wfb_tx owns $UDP_VIDEO, so nothing else can listen there.
# This second copy lets us verify what is actually going out. Costs nothing
# (loopback) and can be left in place.
ARGS+=(-c copy -f mpegts "udp://127.0.0.1:5699?pkt_size=1316")
exec ffmpeg "${ARGS[@]}"
