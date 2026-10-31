#!/bin/bash
# Field preflight. Run this after powering the Pi, BEFORE starting the tracker.
# Read-only -- changes nothing, safe to run any time.
#
#   ~/wfblink/preflight.sh
export LC_ALL=C PATH=$PATH:/usr/sbin:/sbin
cd "$(dirname "$0")" && . ./config.sh
G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; Z=$'\033[0m'
P=0; F=0
ok(){ printf "  ${G}OK  ${Z} %s\n" "$1"; P=$((P+1)); }
no(){ printf "  ${R}FAIL${Z} %s\n" "$1"; F=$((F+1)); }
wn(){ printf "  ${Y}warn${Z} %s\n" "$1"; }

echo "=== HARDWARE ==="
lsusb | grep -q 0bda:881a && ok "RTL8812AU on USB" || no "RTL8812AU MISSING -- replug it"
[ -e /dev/video0 ] && ok "camera /dev/video0" || no "camera MISSING -- replug it"
[ -e /dev/hailo0 ] && ok "Hailo /dev/hailo0" || no "Hailo MISSING"

echo
echo "=== DRIVER (the one that kills the link) ==="
D=$(basename "$(readlink -f /sys/class/net/$IFACE/device/driver 2>/dev/null)" 2>/dev/null)
[ "$D" = rtl88xxau_wfb ] && ok "$IFACE on $D" || no "$IFACE on '${D:-nothing}' -- expected rtl88xxau_wfb"
R88=$(lsmod | grep -c rtw88)
[ "$R88" -eq 0 ] && ok "rtw88 blocked (0 modules)" || no "rtw88 LOADED ($R88) -- it will steal the adapter"

echo
echo "=== RADIO ==="
I=$(iw dev "$IFACE" info 2>/dev/null)
echo "$I" | grep -q 'type monitor' && ok "monitor mode" || no "NOT monitor -- sudo systemctl restart wfb-radio"
FREQ=$((5000 + 5*CHANNEL)); [ "$CHANNEL" -le 14 ] && FREQ=$((2407 + 5*CHANNEL))
echo "$I" | grep -q "$FREQ MHz" && ok "channel $CHANNEL ($FREQ MHz)" || no "wrong channel -- GCS must match"
echo "$I" | grep -oE 'txpower [0-9.]+ dBm' | head -1 | sed 's/^/       /'

echo
echo "=== TUNING (silently reverts if a package update lands) ==="
RM=$(cat /proc/sys/net/core/rmem_max)
[ "$RM" -ge 26214400 ] && ok "rmem_max $RM" || no "rmem_max $RM too small -- packets WILL drop (want 26214400)"

echo
echo "=== SERVICES (all five must be active) ==="
for u in wfb-radio wfb-bridge wfb-tx-video wfb-tx-telem wfb-telem; do
  s=$(systemctl is-active $u)
  [ "$s" = active ] && ok "$u" || no "$u is $s"
done
M=$(pgrep -af "wfb_tx -p 0" | grep -o '\-M [0-9]*' | head -1)
[ -n "$M" ] && ok "transmitting at ${M#-M } (MCS)" || no "video transmitter not running"
[ -p "$FIFO" ] && ok "FIFO $FIFO ready for the tracker" || no "FIFO missing -- restart wfb-bridge"

echo
echo "=== KEYS ==="
[ -r "$KEYS/drone.key" ] && ok "drone.key present ($(md5sum "$KEYS/drone.key" | cut -c1-8))" || no "drone.key MISSING"
wn "the GCS must hold the matching gs.key, md5 $(md5sum "$KEYS/gs.key" 2>/dev/null | cut -c1-8)"

echo
echo "=== HEALTH ==="
echo "       temp $(vcgencmd measure_temp 2>/dev/null | cut -d= -f2)  throttled $(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)  disk $(df -h / | awk 'NR==2{print $4}') free"
T=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
[ "$T" = "0x0" ] && ok "never throttled" || wn "throttle flags $T -- check the power supply"

echo
echo "=== TRACKER ==="
if pgrep -f balloon_tracker_hailo >/dev/null; then
  ok "tracker RUNNING"
  IN=$(sudo journalctl -u wfb-tx-video -n 3 --no-pager -o cat 2>/dev/null | awk -F'\t' '/PKT/{split($3,f,":"); if(f[2]+0>0){print f[2]; exit}}')
  [ -n "$IN" ] && ok "radio carrying $IN pkt/s" || no "tracker running but NOTHING reaching the radio"
else
  wn "tracker not running -- start it with:"
  echo "         cd ~/balloon_hailo && python3 balloon_tracker_hailo.py --video 0 --out $FIFO"
fi

echo
printf "  ${G}%d passed${Z}, ${R}%d failed${Z}\n" "$P" "$F"
[ "$F" -eq 0 ] && echo "  READY -- start the tracker." || echo "  FIX THE FAILURES FIRST."
exit $(( F > 0 ))
