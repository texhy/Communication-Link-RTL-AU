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
if command -v pacman >/dev/null; then
    # Arch: headers must match the kernel package actually running (linux,
    # linux-lts, linux-zen ...), so ask pacman which package owns it.
    KPKG=$(pacman -Qqo "/usr/lib/modules/$(uname -r)/vmlinuz" 2>/dev/null | head -1)
    KPKG="${KPKG:-linux}"
    echo "kernel package: $KPKG  -> headers: ${KPKG}-headers"
    # Every installed gst* package goes in the same transaction: they pin each
    # other to an exact version (e.g. gst-plugin-gtk needs gstreamer=1.28.6-2),
    # so adding plugins alone fails once the repo has moved on.
    GST_INSTALLED=$(pacman -Qq 2>/dev/null | grep -E '^gst' | tr '\n' ' ')
    # shellcheck disable=SC2086
    pacman -S --needed --noconfirm $GST_INSTALLED dkms base-devel git "${KPKG}-headers" \
                   libsodium libpcap iw v4l-utils util-linux bc \
                   gstreamer gst-plugins-base gst-plugins-good \
                   gst-plugins-bad gst-plugins-ugly gst-libav \
        || echo "(pacman had problems — continuing)"
    pacman -Q "${KPKG}-headers" 2>/dev/null | grep -q "$(uname -r | sed 's/-/./')" \
        || echo ">>> headers do not match the running kernel $(uname -r) — if the build fails, reboot into the updated kernel"
else
    apt-get install -y dkms build-essential "linux-headers-$(uname -r)" \
                       libsodium23 iw v4l-utils rfkill \
                       gstreamer1.0-tools gstreamer1.0-plugins-good \
                       gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly \
                       gstreamer1.0-libav || echo "(apt-get had problems — continuing)"
fi

step "0b. keep the in-kernel rtw88 driver off the adapter"
# Kernels >= 6.14 ship rtw88_8812au, which claims 0bda:8812/881a first. It
# can do monitor mode but not the injection wfb-ng needs, and while it holds
# the device 88XXau_wfb never binds.
if modinfo rtw88_8812au >/dev/null 2>&1; then
    printf 'blacklist rtw88_8812au\n' > /etc/modprobe.d/wfb-rtw88-blacklist.conf
    echo "blacklisted rtw88_8812au (/etc/modprobe.d/wfb-rtw88-blacklist.conf)"
    modprobe -r rtw88_8812au 2>/dev/null && echo "unloaded rtw88_8812au" || true
else
    echo "this kernel has no rtw88_8812au (fine)"
fi

step "0c. wfb-ng binaries (before the driver, so a driver failure does not block selftest)"
if ldd "$HERE/bin/wfb_tx" "$HERE/bin/wfb_rx" 2>/dev/null | grep -q 'not found'; then
    echo "bundled bin/ does not run here (library versions differ) — building locally"
    sudo -u "$REAL_USER" HOME="$REAL_HOME" "$HERE/build-wfb.sh" || echo ">>> build-wfb.sh failed — see above"
else
    echo "bundled bin/ runs here"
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
# patches/*.patch fix the driver for kernels newer than upstream supports.
# Each is applied once; one that is already in the tree is skipped.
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
