#!/bin/bash
# Start the tracker DETACHED so it survives the ssh session closing, the
# ethernet being unplugged, and the terminal going away in the field.
#
# A process started normally from a shell dies on SIGHUP when that shell goes.
# setsid gives it its own session with no controlling terminal, so nothing can
# hang it up.
#
#   ./start-tracker.sh          start it
#   ./start-tracker.sh status   is it alive, and is video on the air
#   ./start-tracker.sh log      follow its output
#   ./start-tracker.sh stop     stop it cleanly
set -u
cd "$(dirname "$0")" && . ./config.sh
TRACKER="$HOME/balloon_hailo/balloon_tracker_hailo.py"
LOG="$HOME/wfblink/tracker.log"

case "${1:-start}" in
start)
  pgrep -f balloon_tracker_hailo >/dev/null && { echo "already running (pid $(pgrep -f balloon_tracker_hailo | head -1))"; exit 0; }
  [ -p "$FIFO" ] || { echo "FIFO $FIFO missing -- is wfb-bridge up?"; exit 1; }
  cd "$(dirname "$TRACKER")"
  setsid nohup python3 "$TRACKER" --video 0 --out "$FIFO" > "$LOG" 2>&1 < /dev/null &
  sleep 6
  if pgrep -f balloon_tracker_hailo >/dev/null; then
      P=$(pgrep -f balloon_tracker_hailo | head -1)
      echo "started, pid $P"
      echo "  tty: $(ps -o tty= -p $P | tr -d ' ')   (? = detached, safe to close this session)"
      tail -3 "$LOG" | sed 's/^/  /'
  else
      echo "FAILED to start:"; tail -10 "$LOG" | sed 's/^/  /'; exit 1
  fi
  ;;
status)
  if pgrep -f balloon_tracker_hailo >/dev/null; then
      P=$(pgrep -f balloon_tracker_hailo | head -1)
      echo "tracker: RUNNING pid $P  tty $(ps -o tty= -p $P | tr -d ' ')"
      tail -2 "$LOG" | sed 's/^/  /'
  else
      echo "tracker: NOT running"
  fi
  echo "radio:"
  sudo journalctl -u wfb-tx-video -n 4 --no-pager -o cat 2>/dev/null \
   | awk -F'\t' '/PKT/{split($3,f,":"); if(f[2]+0>0) printf "  in %4d pkt/s = %5.2f Mbit/s | on air %5.2f Mbit/s | dropped %d\n", f[2],f[3]*8/1e6,f[5]*8/1e6,f[6]}' | tail -2
  ;;
log)   exec tail -f "$LOG" ;;
stop)  pkill -f balloon_tracker_hailo && echo "stopped" || echo "was not running" ;;
*)     echo "usage: $0 [start|status|log|stop]"; exit 1 ;;
esac
