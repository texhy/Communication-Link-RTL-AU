#!/bin/bash
# Check everything that can be checked without transmitting.
# Run it on BOTH laptops. No root needed (a couple of checks say more with sudo).
#
# Usage:  ./verify.sh            (checks both roles)
#         ROLE=gcs ./verify.sh   (ground station: skip camera-side checks)
set -u
source "$(dirname "$0")/lib.sh"
ROLE="${ROLE:-both}"     # gcs | drone | both
PASS=0; FAIL=0; WARN=0
p(){ ok "$*";   PASS=$((PASS+1)); }
f(){ bad "$*";  FAIL=$((FAIL+1)); }
w(){ warn "$*"; WARN=$((WARN+1)); }

FREQ=$(ch2freq "$CHANNEL")
printf '%srtlu-wfb preflight%s   channel %s (%s MHz) %s\n' "$B" "$Z" "$CHANNEL" "$FREQ" "$BANDWIDTH"

head2 "radio hardware"
USBID=$(lsusb | grep -oiE '0bda:(8812|881a|881b)' | head -1 || true)
case "$USBID" in
    0bda:8812|0bda:881a) p "RTL8812AU present ($USBID)" ;;
    "")                  f "no RTL8812AU on USB — is it plugged in?"
                         if lsmod | grep -q rtw88_8812au; then
                             echo "         >>> the in-tree rtw88_8812au driver is loaded. It grabs this"
                             echo "             chip, fails to load firmware, and knocks it off the USB bus."
                             echo "             Run: sudo ./setup-driver.sh   then REPLUG the adapter."
                         fi ;;
    *)                   f "found $USBID — not an 8812AU, wfb-ng will not work on it" ;;
esac

IFACE=$(find_radio 1 || true)
if [ -n "$IFACE" ]; then
    DRV=$(basename "$(readlink -f "/sys/class/net/$IFACE/device/driver")")
    p "interface $IFACE, driver $DRV"
    PHY=$(basename "$(readlink -f "/sys/class/net/$IFACE/phy80211" 2>/dev/null)" 2>/dev/null)
    case "$DRV" in
        rtl88xxau_wfb|88XXau_wfb) p "patched driver — injection supported" ;;
        *) f "driver '$DRV' is the stock one; it cannot inject. Run setup-driver.sh" ;;
    esac
    if [ -n "$PHY" ]; then
        iw phy "$PHY" info 2>/dev/null | grep -qE '^\s+\* monitor' \
            && p "$PHY supports monitor mode" || f "$PHY does not list monitor mode"
        if iw phy "$PHY" info 2>/dev/null | grep -qE "\* $FREQ(\.0)? MHz.*disabled"; then
            f "channel $CHANNEL ($FREQ MHz) is DISABLED by the regulatory domain"
        elif iw phy "$PHY" info 2>/dev/null | grep -qE "\* $FREQ(\.0)? MHz"; then
            p "channel $CHANNEL ($FREQ MHz) is allowed"
        else
            f "channel $CHANNEL ($FREQ MHz) is not in this card's channel list"
        fi
    fi
    if iw dev "$IFACE" info 2>/dev/null | grep -q 'type monitor'; then
        if iw dev "$IFACE" info 2>/dev/null | grep -q "$FREQ MHz"; then
            p "already in monitor mode on $FREQ MHz — this end is ready"
        else
            w "in monitor mode but on the wrong channel; rerun sudo ./radio.sh"
        fi
    else
        w "not in monitor mode yet — that is what sudo ./radio.sh does"
    fi
elif lsmod | grep -q '^rtw88_8812au'; then
    f "the in-kernel rtw88_8812au driver holds the adapter — it cannot inject. Run sudo ./setup-driver.sh (it blacklists it), then replug"
else
    f "no interface bound to the 8812AU driver"
fi

head2 "channel interference from this machine's own wifi"
CONFLICT=0
while read -r line; do
    case "$line" in
        Interface*) CUR=${line#Interface } ;;
        channel*)
            [ "${CUR:-}" = "${IFACE:-}" ] && continue
            C1=$(echo "$line" | sed -n 's/.*center1: \([0-9]\{1,\}\).*/\1/p')
            WD=$(echo "$line" | sed -n 's/.*width: \([0-9]\{1,\}\).*/\1/p')
            [ -n "$C1" ] && [ -n "$WD" ] || continue
            LO=$(( C1 - WD / 2 )); HI=$(( C1 + WD / 2 ))
            if [ "$FREQ" -ge "$LO" ] && [ "$FREQ" -le "$HI" ]; then
                f "$CUR occupies ${LO}-${HI} MHz, which covers your channel $CHANNEL"
                echo "         pick a clear channel, e.g.  sudo CHANNEL=173 ./radio.sh  on both ends"
                echo "         (or disconnect this laptop's wifi during the test)"
                CONFLICT=1
            else
                p "$CUR is on ${LO}-${HI} MHz — clear of $FREQ MHz"
            fi ;;
    esac
done < <(iw dev 2>/dev/null | sed 's/^[[:space:]]*//')
[ "$CONFLICT" = 0 ] || true

head2 "wfb-ng"
[ "$BIN" = "$HERE/bin-local" ] && ok "using locally built binaries in bin-local/"
for b in wfb_tx wfb_rx; do
    if [ -x "$BIN/$b" ]; then
        HOSTARCH=$(uname -m)
        # `file` says "ARM aarch64" for a 64-bit ARM binary, so match the
        # specific token for this host rather than the first thing that hits
        case "$HOSTARCH" in
            x86_64)  WANT='x86-64' ;;
            aarch64) WANT='aarch64' ;;
            armv7l|armv6l) WANT='ARM' ;;
            *)       WANT="$HOSTARCH" ;;
        esac
        if file -b "$BIN/$b" | grep -q "$WANT"; then
            p "$b matches this machine ($HOSTARCH)"
        else
            f "$b is $(file -b "$BIN/$b" | cut -d, -f2) but this machine is $HOSTARCH — run ./build-wfb.sh"
        fi
    else
        f "$BIN/$b missing — run ./build-wfb.sh"
    fi
done
ldd "$BIN/wfb_tx" 2>/dev/null | grep -q 'not found' \
    && f "wfb_tx has unmet libraries: $(ldd "$BIN/wfb_tx" | grep 'not found' | tr -d '\t') — run ./build-wfb.sh" \
    || p "wfb_tx libraries all resolve (libsodium present)"
if [ -x "$BIN/wfb_rx" ]; then
    WFBVER=$("$BIN/wfb_rx" 2>&1 | grep -oE 'WFB-ng version [^ ,]+' | head -1)
    p "$WFBVER"
    w "the OTHER machine must report this EXACT version — a version mismatch can
         change the wire format and the link then goes silent with no error.
         Both ends build from the pinned commit in build-wfb.sh."
fi

for k in drone.key gs.key; do
    if [ -r "$KEYS/$k" ]; then
        SZ=$(stat -c%s "$KEYS/$k")
        [ "$SZ" -eq 64 ] && p "$k present (64 bytes)" || f "$k is $SZ bytes, expected 64"
    else
        f "$KEYS/$k missing"
    fi
done
w "the keys must be the SAME PAIR on both laptops — copy, never regenerate"

head2 "settings consistency"
case "$BANDWIDTH:$WFB_BW" in
    HT20:20|HT40+:40|HT40-:40) p "BANDWIDTH=$BANDWIDTH agrees with WFB_BW=$WFB_BW" ;;
    *) f "BANDWIDTH=$BANDWIDTH does NOT agree with WFB_BW=$WFB_BW — the link will be silent" ;;
esac
CAP=$(( 13 * WFB_BW / 20 ))
NEED=$(( CAM_BITRATE * FEC_N / FEC_K / 1000 ))
if [ "$NEED" -lt "$CAP" ]; then
    p "video ${CAM_BITRATE}kbit/s x FEC $FEC_N/$FEC_K = ~${NEED} Mbit/s, fits MCS $MCS (~${CAP} Mbit/s)"
else
    f "video needs ~${NEED} Mbit/s but MCS $MCS gives ~${CAP} Mbit/s — lower CAM_BITRATE or raise MCS"
fi

head2 "camera (drone side only)"
if [ -e "$CAM" ]; then
    p "camera $CAM present"
    FMT=$(cam_format "$CAM")
    [ "$FMT" = MJPG ] && p "offers MJPG" || w "no MJPG — raw YUYV usually caps at 10 fps at this size"
    if v4l2-ctl --list-formats-ext -d "$CAM" 2>/dev/null \
         | grep -A20 "${CAM_W}x${CAM_H}" | grep -q "(${CAM_FPS}\.000 fps)"; then
        p "${CAM_W}x${CAM_H} at ${CAM_FPS} fps is supported"
    else
        f "${CAM_W}x${CAM_H} at ${CAM_FPS} fps not offered by $CAM"
    fi
else
    w "no camera at $CAM (fine on the ground laptop). Present: $(ls /dev/video* 2>/dev/null | tr '\n' ' ')"
fi

# ROLE=gcs ./verify.sh skips the camera-side video checks; ROLE=drone the
# viewer-side ones. Default checks both, since either machine can be either end.
head2 "video, camera side (camera.sh, selftest.sh)"
if [ "$ROLE" = gcs ]; then
    ok "skipped (ROLE=gcs)"
else
    for e in v4l2src jpegdec videoconvert h264parse rtph264pay udpsink; do
        gst-inspect-1.0 "$e" >/dev/null 2>&1 && p "$e" || f "$e missing"
    done
    IFS='|' read -r _ ENC_NAME <<< "$(pick_encoder "$CAM_BITRATE")"; p "encoder: $ENC_NAME"
fi

head2 "video, viewer side (view.sh)"
if [ "$ROLE" = drone ]; then
    ok "skipped (ROLE=drone)"
else
    MISSING=""
    for e in udpsrc rtpjitterbuffer rtph264depay h264parse avdec_h264 autovideosink; do
        gst-inspect-1.0 "$e" >/dev/null 2>&1 || MISSING="$MISSING $e"
    done
    if [ -z "$MISSING" ]; then
        p "gstreamer viewer elements all present"
    elif command -v ffplay >/dev/null; then
        p "gstreamer lacks$MISSING — view.sh will use ffplay instead"
    else
        f "gstreamer lacks$MISSING and there is no ffplay — view.sh cannot show video"
    fi
fi

head2 "tools"
for t in iw ip rfkill v4l2-ctl; do
    command -v "$t" >/dev/null && p "$t" || f "$t missing"
done

echo
printf '%s%d passed%s, %s%d failed%s, %s%d warnings%s\n' \
    "$G" "$PASS" "$Z" "$R" "$FAIL" "$Z" "$Y" "$WARN" "$Z"
[ "$FAIL" -eq 0 ] && echo "ready. next: sudo ./selftest.sh" || echo "fix the failures above first."
exit $(( FAIL > 0 ))
