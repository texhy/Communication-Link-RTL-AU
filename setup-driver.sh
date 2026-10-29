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
apt-get install -y dkms build-essential "linux-headers-$(uname -r)" \
                   libsodium23 iw v4l-utils rfkill \
                   gstreamer1.0-tools gstreamer1.0-plugins-good \
                   gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly \
                   gstreamer1.0-libav || echo "(apt-get had problems — continuing)"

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
    echo "next:  ./verify.sh"
else
    echo "Module loaded but nothing bound to it."
    echo "Unplug the adapter, plug it back in, then run ./verify.sh"
fi
