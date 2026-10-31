#!/bin/bash
# Started at boot, BEFORE the tracker. A named pipe blocks its writer until a
# reader attaches, so this must already be running when the tracker opens
# --out; otherwise the tracker would stall on its first frame.
#
# Writes the annotated copy into ~/wfblink/recordings/ rather than the
# tracker's flights/ tree, so nothing the tracker manages is disturbed.
set -u
cd "$(dirname "$0")" && . ./config.sh
mkdir -p recordings
OUT="recordings/annot_$(date +%Y%m%d_%H%M%S).mp4"
[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }
exec ./video-bridge.sh "$OUT"
