# Every tunable for the wfb-ng downlink. Sourced by the other scripts.
# NOTHING here changes how balloon_tracker_hailo.py behaves.

IFACE="${IFACE:-wlan1}"
CHANNEL="${CHANNEL:-173}"          # 5865 MHz. 40 MHz clear of the 5 GHz wifi block ending at 5815.
BANDWIDTH="${BANDWIDTH:-HT20}"
WFB_BW="${WFB_BW:-20}"             # must agree with BANDWIDTH
TXPOWER_MBM="${TXPOWER_MBM:-3000}"

MCS="${MCS:-3}"                     # 16QAM 1/2. 26 dB SNR measured; needs 13.
                                   # output is ~7.4 Mbit/s, which does NOT fit
                                   # MCS 1's 5.6 Mbit/s payload ceiling.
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
