#!/bin/bash
# Build a single file to carry to the OTHER machine. Either role — the package
# is symmetric and AGENT-SETUP.md routes the recipient to drone or ground.
#
# Contains the scripts, BOTH keys (so the two ends match) and, unless you say
# otherwise, the driver source. The wfb-ng binaries are NOT included: they are
# architecture-specific and the recipient builds them with build-wfb.sh.
#
# Usage:  ./make-bundle.sh              with driver source (~22 MB)
#         ./make-bundle.sh --no-driver  scripts only (~100 KB, emailable)
set -eu
source "$(dirname "$0")/lib.sh"
WITH_DRIVER=1
[ "${1:-}" = "--no-driver" ] && WITH_DRIVER=0
OUT="$HOME/rtlu-wfb-bundle.tar.gz"
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/rtlu-wfb"

# every doc, not just the README — AGENT-SETUP*.md is what the recipient reads
cp "$HERE"/*.sh "$HERE"/*.md "$STAGE/rtlu-wfb/" || { echo "copy failed" >&2; exit 1; }
cp -r "$HERE/keys" "$STAGE/rtlu-wfb/"
# bin/ is per-machine build output -- the recipient runs build-wfb.sh for its
# own architecture, so shipping ours would be wrong at best and ARM-vs-x86
# broken at worst
rm -f "$STAGE/rtlu-wfb/make-bundle.sh"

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
        warn "no driver source at $SRC — the other machine will need network"
    fi
fi

tar -czf "$OUT" -C "$STAGE" rtlu-wfb
echo
ok "built $OUT  ($(du -h "$OUT" | cut -f1))"
cat <<TXT

Copy it to the other machine (USB stick, email the --no-driver one, or scp):

    scp "$OUT" user@other-machine:~/

Then there:

    tar -xzf ~/$(basename "$OUT") -C ~
    cd ~/rtlu-wfb
    cat AGENT-SETUP.md          # routes you to the drone or ground procedure
TXT
