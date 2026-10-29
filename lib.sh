# Shared helpers. Sourced, never run.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/config.sh"
BIN="$HERE/bin"
KEYS="$HERE/keys"

G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; B=$'\033[1m'; Z=$'\033[0m'
ok()   { printf '  %s[ ok ]%s %s\n'   "$G" "$Z" "$*"; }
bad()  { printf '  %s[FAIL]%s %s\n'   "$R" "$Z" "$*"; }
warn() { printf '  %s[warn]%s %s\n'   "$Y" "$Z" "$*"; }
head2(){ printf '\n%s%s%s\n' "$B" "$*" "$Z"; }
die()  { printf '%s%s%s\n' "$R" "$*" "$Z" >&2; exit 1; }

need_root() { [ "$EUID" -eq 0 ] || die "run me with sudo"; }

# Find the RTL8812AU by its driver, never by guessing wlan0.
find_radio() {
    local want="${1:-1}" n=0 i drv
    for d in /sys/class/net/*; do
        i=$(basename "$d")
        [ -d "$d/wireless" ] || continue
        drv=$(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null)
        case "$drv" in
            88XXau*|rtl88*) n=$((n+1)); [ "$n" -eq "$want" ] && { echo "$i"; return 0; } ;;
        esac
    done
    return 1
}

# 5 GHz channel number -> MHz
ch2freq() { echo $(( 5000 + 5 * $1 )); }

# Pick the best H.264 encoder this machine has. Prints a gst element string.
pick_encoder() {
    local br="$1"
    if gst-inspect-1.0 vah264enc >/dev/null 2>&1; then
        echo "vah264enc bitrate=$br key-int-max=15 b-frames=0|vah264enc (GPU)"
    elif gst-inspect-1.0 vaapih264enc >/dev/null 2>&1; then
        echo "vaapih264enc rate-control=cbr bitrate=$br keyframe-period=15 max-bframes=0|vaapih264enc (GPU, legacy)"
    else
        echo "x264enc tune=zerolatency speed-preset=ultrafast bitrate=$br key-int-max=15 bframes=0|x264enc (CPU)"
    fi
}

# Does the camera offer MJPG? Raw YUYV caps out at 10 fps at 720p on USB2.
cam_format() {
    local dev="$1"
    v4l2-ctl --list-formats-ext -d "$dev" 2>/dev/null | grep -q "'MJPG'" \
        && echo MJPG || echo YUYV
}
