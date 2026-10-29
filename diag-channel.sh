#!/bin/bash
# Isolate the `iw set channel` SIGKILL on the RTL8812AU.
#
# Monitor mode works and link-up works; only the channel-set call dies, and it
# wedges the driver so every later query to that phy blocks. So each attempt
# below RELOADS the module first — otherwise attempt 2 onward would just be
# measuring the wreckage left by attempt 1.
#
# Every call is time-limited. Nothing here transmits.
#
# Usage:  sudo ./diag-channel.sh
set -u
source "$(dirname "$0")/lib.sh"
need_root

MOD=88XXau_wfb
IFACE="$(find_radio 1 2>/dev/null || true)"
LOG=$(mktemp /tmp/diag-channel-XXXXXX.log)
declare -a RESULT

dm_mark() { dmesg 2>/dev/null | wc -l; }
dm_since() { dmesg 2>/dev/null | tail -n +$(( $1 + 1 )); }

# ---------------------------------------------------------------- baseline
printf '%sbaseline%s\n' "$B" "$Z"
echo "  kernel        : $(uname -r)"
echo "  module        : $(modinfo -F version "$MOD" 2>/dev/null || echo '?')"
echo "  dkms          : $(dkms status 2>/dev/null | grep -i 8812 | tr '\n' ' ' || echo 'not registered')"
SB=$(mokutil --sb-state 2>/dev/null | head -1)
[ -n "$SB" ] || SB=$(bootctl status 2>/dev/null | grep -m1 -i 'secure boot' | sed 's/^ *//')
echo "  secure boot   : ${SB:-unknown (no mokutil or bootctl)}"
echo "  regulatory    : $(iw reg get 2>/dev/null | grep -m1 country || echo '?')"
BLOG="/var/lib/dkms/rtl8812au/5.2.20.2/build/make.log"
if [ -f "$BLOG" ]; then
    W=$(grep -ci 'warning' "$BLOG" 2>/dev/null || echo 0)
    echo "  build warnings: $W"
    grep -i 'warning' "$BLOG" 2>/dev/null | grep -iE 'chan|monitor|cfg80211' | head -3 | sed 's/^/      /'
fi

# ---------------------------------------------------------------- helpers
reset_driver() {
    timeout 25 modprobe -r "$MOD" 2>/dev/null
    local rc=$?
    [ $rc -eq 124 ] && { echo "       modprobe -r HUNG — driver is unrecoverably wedged"; return 1; }
    sleep 1
    timeout 25 modprobe "$MOD" 2>/dev/null || { echo "       modprobe failed"; return 1; }
    local i=0 iface=""
    while [ $i -lt 15 ]; do
        iface=$(find_radio 1 2>/dev/null || true)
        [ -n "$iface" ] && break
        sleep 1; i=$((i+1))
    done
    [ -n "$iface" ] || { echo "       interface never reappeared"; return 1; }
    IFACE="$iface"
    timeout 8 nmcli device set "$IFACE" managed no >/dev/null 2>&1 || true
    return 0
}

run() {   # run() <label> <cmd...>  -> prints status, sets RC
    local label="$1"; shift
    local out
    out=$(timeout 15 "$@" 2>&1); RC=$?
    printf '       %-30s ' "$label"
    case $RC in
        0)   printf '%sok%s\n' "$G" "$Z" ;;
        124) printf '%shung (15s)%s\n' "$R" "$Z" ;;
        137) printf '%sSIGKILLed%s\n' "$R" "$Z" ;;
        *)   printf '%sexit %s%s\n' "$Y" "$RC" "$Z" ;;
    esac
    [ -n "$out" ] && echo "$out" | sed 's/^/          | /'
}

# attempt <n> <description> <when: up|down> <cmd...>
attempt() {
    local n="$1" desc="$2" when="$3"; shift 3
    head2 "attempt $n — $desc"
    if ! reset_driver; then RESULT+=("$n|$desc|driver reset failed"); return; fi
    echo "       interface $IFACE reloaded clean"
    # the interface name is only known after the reload, so the callers pass
    # @IF@ and we substitute it here
    local -a CMD=(); local a
    for a in "$@"; do CMD+=("${a//@IF@/$IFACE}"); done
    local mark; mark=$(dm_mark)

    run "link down"        ip link set "$IFACE" down
    run "set type monitor" iw dev "$IFACE" set monitor otherbss
    if [ "$when" = up ]; then
        run "link up"      ip link set "$IFACE" up
        run "THE CHANNEL CALL" "${CMD[@]}"
    else
        run "THE CHANNEL CALL" "${CMD[@]}"
        local crc=$RC
        run "link up"      ip link set "$IFACE" up
        RC=$crc
    fi
    local crc=$RC

    local info
    info=$(timeout 8 iw dev "$IFACE" info 2>&1)
    if [ $? -eq 124 ]; then
        printf '       %-30s %sHUNG — driver wedged%s\n' "iw dev info" "$R" "$Z"
        RESULT+=("$n|$desc|CHANNEL rc=$crc, then info HUNG")
    else
        local got
        got=$(echo "$info" | grep -oE 'channel [0-9]+ \([0-9]+ MHz\), width: [0-9]+' | head -1)
        local typ; typ=$(echo "$info" | grep -oE 'type [a-z]+' | head -1)
        printf '       %-30s %s / %s\n' "now reports" "${typ:-?}" "${got:-no channel}"
        if [ "$crc" = 0 ] && [ -n "$got" ]; then
            RESULT+=("$n|$desc|${G}WORKS${Z} — $got")
        else
            RESULT+=("$n|$desc|rc=$crc, reports ${got:-nothing}")
        fi
    fi

    local new; new=$(dm_since "$mark")
    if [ -n "$new" ]; then
        echo "       kernel said:"
        echo "$new" | tail -12 | sed 's/^/          | /'
        echo "$new" | grep -qiE 'BUG|oops|call trace|null pointer|general protection' \
            && printf '       %s>>> KERNEL CRASH in the driver <<<%s\n' "$R" "$Z"
        echo "$new" | grep -qiE 'out of memory|killed process' \
            && printf '       %s>>> OOM KILL <<<%s\n' "$R" "$Z"
    else
        echo "       kernel said nothing"
    fi
}

F165=$(ch2freq 165)
attempt 1 "channel 165 HT20, link up  (current failing case)" up \
          iw dev @IF@ set channel 165 HT20
attempt 2 "channel 165, no bandwidth arg"                      up \
          iw dev @IF@ set channel 165
attempt 3 "channel 165 NOHT"                                   up \
          iw dev @IF@ set channel 165 NOHT
attempt 4 "freq $F165 HT20 instead of channel number"          up \
          iw dev @IF@ set freq "$F165" HT20
attempt 5 "channel 165 HT20 while link is DOWN"                down \
          iw dev @IF@ set channel 165 HT20
attempt 6 "channel 1 HT20 (2.4 GHz) — band-specific?"          up \
          iw dev @IF@ set channel 1 HT20
attempt 7 "channel 149 HT20 — is 165 itself the trigger?"      up \
          iw dev @IF@ set channel 149 HT20

head2 "summary"
printf '  %-3s %-48s %s\n' "#" "attempt" "outcome"
for r in "${RESULT[@]}"; do
    IFS='|' read -r n d o <<< "$r"
    printf '  %-3s %-48s %b\n' "$n" "$d" "$o"
done
echo
echo "If one attempt says WORKS, that is the call radio.sh should use —"
echo "tell me which number and I will change it."
echo "If they all die with a KERNEL CRASH, the driver build is the problem,"
echo "not the command, and we switch driver source."
rm -f "$LOG"
