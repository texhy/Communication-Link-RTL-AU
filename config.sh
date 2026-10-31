# Every tunable in one place. Sourced by all the scripts.
# Anything here can be overridden on the command line, e.g.
#     sudo CHANNEL=173 ./radio.sh
#
# THE RADIO SETTINGS MUST BE IDENTICAL ON BOTH LAPTOPS.

# ---------- radio ----------
# 165 = 5825 MHz. Chosen because this laptop's own wifi sits on channel 157 at
# 80 MHz width, which occupies 5735-5815 MHz and swallows channels 149/153/157/161.
# 165 and 173 are clear of it and both legal under the PK regulatory domain.
CHANNEL="${CHANNEL:-165}"
BANDWIDTH="${BANDWIDTH:-HT20}"      # must agree with WFB_BW below
TXPOWER_MBM="${TXPOWER_MBM:-3000}"  # 3000 mBm = 30 dBm

# ---------- wfb-ng ----------
RADIO_PORT="${RADIO_PORT:-0}"       # logical stream id; must match both ends
LINK_ID="${LINK_ID:-0}"             # must match both ends
# 8/12, NOT 4/6. Both tolerate 33% loss on average, but RF loss arrives in
# BURSTS, and the two behave nothing alike under one: a 12-packet block
# survives any 4 lost, while a 6-packet block dies if 3 go together -- which is
# exactly what a burst does. 4/6 was tried and produced visible packet loss on
# a link that had none at 8/12. The latency saved was not worth it.
# Drone-side only: wfb_rx has no -k/-n, it reads them from the session packet.
FEC_K="${FEC_K:-8}"                 # data packets per block
FEC_N="${FEC_N:-12}"                # total per block (8 data + 4 parity)
# MCS 3 = 16QAM 1/2, ~26 Mbit/s in 20 MHz, needs ~13 dB SNR.
# Measured 22.8 dB on both antennas at bench distance, so +9.8 dB margin.
# Halves airtime vs MCS 1 (62% -> 31%), which cuts driver queueing delay and
# leaves room for a higher framerate.
# DROP THIS BACK for range work: that margin is what buys distance. MCS 1
# needs only ~8 dB and is the right choice once the link is long.
MCS="${MCS:-3}"                     # 3 = 16QAM 1/2, ~26 Mbit/s in 20 MHz
WFB_BW="${WFB_BW:-20}"              # MHz, must agree with BANDWIDTH above
UDP_TX="${UDP_TX:-5602}"            # camera writes here, wfb_tx reads it
UDP_RX="${UDP_RX:-5600}"            # wfb_rx writes here, viewer reads it

# Flush a partly-filled FEC block after this many ms instead of waiting for all
# FEC_K packets. 0 = wait forever for a full block, which is fine while the
# encoder is busy but adds delay whenever the scene goes quiet and the bitrate
# drops. 5-15 ms bounds that. Costs a little efficiency.
FEC_TIMEOUT="${FEC_TIMEOUT:-20}"

# ---------- camera (drone side) ----------
# "auto" picks a device that supports the mode below, preferring an external
# camera over a built-in one. Override with e.g. CAM=/dev/video0 if it guesses
# wrong. Device numbers differ per machine, so do not hardcode one here.
CAM="${CAM:-auto}"
CAM_W="${CAM_W:-1280}"
CAM_H="${CAM_H:-720}"
# 60 rather than 30: every stage that holds "one frame" now holds a frame of
# half the duration, so the whole chain's buffering delay halves. This buys
# more latency than any quality reduction does.
CAM_FPS="${CAM_FPS:-60}"
CAM_BITRATE="${CAM_BITRATE:-4000}"  # kbit/s

# ---------- viewer (ground side) ----------
JITTER_MS="${JITTER_MS:-50}"        # reorder tolerance. NEVER pair with drop-on-latency.
                                    # Was 30; each ms here is a ms of delay.
