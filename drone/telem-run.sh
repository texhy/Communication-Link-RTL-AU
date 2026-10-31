#!/bin/bash
# Follow whichever tracks.csv the tracker is currently writing and ship rows to
# UDP for wfb_tx. Read-only on the tracker's files; the tracker does not know
# this exists and is unaffected if it dies.
set -u
cd "$(dirname "$0")" && . ./config.sh
FLIGHTS="${FLIGHTS:-$HOME/balloon_hailo/flights}"
while true; do
    CSV=$(ls -t "$FLIGHTS"/*/tracks.csv 2>/dev/null | head -1)
    if [ -z "$CSV" ]; then sleep 2; continue; fi
    echo "following $CSV"
    # --follow-newest makes the bridge switch when a new flight starts
    timeout 3600 ./telem-bridge.py "$CSV" --port "$UDP_TELEM" || true
    sleep 2
done
