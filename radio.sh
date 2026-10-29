#!/bin/bash
# STEP 1 — put the RTL8812AU into monitor mode. RUN THIS ON BOTH LAPTOPS.
#
# Every step is labelled and time-limited, so if something hangs or gets killed
# you see exactly which call did it instead of a bare line number.
#
# Deliberately does NOT run `systemctl reload NetworkManager`: on this laptop
# that leaves the next nmcli call blocking on D-Bus, which is what wedged the
# old LINK/1-radio.sh. The keyfile below achieves the same thing without it.
#
# Usage:  sudo ./radio.sh              (channel from config.sh)
#         sudo CHANNEL=173 ./radio.sh
set -u
source "$(dirname "$0")/lib.sh"
need_root

IFACE="${1:-$(find_radio 1 || true)}"
[ -n "$IFACE" ] || die "no RTL8812AU interface found — is the driver loaded? run ./verify.sh"

FREQ=$(ch2freq "$CHANNEL")
echo "interface : $IFACE"
echo "channel   : $CHANNEL ($FREQ MHz) $BANDWIDTH"
echo

FAILED=0
step() {
    local label="$1"; shift
    local out rc
    out=$(timeout 15 "$@" 2>&1); rc=$?
    printf '  %-36s ' "$label"
    case $rc in
        0)   printf '%sok%s\n' "$G" "$Z" ;;
        124) printf '%sTIMED OUT — it hangs here%s\n' "$R" "$Z"; FAILED=1 ;;
        137) printf '%sSIGKILLed — it dies here%s\n'  "$R" "$Z"; FAILED=1 ;;
        *)   printf '%sexit %s%s\n' "$Y" "$rc" "$Z" ;;
    esac
    [ -n "$out" ] && echo "$out" | sed 's/^/        | /'
    return 0
}

step "unblock radios"            rfkill unblock all
step "stop wpa_supplicant on it" pkill -f "[w]pa_supplicant.*$IFACE"
step "NetworkManager hands-off"  timeout 8 nmcli device set "$IFACE" managed no

# Persist the hands-off across reload/replug. Harmless if NM is not installed.
if [ -d /etc/NetworkManager/conf.d ]; then
    printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$IFACE" \
        > "/etc/NetworkManager/conf.d/wfb-$IFACE.conf" 2>/dev/null \
        && ok "keyfile written for next boot" || warn "could not write NM keyfile"
fi

step "link down"                 ip link set "$IFACE" down
step "set type monitor"          iw dev "$IFACE" set monitor otherbss
step "link up"                   ip link set "$IFACE" up
step "set channel $CHANNEL"      iw dev "$IFACE" set channel "$CHANNEL" "$BANDWIDTH"

# Some builds of this driver refuse the channel while the link is up.
if ! timeout 8 iw dev "$IFACE" info 2>/dev/null | grep -q "$FREQ MHz"; then
    warn "channel did not take while up — retrying with the link down"
    step "link down"              ip link set "$IFACE" down
    step "set channel (link down)" iw dev "$IFACE" set channel "$CHANNEL" "$BANDWIDTH"
    step "link up"                ip link set "$IFACE" up
fi

step "txpower $TXPOWER_MBM mBm"  iw dev "$IFACE" set txpower fixed "$TXPOWER_MBM"

echo
echo "== 2 s later, did anything steal it back? =="
sleep 2
INFO=$(timeout 8 iw dev "$IFACE" info) || INFO="(iw dev info HUNG or failed — the driver is wedged)"
echo "$INFO" | sed 's/^/  /'
echo

TYPE_OK=0; CH_OK=0
echo "$INFO" | grep -q 'type monitor' && TYPE_OK=1
echo "$INFO" | grep -q "$FREQ MHz"    && CH_OK=1

[ "$TYPE_OK" = 1 ] && ok "type monitor"              || bad "NOT in monitor mode"
[ "$CH_OK"   = 1 ] && ok "on $FREQ MHz ($CHANNEL)"   || bad "NOT on $FREQ MHz"

if [ "$TYPE_OK" = 1 ] && [ "$CH_OK" = 1 ] && [ "$FAILED" = 0 ]; then
    echo
    printf '%sthis end is ready%s\n' "$G" "$Z"
    echo "  on the GROUND laptop next:  sudo ./gcs.sh"
    echo "  on the DRONE  laptop next:  sudo ./drone.sh"
    exit 0
fi

echo
printf '%sradio is NOT ready.%s Kernel messages from this run:\n' "$R" "$Z"
dmesg 2>/dev/null | tail -25 | sed 's/^/  | /' || echo "  (dmesg unreadable)"
exit 1
