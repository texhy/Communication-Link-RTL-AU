#!/bin/bash
# Build wfb-ng from source for THIS machine. Run once per machine, after
# setup-driver.sh.
#
# Why this exists instead of shipping binaries: the drone may be ARM (a Pi) and
# the ground station x86-64, so one prebuilt binary cannot serve both. Worse,
# two machines built from different upstream commits can disagree about the
# wire format and the link just goes silent with no error. So both ends build
# from the single commit pinned below.
#
# Usage:  ./build-wfb.sh           build at the pinned commit
#         ./build-wfb.sh --head    build at upstream HEAD (then re-pin!)
set -u
source "$(dirname "$0")/lib.sh"

REPO=https://github.com/svpcom/wfb-ng.git
# Pinned so both ends match. To move it: run --head on one machine, put the
# commit it reports here, and rebuild BOTH ends.
PIN=59adeac0   # = Debian wfb-ng 26.10.2.80819-0~trixie, what the drone runs (gcs/GCS-INSTRUCTIONS.md)

SRC="$HOME/wfb-ng"
WANT_HEAD=0
[ "${1:-}" = "--head" ] && WANT_HEAD=1

head2 "source"
if [ -d "$SRC/.git" ]; then
    ok "using $SRC"
    git -C "$SRC" fetch -q origin || warn "fetch failed, using what is on disk"
else
    git clone -q "$REPO" "$SRC" || die "clone failed — no network?"
    ok "cloned to $SRC"
fi

if [ "$WANT_HEAD" = 1 ]; then
    git -C "$SRC" checkout -q "$(git -C "$SRC" rev-parse origin/HEAD 2>/dev/null || echo master)" \
        || git -C "$SRC" checkout -q master
    warn "building upstream HEAD — re-pin PIN in this script and rebuild the other end too"
else
    git -C "$SRC" checkout -q "$PIN" 2>/dev/null \
        || die "cannot check out pinned commit $PIN (shallow clone? delete $SRC and rerun)"
    ok "checked out pinned $PIN"
fi

head2 "build"
command -v gcc >/dev/null || die "no compiler — run sudo ./setup-driver.sh first"
[ -e /usr/include/sodium.h ] || die "libsodium-dev missing — run sudo ./setup-driver.sh first"
make -C "$SRC" clean >/dev/null 2>&1
if ! make -C "$SRC" all_bin >/tmp/wfb-build.log 2>&1; then
    bad "build failed — last 20 lines:"; tail -20 /tmp/wfb-build.log; exit 1
fi
ok "compiled"

head2 "install into bin/"
mkdir -p "$BIN"
for b in wfb_tx wfb_rx wfb_tx_cmd wfb_keygen; do
    if [ -x "$SRC/$b" ]; then
        cp "$SRC/$b" "$BIN/$b"
        printf '  %-12s %s\n' "$b" "$(file -b "$BIN/$b" | cut -d, -f2 | tr -d ' ')"
    else
        warn "$b was not produced"
    fi
done

VER=$("$BIN/wfb_rx" 2>&1 | grep -oE 'WFB-ng version [^,]*' | head -1)
echo
ok "$VER"
printf '%s  the OTHER machine must report this exact version.%s\n' "$Y" "$Z"
echo "    if it does not, rebuild it with this same script."
echo
echo "next: ./verify.sh"
