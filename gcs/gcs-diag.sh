#!/bin/bash
# Find where the latency is ON THE GROUND STATION. Read-only, changes nothing.
#   ./gcs-diag.sh          (with the link running and ./gcs-link.sh view open)
set -u
export PATH=$PATH:/usr/sbin:/sbin
UDP_VIDEO=5600

echo "=== 1. IS THE VIEWER KEEPING UP? ==="
echo "Recv-Q on UDP $UDP_VIDEO is video that wfb_rx has delivered but the viewer"
echo "has not read yet. Every byte sitting there is latency. It should be ~0."
echo
for i in $(seq 1 6); do
  Q=$(ss -uan 2>/dev/null | awk -v p=":$UDP_VIDEO\$" '$5 ~ p {print $2; exit}')
  Q=${Q:-0}
  python3 -c "
q=$Q
print(f'  t={$i*2:2d}s  Recv-Q {q:9d} bytes = {q*8/4.3e6*1000:7.0f} ms of backlog')"
  sleep 2
done
echo
echo "  GROWING backlog  -> the viewer cannot decode fast enough; that IS the latency."
echo "  FLAT near zero   -> the viewer keeps up; the delay is in the display path."
echo

echo "=== 2. HOW BIG CAN THAT BACKLOG GET? ==="
R=$(cat /proc/sys/net/core/rmem_max)
python3 -c "
r=$R
print(f'  rmem_max {r} bytes = up to {r*8/4.3e6:.1f} SECONDS of buffered video')
print('  A large buffer stops packet LOSS but permits unbounded LATENCY:')
print('  nothing ever discards stale frames, so once it fills it never drains.')"
echo

echo "=== 3. WHICH SINK IS BEING USED? ==="
for s in xvimagesink glimagesink ximagesink waylandsink autovideosink; do
  printf '  %-16s ' "$s"; gst-inspect-1.0 "$s" >/dev/null 2>&1 && echo available || echo missing
done
echo "  autovideosink picks for you and may land on one that syncs to vsync."
echo

echo "=== 4. IS THE DECODE CPU-BOUND? ==="
echo "  cores: $(nproc)   load: $(cut -d' ' -f1-3 /proc/loadavg)"
ps -eo pcpu,comm --sort=-pcpu --no-headers 2>/dev/null | head -5 | sed 's/^/    /'
echo

echo "=== 5. WHAT wfb_rx IS DELIVERING ==="
tail -3 /tmp/gcs-video.log 2>/dev/null | sed 's/^/  /' || echo "  (no /tmp/gcs-video.log)"
echo
echo "=== WHAT TO TRY, IN ORDER ==="
cat <<'TXT'
  a) smallest possible receive buffer, so stale video cannot accumulate:
       sudo sysctl -w net.core.rmem_max=1048576
       then restart gcs-link.sh
  b) a sink that does not wait for vsync:
       gst-launch-1.0 udpsrc port=5600 caps='application/x-rtp,media=(string)video,clock-rate=(int)90000,encoding-name=(string)H264,payload=(int)96' \
         ! rtph264depay ! h264parse ! avdec_h264 thread-type=slice max-threads=1 \
         ! videoconvert ! ximagesink sync=false
  c) no jitter buffer at all (the FEC already repairs loss):
       as (b) -- it already has none
TXT
