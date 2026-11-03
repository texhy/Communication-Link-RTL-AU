#!/bin/bash
# Read the tracker's annotated H.264 from the FIFO and send it as RTP.
#
# Source is a raw Annex-B elementary stream from balloon_tracker_stream.py:
# no container, no fragments, each frame leaves as it is encoded.
#
# The original fragmented-MP4 tap cost 800 ms. ffmpeg cuts one fragment per
# keyframe (-movflags +frag_keyframe, -g 20 at 25 fps), and qtdemux cannot emit
# ANY frame until the fragment is complete. Measured on the live link: frames
# arrived in clumps of 20 with ~0 ms between them and an 832 ms pause after.
# That was the latency, and it was structural.
#
# h264parse config-interval=-1 re-inserts SPS/PPS before every IDR frame, so a
# receiver can join the broadcast at any moment.
#
# No disk branch: mp4mux rejects this stream with "Buffer has no PTS", and the
# tracker already writes raw.mp4, flight.csv and tracks.csv into its own flight
# directory. The recording is not worth risking the link for.
set -u
cd "$(dirname "$0")" && . ./config.sh
[ -p "$FIFO" ] || { rm -f "$FIFO"; mkfifo "$FIFO"; }
echo "reading : $FIFO  (raw H.264 elementary)"
echo "udp     : 127.0.0.1:$UDP_VIDEO  RTP pt 96, SPS/PPS every keyframe"
echo "mirror  : 127.0.0.1:5690  (diagnostics)"

# A FIFO gives EOF whenever the writer closes it, even for an instant, and
# gst-launch then exits cleanly. Loop instead of exec so a blip costs a
# re-open rather than a service restart (and, before Requires= was removed,
# the tracker along with it).
while true; do
gst-launch-1.0 -q fdsrc fd=0 do-timestamp=true \
  ! h264parse config-interval=-1 \
  ! rtph264pay config-interval=-1 pt=96 mtu=1400 \
  ! tee name=r \
    r. ! queue max-size-buffers=200 ! udpsink host=127.0.0.1 port="$UDP_VIDEO" sync=false async=false \
    r. ! queue max-size-buffers=200 ! udpsink host=127.0.0.1 port=5690 sync=false async=false \
  < "$FIFO"
  echo "stream ended (writer closed the FIFO) -- reopening"
  sleep 0.5
done
