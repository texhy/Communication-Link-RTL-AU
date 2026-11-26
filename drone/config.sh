# Every tunable for the wfb-ng downlink. Sourced by the other scripts.
# NOTHING here changes how balloon_tracker_hailo.py behaves.

IFACE="${IFACE:-wlan1}"
CHANNEL="${CHANNEL:-173}"          # 5865 MHz. 40 MHz clear of the 5 GHz wifi block ending at 5815.
BANDWIDTH="${BANDWIDTH:-HT20}"
WFB_BW="${WFB_BW:-20}"             # must agree with BANDWIDTH
TXPOWER_MBM="${TXPOWER_MBM:-3000}"

# MCS 1 = QPSK 1/2, needs ~8 dB SNR against MCS 3's ~13. That +5 dB of
# sensitivity is worth 1.8x range, and it is what puts 1 km inside reach:
# at 1 km with 9 dBi ground patches the margin is ~16 dB, still 6 dB after a
# full 10 dB fade allowance. MCS 3 there leaves 1 dB, which is not a link.
#
# This is ONLY safe because the encoder is now capped (see
# balloon_tracker_stream.py). MCS 1's payload ceiling is 5.6 Mbit/s; the old
# uncapped CRF output was 7.4 Mbit/s average and spiked well past it, so
# making this change alone -- without the cap -- is far WORSE than MCS 3.
#
# Go back to 3 for short-range work where bitrate matters more than distance.
MCS="${MCS:-1}"
FEC_K="${FEC_K:-8}"                # 4/6 was tried and caused real packet loss:
FEC_N="${FEC_N:-12}"               # 8 data + 4 parity
                                   # go together while a 12-block survives 4.
FEC_TIMEOUT="${FEC_TIMEOUT:-20}"   # ms; flush a partly-filled block

PORT_VIDEO="${PORT_VIDEO:-0}"      # wfb-ng radio port, not a UDP port
PORT_TELEM="${PORT_TELEM:-1}"
LINK_ID="${LINK_ID:-0}"

UDP_VIDEO="${UDP_VIDEO:-5602}"     # ffmpeg -> wfb_tx
UDP_TELEM="${UDP_TELEM:-5603}"     # telemetry bridge -> wfb_tx

FIFO="${FIFO:-/tmp/annot.mp4}"     # tracker --out writes here
# NOT $HOME: these scripts run under sudo, where $HOME is /root. Resolve from
# the config file is own location so it works for any user and any cwd.
_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS="${KEYS:-$_HERE/keys}"
