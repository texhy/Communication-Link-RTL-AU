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
      # A running tracker is NOT the same as a working one. If the camera
      # re-enumerates (seen: the USB3 camera dropping and coming back as a new
      # /dev/video0), the tracker keeps running and keeps HOLDING the Hailo,
      # but produces nothing -- and a fresh tracker then cannot start at all
      # with HAILO_OUT_OF_PHYSICAL_DEVICES. Catch that here.
      if tail -40 "$LOG" | grep -q "VIDIOC_REQBUFS\|No such device\|Cannot open video"; then
          echo "  *** CAMERA LOST -- the tracker is alive but blind."
          echo "      It still holds the Hailo, so nothing else can start."
          echo "      Fix:  $0 stop && $0 start"
      fi
      tail -2 "$LOG" | sed 's/^/  /'
  else
      echo "tracker: NOT running"
      pgrep -f balloon_tracker >/dev/null && echo "  (but something still holds the Hailo -- check: pgrep -af balloon)"
  fi
  echo "radio:"
  sudo journalctl -u wfb-tx-video -n 4 --no-pager -o cat 2>/dev/null \
   | awk -F'\t' '/PKT/{split($3,f,":"); if(f[2]+0>0) printf "  in %4d pkt/s = %5.2f Mbit/s | on air %5.2f Mbit/s | dropped %d\n", f[2],f[3]*8/1e6,f[5]*8/1e6,f[6]}' | tail -2
  ;;
log)   exec tail -f "$LOG" ;;
stop)  pkill -f balloon_tracker_hailo && echo "stopped" || echo "was not running" ;;
*)     echo "usage: $0 [start|status|log|stop]"; exit 1 ;;
esac
