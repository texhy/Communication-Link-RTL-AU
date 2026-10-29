#!/bin/bash
# STEP 4 — DRONE. Camera -> H.264 -> RTP -> UDP 5602.
# Knows nothing about radio. It would behave identically over a cable.
#
# Usage:  ./camera.sh [/dev/videoN]
set -u
source "$(dirname "$0")/lib.sh"
DEV="${1:-$CAM}"

if [ -z "$DEV" ]; then
    echo "no camera found that does ${CAM_W}x${CAM_H}@${CAM_FPS} in MJPG."
    echo "devices present:"; ls /dev/video* 2>/dev/null
    echo "pass one explicitly:  ./camera.sh /dev/videoN"
    exit 1
fi
[ -e "$DEV" ] || { echo "no such device: $DEV"; echo "available:"; ls /dev/video* 2>/dev/null; exit 1; }

FMT=$(cam_format "$DEV")
IFS='|' read -r ENC ENC_NAME <<< "$(pick_encoder "$CAM_BITRATE")"

echo "camera  : $DEV"
echo "format  : $FMT  ${CAM_W}x${CAM_H}@${CAM_FPS}"
echo "encoder : $ENC_NAME  ${CAM_BITRATE} kbit/s H.264"
echo "output  : UDP $UDP_TX"
[ "$FMT" = YUYV ] && warn "YUYV is raw — most USB cameras cap at 10 fps at this size"
echo

if [ "$FMT" = MJPG ]; then
    SRC="image/jpeg,width=$CAM_W,height=$CAM_H,framerate=$CAM_FPS/1 ! jpegdec"
else
    SRC="video/x-raw,width=$CAM_W,height=$CAM_H,framerate=$CAM_FPS/1"
fi

exec gst-launch-1.0 -e v4l2src device="$DEV" io-mode=2 do-timestamp=true \
    ! $SRC \
    ! videoconvert \
    ! $ENC \
    ! h264parse config-interval=-1 \
    ! rtph264pay config-interval=-1 pt=96 mtu=1400 \
    ! udpsink host=127.0.0.1 port="$UDP_TX" sync=false
