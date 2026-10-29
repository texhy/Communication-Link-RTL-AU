#!/bin/bash
# Build a single file to carry to the GROUND laptop.
#
# It contains the scripts, the wfb-ng binaries, BOTH keys (so the two ends
# match) and, unless you say otherwise, the driver source — so the ground
# laptop needs no internet at all.
#
# Usage:  ./make-gcs-bundle.sh              with driver source (~40 MB)
#         ./make-gcs-bundle.sh --no-driver  scripts only (~1 MB)
set -eu
source "$(dirname "$0")/lib.sh"
WITH_DRIVER=1
[ "${1:-}" = "--no-driver" ] && WITH_DRIVER=0
OUT="$HOME/rtlu-wfb-gcs.tar.gz"
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/rtlu-wfb"

cp "$HERE"/*.sh "$HERE/README.md" "$STAGE/rtlu-wfb/" 2>/dev/null || true
cp -r "$HERE/bin" "$HERE/keys" "$STAGE/rtlu-wfb/"
rm -f "$STAGE/rtlu-wfb/make-gcs-bundle.sh"
# bin-local/ is linked against THIS machine's libraries; the other end runs
# build-wfb.sh itself if bin/ does not suit it.

if [ "$WITH_DRIVER" = 1 ]; then
    SRC="$HOME/rtl8812au"
    if [ -f "$SRC/Makefile" ]; then
        echo "including driver source from $SRC ..."
        # Ship source only. Object files built against THIS kernel would
        # confuse the DKMS build on a machine running a different one.
        rsync -a \
            --exclude '.git' --exclude '*.o' --exclude '*.ko' \
            --exclude '*.mod' --exclude '*.mod.c' --exclude '.*.cmd' \
            --exclude 'Module.symvers' --exclude 'modules.order' \
            --exclude '.tmp_versions' \
            "$SRC/" "$STAGE/rtlu-wfb/driver-src/" \
          || { bad "rsync failed"; exit 1; }
        rm -rf "$STAGE/rtlu-wfb/driver-src/.git"
    else
        warn "no driver source at $SRC — the ground laptop will need internet"
    fi
fi

tar -czf "$OUT" -C "$STAGE" rtlu-wfb
echo
ok "built $OUT  ($(du -h "$OUT" | cut -f1))"
cat <<TXT

Copy it to the ground laptop (USB stick, or over your normal wifi):

    scp "$OUT" user@gcs-laptop:~/

Then on the GROUND laptop:

    tar -xzf ~/rtlu-wfb-gcs.tar.gz -C ~
    cd ~/rtlu-wfb
    sudo ./setup-driver.sh      # once, needs a reboot only if Secure Boot blocks it
    ./verify.sh                 # must reach "0 failed"
    sudo ./radio.sh             # same channel as the drone laptop
    sudo ./gcs.sh               # leave running
    ./view.sh                   # in a second terminal
TXT
