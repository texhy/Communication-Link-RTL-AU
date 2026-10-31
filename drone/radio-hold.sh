#!/bin/bash
# Set monitor mode, then HOLD it.
#
# The first version was a systemd oneshot with RemainAfterExit=yes. It set
# monitor mode at boot and reported 'active' forever after -- including after
# NetworkManager or wpa_supplicant quietly took wlan1 back, dropped it to
# 'managed' and reset txpower to 18 dBm. Everything looked healthy and no video
# could leave the aircraft.
#
# Now it re-checks every few seconds and re-asserts if the radio has moved.
# Touches ONLY $IFACE; wlan0 is never referenced.
set -u
cd "$(dirname "$0")" && . ./config.sh
export PATH=$PATH:/usr/sbin:/sbin
FREQ=$((5000 + 5*CHANNEL)); [ "$CHANNEL" -le 14 ] && FREQ=$((2407 + 5*CHANNEL))

healthy() {
    local i; i=$(timeout 8 iw dev "$IFACE" info 2>/dev/null) || return 1
    echo "$i" | grep -q 'type monitor' || return 1
    echo "$i" | grep -q "$FREQ MHz"    || return 1
    return 0
}

# The Pi boots into regulatory domain 00 ("world"), which caps 5 GHz at
# 20 dBm, marks 5735-5835 PASSIVE-SCAN, and DISABLES channels 169 and 173
# outright -- "(extension) channel is disabled", errno -22. Setting the real
# domain unlocks 149-173 at 30 dBm. This has to happen before any channel is
# set, and it does not survive a reboot, so it lives here.
REGDOMAIN="${REGDOMAIN:-PK}"
iw reg set "$REGDOMAIN" 2>/dev/null
sleep 2
echo "regulatory domain: $(iw reg get 2>/dev/null | awk '/^country/{print $2; exit}')"

echo "holding $IFACE in monitor mode on channel $CHANNEL ($FREQ MHz)"
FAILS=0
while true; do
    if healthy; then
        FAILS=0
    else
        FAILS=$((FAILS+1))
        echo "radio not healthy (strike $FAILS) -- re-asserting"
        timeout 10 rfkill unblock all 2>/dev/null
        timeout 8  nmcli device set "$IFACE" managed no >/dev/null 2>&1
        timeout 10 ip link set "$IFACE" down
        timeout 10 iw dev "$IFACE" set monitor otherbss
        timeout 10 ip link set "$IFACE" up
        timeout 10 iw dev "$IFACE" set channel "$CHANNEL" "$BANDWIDTH"
        timeout 10 iw dev "$IFACE" set txpower fixed "$TXPOWER_MBM" 2>/dev/null
        sleep 2
        healthy && echo "  recovered" || echo "  still not healthy"
        # a wedged driver needs the adapter replugged; say so rather than spin
        [ "$FAILS" -ge 10 ] && { echo "  10 consecutive failures -- the adapter may need a physical replug"; FAILS=0; }
    fi
    sleep 5
done
