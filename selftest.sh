#!/bin/bash
# Rehearse the ENTIRE link on THIS laptop alone, before you involve a second
# machine or the real adapter.
#
# The kernel can create fake 802.11 radios (mac80211_hwsim). They do real
# monitor mode and real packet injection -- wfb-ng cannot tell them from a
# real card. Only the RF is missing. So this exercises:
#
#   camera -> H.264 -> UDP 5602 -> wfb_tx -> wlan0 }
#                                            air   } simulated
#   decode <- UDP 5600 <- wfb_rx <- wlan1         }
#
# ...including the real FEC, the real libsodium encryption and your real key
# pair. If this passes, every piece of software and both keys are proven, and
# any later failure is in the radio or the air.
#
# It does not touch your RTL8812AU.
#
# Usage:  sudo ./selftest.sh [seconds]      (default 10)
set -u
source "$(dirname "$0")/lib.sh"
need_root
SECS="${1:-10}"
WORK=$(mktemp -d /tmp/wfb-selftest-XXXXXX)
PIDS=()
DRONE_IF=""; GS_IF=""

cleanup() {
    for p in "${PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
    wait 2>/dev/null || true
    # restore the virtual interfaces before unloading, in case the module
    # refuses to unload and they are left behind in monitor mode
    for W in "$DRONE_IF" "$GS_IF"; do
        [ -n "$W" ] || continue
        ip link set "$W" down 2>/dev/null || true
        iw dev "$W" set type managed 2>/dev/null || true
    done
    modprobe -r mac80211_hwsim 2>/dev/null || true
}
trap cleanup EXIT

printf '%sself-test: full link over two virtual radios%s\n' "$B" "$Z"
echo "duration : ${SECS}s   channel: $CHANNEL $BANDWIDTH"
echo

head2 "preflight"
for f in "$BIN/wfb_tx" "$BIN/wfb_rx" "$KEYS/drone.key" "$KEYS/gs.key"; do
    [ -r "$f" ] && ok "$(basename "$f")" || { bad "missing $f"; exit 1; }
done
[ -e "$CAM" ] && ok "camera $CAM" || { bad "no camera at $CAM"; exit 1; }
FMT=$(cam_format "$CAM"); ok "camera format $FMT"
# Without the gstreamer plugins (e.g. a ground station that never needed them)
# ffmpeg stands in for the camera encoder and the decoder. Everything under
# test -- wfb-ng, keys, FEC, injection -- is the same either way.
USE_FF=0
for e in v4l2src jpegdec videoconvert h264parse rtph264pay udpsink \
         udpsrc rtpjitterbuffer rtph264depay avdec_h264 jpegenc multifilesink; do
    gst-inspect-1.0 "$e" >/dev/null 2>&1 || USE_FF=1
done
if [ "$USE_FF" = 1 ]; then
    command -v ffmpeg >/dev/null || { bad "gstreamer plugins missing and no ffmpeg"; exit 1; }
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -qw libx264 \
        || { bad "gstreamer plugins missing and ffmpeg has no libx264"; exit 1; }
    ENC_NAME="ffmpeg libx264 (gstreamer plugins missing)"
else
    IFS='|' read -r ENC ENC_NAME <<< "$(pick_encoder "$CAM_BITRATE")"
fi
ok "encoder $ENC_NAME"

head2 "1. two virtual radios in monitor mode"
# DANGEROUS IF DONE NAIVELY: picking the first two wlanN interfaces grabs the
# machine's REAL wifi (wlan0 on a Pi) and puts it into monitor mode, which kills
# the network instantly -- and over ssh, kills your own session. So snapshot
# what exists first, and afterwards accept ONLY interfaces that are both new and
# actually driven by mac80211_hwsim.
mapfile -t BEFORE < <(ls /sys/class/net)
modprobe -r mac80211_hwsim 2>/dev/null || true
modprobe mac80211_hwsim radios=2 || { bad "cannot load mac80211_hwsim"; exit 1; }
sleep 2

is_hwsim() {
    local drv
    drv=$(basename "$(readlink -f "/sys/class/net/$1/phy80211/device/driver" 2>/dev/null)" 2>/dev/null)
    [ "$drv" = mac80211_hwsim ] && return 0
    # some kernels expose it only through the device path
    readlink -f "/sys/class/net/$1" 2>/dev/null | grep -q mac80211_hwsim
}

VIF=()
for i in $(ls /sys/class/net); do
    printf '%s\n' "${BEFORE[@]}" | grep -qx "$i" && continue   # existed before: never touch it
    is_hwsim "$i" || continue                                  # not a virtual radio: never touch it
    VIF+=("$i")
done

if [ "${#VIF[@]}" -lt 2 ]; then
    bad "expected 2 NEW mac80211_hwsim interfaces, found: ${VIF[*]:-none}"
    echo "       refusing to continue rather than risk touching a real interface"
    exit 1
fi
DRONE_IF="${VIF[0]}"; GS_IF="${VIF[1]}"

# last line of defence: never proceed if either name is a pre-existing interface
for W in "$DRONE_IF" "$GS_IF"; do
    if printf '%s\n' "${BEFORE[@]}" | grep -qx "$W"; then
        bad "$W existed before hwsim loaded — aborting, this is a real interface"
        exit 1
    fi
done
for W in "$DRONE_IF" "$GS_IF"; do
    timeout 8 nmcli device set "$W" managed no 2>/dev/null || true
    ip link set "$W" down
    iw dev "$W" set monitor otherbss
    ip link set "$W" up
    iw dev "$W" set channel "$CHANNEL" "$BANDWIDTH"
    iw dev "$W" info | grep -q 'type monitor' \
        && ok "$W monitor, ch $CHANNEL" || { bad "$W did not enter monitor mode"; exit 1; }
done
echo "       $DRONE_IF = drone      $GS_IF = ground"

head2 "2. wfb_rx on $GS_IF  ->  UDP $UDP_RX"
"$BIN/wfb_rx" -p "$RADIO_PORT" -i "$LINK_ID" -u "$UDP_RX" -K "$KEYS/gs.key" "$GS_IF" \
    > "$WORK/rx.log" 2>&1 &
PIDS+=($!); sleep 1
kill -0 "${PIDS[-1]}" 2>/dev/null && ok "receiver up" \
    || { bad "wfb_rx died:"; sed 's/^/     /' "$WORK/rx.log"; exit 1; }

head2 "3. wfb_tx on $DRONE_IF  <-  UDP $UDP_TX"
"$BIN/wfb_tx" -p "$RADIO_PORT" -i "$LINK_ID" -u "$UDP_TX" -K "$KEYS/drone.key" \
    -k "$FEC_K" -n "$FEC_N" -M "$MCS" -B "$WFB_BW" "$DRONE_IF" > "$WORK/tx.log" 2>&1 &
PIDS+=($!); sleep 1
kill -0 "${PIDS[-1]}" 2>/dev/null && ok "transmitter up, FEC $FEC_K/$FEC_N MCS $MCS" \
    || { bad "wfb_tx died:"; sed 's/^/     /' "$WORK/tx.log"; exit 1; }

head2 "4. decoder on UDP $UDP_RX, saving every frame"
if [ "$USE_FF" = 1 ]; then
    printf 'v=0\no=- 0 0 IN IP4 127.0.0.1\ns=wfb-ng\nc=IN IP4 127.0.0.1\nt=0 0\nm=video %s RTP/AVP 96\na=rtpmap:96 H264/90000\n' \
        "$UDP_RX" > "$WORK/rx.sdp"
    ffmpeg -hide_banner -loglevel warning -protocol_whitelist file,udp,rtp \
        -i "$WORK/rx.sdp" -q:v 3 "$WORK/f_%05d.jpg" > "$WORK/view.log" 2>&1 &
else
    CAPS='application/x-rtp,media=(string)video,clock-rate=(int)90000,encoding-name=(string)H264'
    gst-launch-1.0 -q udpsrc port="$UDP_RX" caps="$CAPS" \
        ! rtpjitterbuffer latency=30 drop-on-latency=true \
        ! rtph264depay ! h264parse ! avdec_h264 ! videoconvert \
        ! jpegenc ! multifilesink location="$WORK/f_%05d.jpg" > "$WORK/view.log" 2>&1 &
fi
PIDS+=($!); sleep 1
ok "decoder up"

head2 "5. camera: $SECS s at ${CAM_FPS} fps"
NBUF=$(( CAM_FPS * SECS ))
if [ "$FMT" = MJPG ]; then
    SRC="image/jpeg,width=$CAM_W,height=$CAM_H,framerate=$CAM_FPS/1 ! jpegdec"
else
    SRC="video/x-raw,width=$CAM_W,height=$CAM_H,framerate=$CAM_FPS/1"
fi
if [ "$USE_FF" = 1 ]; then
    [ "$FMT" = MJPG ] && IFMT=mjpeg || IFMT=yuyv422
    # dump_extra repeats SPS/PPS on every keyframe, like config-interval=-1
    ffmpeg -hide_banner -loglevel error -f v4l2 -input_format "$IFMT" \
        -video_size "${CAM_W}x${CAM_H}" -framerate "$CAM_FPS" -i "$CAM" \
        -frames:v "$NBUF" -c:v libx264 -preset ultrafast -tune zerolatency \
        -b:v "${CAM_BITRATE}k" -g 15 -bf 0 -pix_fmt yuv420p -bsf:v dump_extra \
        -f rtp -payload_type 96 -pkt_size 1400 "rtp://127.0.0.1:$UDP_TX" \
        > "$WORK/cam.log" 2>&1 || true
else
    gst-launch-1.0 -q -e v4l2src device="$CAM" io-mode=2 do-timestamp=true num-buffers="$NBUF" \
        ! $SRC ! videoconvert ! $ENC \
        ! h264parse config-interval=-1 \
        ! rtph264pay config-interval=-1 pt=96 mtu=1400 \
        ! udpsink host=127.0.0.1 port="$UDP_TX" sync=true > "$WORK/cam.log" 2>&1 || true
fi
sleep 2                                 # let the tail drain
ok "sent $NBUF frames"

head2 "6. result"
GOT=$(ls "$WORK"/f_*.jpg 2>/dev/null | wc -l)
echo "  frames sent     : $NBUF"
echo "  frames decoded  : $GOT"
echo
echo "  wfb_tx, last stats:"; grep PKT "$WORK/tx.log" | tail -2 | sed 's/^/     /'
echo "  wfb_rx, last stats:"; grep -E 'PKT|ANT' "$WORK/rx.log" | tail -3 | sed 's/^/     /'

PCT=0; [ "$NBUF" -gt 0 ] && PCT=$(( GOT * 100 / NBUF ))
echo
if [ "$GOT" -gt 0 ] && [ "$PCT" -ge 90 ]; then
    cp "$(ls "$WORK"/f_*.jpg | tail -1)" "$HERE/selftest-frame.jpg" 2>/dev/null || true
    chown "${SUDO_USER:-root}" "$HERE/selftest-frame.jpg" 2>/dev/null || true
    printf '%sPASS%s  %s%% of frames crossed the full wfb-ng stack.\n' "$G" "$Z" "$PCT"
    echo "      Proven: binaries run, keys are a matched pair, FEC works,"
    echo "              monitor-mode injection works, video chain works."
    echo "      A decoded frame was saved to selftest-frame.jpg — open it."
    rm -rf "$WORK"
    exit 0
elif [ "$GOT" -gt 0 ]; then
    printf '%sPARTIAL%s  only %s%% decoded — chain works but drops frames.\n' "$Y" "$Z" "$PCT"
    echo "      logs: $WORK"; trap - EXIT; cleanup; exit 1
else
    printf '%sFAIL%s  nothing decoded.\n' "$R" "$Z"
    for l in rx tx cam view; do
        echo "      $l.log:"; tail -6 "$WORK/$l.log" 2>/dev/null | sed 's/^/        /'
    done
    echo "      logs: $WORK"; trap - EXIT; cleanup; exit 1
fi
