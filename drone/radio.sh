#!/bin/bash
# Put the RTL8812AU into monitor mode. Run once per boot, before anything else.
#
# Touches ONLY $IFACE (wlan1). wlan0 -- the Pi's own wifi carrying your ssh --
# is never referenced, so this is safe to run remotely.
#
# Retries internally: NetworkManager often only completes its unmanage DURING
# the first pass, so the first attempt lands in 'managed' and the second
# sticks. Doing that here means callers get one command that just works.
set -u
cd "$(dirname "$0")" && . ./config.sh
export PATH=$PATH:/usr/sbin:/sbin
[ "$EUID" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }

FREQ=$((5000 + 5*CHANNEL)); [ "$CHANNEL" -le 14 ] && FREQ=$((2407 + 5*CHANNEL))

[ -d "/sys/class/net/$IFACE" ] || { echo "FAIL: no $IFACE. Is the adapter plugged in?"; exit 1; }
DRV=$(basename "$(readlink -f /sys/class/net/$IFACE/device/driver)")
case "$DRV" in
  rtl88xxau_wfb|88XXau_wfb) : ;;
  *) echo "FAIL: $IFACE is on '$DRV', not the patched driver."
     [ "$(lsmod | grep -c rtw88)" -gt 0 ] && echo "      rtw88 is loaded -- see /etc/modprobe.d/wfb-blacklist-rtw88.conf, then REPLUG."
     exit 1 ;;
esac

echo "interface : $IFACE   driver: $DRV"
echo "channel   : $CHANNEL ($FREQ MHz) $BANDWIDTH   txpower ${TXPOWER_MBM} mBm"

attempt () {
  timeout 10 rfkill unblock all 2>/dev/null
  timeout 8  nmcli device set "$IFACE" managed no >/dev/null 2>&1
  printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$IFACE" \
    > "/etc/NetworkManager/conf.d/wfb-$IFACE.conf" 2>/dev/null
  timeout 10 ip link set "$IFACE" down          || return 1
  timeout 10 iw dev "$IFACE" set monitor otherbss || return 1
  timeout 10 ip link set "$IFACE" up            || return 1
  timeout 10 iw dev "$IFACE" set channel "$CHANNEL" "$BANDWIDTH" || return 1
  timeout 10 iw dev "$IFACE" set txpower fixed "$TXPOWER_MBM" 2>/dev/null
  sleep 2
  local info; info=$(timeout 8 iw dev "$IFACE" info) || return 1
  echo "$info" | grep -q 'type monitor' && echo "$info" | grep -q "$FREQ MHz"
}

for try in 1 2 3; do
  if attempt; then
    timeout 8 iw dev "$IFACE" info | grep -E 'type|channel|txpower' | sed 's/^/  /'
    echo "  READY (pass $try)"
    exit 0
  fi
  echo "  pass $try did not stick, retrying..."
  sleep 1
done

echo "  NOT READY after 3 passes"
timeout 8 iw dev "$IFACE" info 2>&1 | sed 's/^/  /'
dmesg 2>/dev/null | tail -10 | sed 's/^/  | /'
exit 1
