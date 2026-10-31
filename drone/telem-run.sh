#!/bin/bash
# Follow whichever tracks.csv the tracker is CURRENTLY writing, and switch
# within seconds when a new flight starts.
#
# The first version picked the newest file once and held it for an hour, so a
# flight started after the service came up was never followed -- telemetry
# silently stayed on the previous flight. Now it re-checks every 3 s and
# switches the moment a newer tracks.csv appears.
#
# Read-only on the tracker's files. If this dies the tracker is unaffected.
set -u
cd "$(dirname "$0")" && . ./config.sh
FLIGHTS="${FLIGHTS:-$HOME/balloon_hailo/flights}"
CUR=""; PID=""

cleanup(){ [ -n "$PID" ] && kill "$PID" 2>/dev/null; exit 0; }
trap cleanup TERM INT

while true; do
    NEW=$(ls -t "$FLIGHTS"/*/tracks.csv 2>/dev/null | head -1)
    if [ -n "$NEW" ] && [ "$NEW" != "$CUR" ]; then
        [ -n "$PID" ] && { kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; }
        CUR="$NEW"
        echo "switching to $CUR"
        ./telem-bridge.py "$CUR" --port "$UDP_TELEM" &
        PID=$!
    fi
    # if the bridge died on its own, force a re-attach next loop
    if [ -n "$PID" ] && ! kill -0 "$PID" 2>/dev/null; then CUR=""; PID=""; fi
    sleep 3
done
