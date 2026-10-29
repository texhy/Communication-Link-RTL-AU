#!/bin/bash
# Build wfb_tx / wfb_rx / wfb_tx_cmd from source on THIS machine.
#
# The binaries in bin/ were built on Ubuntu and link libsodium.so.23 and
# libpcap.so.0.8. Arch (and other rolling distros) ship libsodium.so.26 and
# libpcap.so.1, so those binaries will not start there. This builds the same
# wfb-ng commit locally and puts the result in bin-local/, which lib.sh
# prefers over bin/ when it exists.
#
# The commit is pinned to the one bin/ was built from, so both ends speak the
# same wire protocol. Do not bump it on one side only.
#
# Usage:  ./build-wfb.sh        (no root needed)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO=https://github.com/svpcom/wfb-ng.git
COMMIT=3504a387                 # matches bin/wfb_rx "26.8.27.51673-3504a387"
SRC="$HOME/wfb-ng-src"
OUT="$HERE/bin-local"

[ "$EUID" -ne 0 ] || { echo "run me as your normal user, not with sudo" >&2; exit 1; }

echo "---- 1. source ($COMMIT) ----"
if [ -d "$SRC/.git" ]; then
    echo "using existing $SRC"
    git -C "$SRC" fetch -q origin || echo "(fetch failed — using what is there)"
else
    git clone -q "$REPO" "$SRC" || { echo "FAIL: cannot clone $REPO"; exit 1; }
fi
git -C "$SRC" checkout -q "$COMMIT" || { echo "FAIL: commit $COMMIT not found"; exit 1; }

echo "---- 2. build ----"
make -C "$SRC" -j"$(nproc)" wfb_tx wfb_rx wfb_tx_cmd || {
    echo "BUILD FAILED — are libsodium, libpcap and base-devel installed?"
    echo "  Arch:   sudo pacman -S --needed base-devel libsodium libpcap"
    exit 1; }

echo "---- 3. install into bin-local/ ----"
mkdir -p "$OUT"
cp "$SRC/wfb_tx" "$SRC/wfb_rx" "$SRC/wfb_tx_cmd" "$OUT/"
if ldd "$OUT/wfb_tx" "$OUT/wfb_rx" | grep -q 'not found'; then
    echo "FAIL: built, but libraries still do not resolve:"
    ldd "$OUT/wfb_tx" "$OUT/wfb_rx" | grep 'not found'
    exit 1
fi
"$OUT/wfb_rx" 2>&1 | grep -oE 'WFB-ng version [^ ,]+' | head -1
echo
echo "*** wfb-ng built into $OUT ***"
echo "next:  ./verify.sh"
