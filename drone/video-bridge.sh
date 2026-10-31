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
# h264_mp4toannexb on the radio output only: the tracker writes MP4, where the
# SPS/PPS live once in the file header (avcC) and -c copy to RTP never sends
# them in-band. A ground station that joins after the stream started -- which
# is always -- then fails with "non-existing PPS 0" and shows nothing. The
# filter converts to Annex B and puts SPS/PPS before every keyframe. Still no
# re-encode. Tested: late receiver 0/120 frames without it, 120/120 with it.
ARGS+=(-c copy -bsf:v h264_mp4toannexb -f rtp -payload_type 96 "udp://127.0.0.1:$UDP_VIDEO?pkt_size=1400")
exec ffmpeg "${ARGS[@]}"
