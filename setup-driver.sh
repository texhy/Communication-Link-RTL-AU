#!/bin/bash
# Install the patched RTL8812AU driver. Run this ONCE per laptop.
#
# The stock Realtek driver can enter monitor mode but refuses to INJECT, which
# is the one thing wfb-ng needs. svpcom's fork removes that restriction and
# registers itself as 88XXau_wfb.
#
# Usage:  sudo ./setup-driver.sh
set -u
NAME=rtl8812au
VER=5.2.20.2
REPO=https://github.com/svpcom/rtl8812au.git

[ "$EUID" -eq 0 ] || { echo "run me with sudo" >&2; exit 1; }
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="$(getent passwd "$REAL_USER" | cut -d: -f6)"
SRC="$REAL_HOME/rtl8812au"      # MUST be a path with no spaces — the Makefile
                                # splits on them and the build fails cryptically
HERE="$(cd "$(dirname "$0")" && pwd)"

step(){ echo; echo "---- $* ----"; }

step "0. build dependencies"
# Debian/Ubuntu and Arch name every one of these differently, and Arch's
# headers package tracks the kernel PACKAGE (linux, linux-lts, linux-zen...)
# rather than the running version string.
if command -v apt-get >/dev/null; then
    DISTRO=debian
    apt-get update -qq || true
    apt-get install -y dkms build-essential "linux-headers-$(uname -r)" bc git \
                       libsodium-dev libpcap-dev iw v4l-utils rfkill \
                       gstreamer1.0-tools gstreamer1.0-plugins-good \
                       gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly \
                       gstreamer1.0-libav || echo "(apt-get had problems — continuing)"
elif command -v pacman >/dev/null; then
    DISTRO=arch
    # work out which kernel is running so we fetch the matching headers
    case "$(uname -r)" in
        *-lts)  KHDR=linux-lts-headers ;;
        *-zen)  KHDR=linux-zen-headers ;;
        *-hardened) KHDR=linux-hardened-headers ;;
        *)      KHDR=linux-headers ;;
    esac
    echo "arch kernel headers package: $KHDR"
    # Every installed gst* package goes in the same transaction: they pin each
    # other to an exact version (e.g. gst-plugin-gtk needs gstreamer=1.28.6-2),
    # so adding plugins alone fails once the repo has moved on.
    GST_INSTALLED=$(pacman -Qq 2>/dev/null | grep -E '^gst' | tr '\n' ' ')
    # shellcheck disable=SC2086
    pacman -Sy --needed --noconfirm $GST_INSTALLED dkms base-devel "$KHDR" bc git \
           libsodium libpcap iw v4l-utils \
           gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad \
           gst-plugins-ugly gst-libav || echo "(pacman had problems — continuing)"
    # rfkill is part of util-linux on Arch; nothing extra to install
else
    DISTRO=unknown
    echo "WARNING: neither apt-get nor pacman found."
    echo "Install by hand: dkms, a compiler toolchain, kernel headers for $(uname -r),"
    echo "libsodium (dev), libpcap (dev), iw, v4l-utils, rfkill, and gstreamer with"
    echo "the good/bad/ugly/libav plugin sets. Then rerun."
fi
echo "distro: $DISTRO"

step "0b. headers sanity check"
if [ -d "/lib/modules/$(uname -r)/build" ]; then
    echo "ok: /lib/modules/$(uname -r)/build"
else
    echo "FAIL: no kernel headers for the RUNNING kernel $(uname -r)."
    echo "      On Arch this usually means you updated the kernel but have not"
    echo "      rebooted — the headers installed are for the NEW kernel while you"
    echo "      are still running the old one. Reboot, then rerun this script."
    exit 1
fi

step "1. driver source"
if [ -f "$SRC/Makefile" ]; then
    echo "using existing $SRC"
elif [ -f "$HERE/driver-src/Makefile" ]; then
    echo "copying bundled source to $SRC"
    cp -r "$HERE/driver-src" "$SRC"
    chown -R "$REAL_USER" "$SRC"
else
    echo "cloning $REPO into $SRC"
    sudo -u "$REAL_USER" git clone --depth 1 "$REPO" "$SRC" \
        || { echo "FAIL: no source and no network"; exit 1; }
fi

step "1b. local driver patches"
# patches/*.patch fix the driver for kernels newer than upstream supports --
# notably kernel 7.x, where svpcom's driver otherwise oopses in
# cfg80211_rtw_del_key on the first link-down and wedges all networking until
# reboot. Each patch is applied once; one already in the tree is skipped.
for pf in "$HERE"/patches/*.patch; do
    [ -e "$pf" ] || continue
    if (cd "$SRC" && git apply --check -R "$pf" 2>/dev/null); then
        echo "already applied: $(basename "$pf")"
    elif (cd "$SRC" && git apply "$pf"); then
        echo "applied: $(basename "$pf")"
        chown -R "$REAL_USER" "$SRC"
    else
        echo "FAIL: $(basename "$pf") does not apply to $SRC — driver source changed upstream?"
        exit 1
    fi
done

step "2. clear stale DKMS state"
dkms remove -m "$NAME" -v "$VER" --all 2>/dev/null && echo "removed old registration" \
    || echo "nothing registered (fine)"
rm -rf "/usr/src/${NAME}-${VER}"

step "3. copy into /usr/src"
cp -r "$SRC" "/usr/src/${NAME}-${VER}"

step "4. dkms add"
dkms add -m "$NAME" -v "$VER" || exit 1

step "5. dkms build (a minute or two)"
if ! dkms build -m "$NAME" -v "$VER"; then
    echo "BUILD FAILED. Last 20 lines:"
    tail -20 "/var/lib/dkms/${NAME}/${VER}/build/make.log" 2>/dev/null
    exit 1
fi

step "6. dkms install"
dkms install -m "$NAME" -v "$VER" --force || exit 1

step "6b. block the in-tree rtw88 driver"
# Kernels from ~6.15 ship an in-tree rtw88 driver for the RTL8812AU. It wins
# the race against 88XXau_wfb on hotplug, fails to download firmware
# ("write 0x1000 ... failed: -71"), and the adapter then drops off the USB bus
# completely -- lsusb shows nothing and it looks like a dead adapter or a bad
# cable. rtw88 also cannot inject, so it is useless for wfb-ng even when it
# does work. Observed on a Pi 5 at kernel 6.18; absent on kernel 6.8.
cat > /etc/modprobe.d/wfb-blacklist-rtw88.conf <<'BL'
blacklist rtw88_8812au
blacklist rtw88_8812a
blacklist rtw88_8814au
install rtw88_8812au /bin/false
install rtw88_8812a  /bin/false
BL
for m in rtw88_8812au rtw88_8812a rtw88_88xxa; do
    modprobe -r "$m" 2>/dev/null && echo "  unloaded $m"
done
echo "ok: in-tree rtw88 blocked for this chip"

step "7. load"
depmod -a
modprobe -r 88XXau_wfb 2>/dev/null || true
if ! modprobe 88XXau_wfb; then
    echo "modprobe FAILED:"; dmesg | tail -15
    dmesg | tail -40 | grep -qi 'key was rejected' && {
        echo ">>> SECURE BOOT is blocking this unsigned module."
        echo ">>> Disable Secure Boot in BIOS, or sign the module."; }
    exit 1
fi

step "8. verify"
found=0
for d in /sys/class/net/*; do
    i=$(basename "$d"); [ -d "$d/wireless" ] || continue
    drv=$(basename "$(readlink -f "$d/device/driver" 2>/dev/null)" 2>/dev/null)
    echo "  $i -> $drv"
    case "$drv" in rtl88xxau_wfb|88XXau_wfb) found=1 ;; esac
done
echo
if [ "$found" = 1 ]; then
    echo "*** SUCCESS — adapter bound to the patched driver ***"
    echo "next:  ./build-wfb.sh     (compiles wfb-ng for this machine)"
    echo "then:  ./verify.sh"
else
    echo "Module loaded but nothing bound to it."
    echo "UNPLUG the adapter and plug it back in -- if the in-tree rtw88 driver"
    echo "had already grabbed and dropped it, the device is off the bus and only"
    echo "a physical replug re-enumerates it. Then run ./verify.sh"
fi
