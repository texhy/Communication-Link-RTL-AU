#!/usr/bin/env python3
"""Relay the drone's RTP video to the viewer, measuring delay as it passes.

Every packet is forwarded first and measured after, so this adds no delay
of its own beyond one local UDP hop.

What it can measure, from the drone's 90 kHz RTP timestamps against arrival
time here: how much LATER than the best case each frame arrives -- the delay
the link adds through FEC waits, burst recovery and queueing -- plus RFC 3550
jitter and the delivered frame rate. The baseline is the earliest frame in
the last 30 s, which also absorbs the slow drift between the two clocks.

What it cannot measure: absolute camera-to-screen latency. That needs the two
machines' clocks synchronised, or a glass-to-glass test (film a running
stopwatch through the link next to the real one).

Writes one line per second to --log, on CLOCK_MONOTONIC like wfb_rx stats:
    <ms>  LAT  frames:p50_ms:p95_ms:max_ms:jitter_ms

Usage:  ./rtp-relay.py --in 5600 --out 5620 --log /tmp/gcs-latency.log
"""
import argparse
import collections
import socket
import time

WINDOW = 30.0                           # seconds of history for the baseline


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--in", dest="inp", type=int, default=5600)
    ap.add_argument("--out", type=int, default=5620)
    ap.add_argument("--log", default="/tmp/gcs-latency.log")
    a = ap.parse_args()

    rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    rx.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    rx.bind(("0.0.0.0", a.inp))
    rx.settimeout(0.25)
    tx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dst = ("127.0.0.1", a.out)
    log = open(a.log, "w", buffering=1)

    last_ts = None
    wraps = 0
    hist = collections.deque()          # (arrival, transit) per frame, for the baseline
    mins = collections.deque()          # monotonic deque: running minimum of transit
    jitter = 0.0
    prev_transit = None
    sec_extra = []
    next_tick = time.monotonic() + 1.0

    while True:
        try:
            d = rx.recv(4096)
        except socket.timeout:
            d = None
        now = time.monotonic()
        if d:
            tx.sendto(d, dst)                       # forward first, measure after
            if len(d) >= 12 and d[0] >> 6 == 2:
                ts = int.from_bytes(d[4:8], "big")
                if last_ts is not None and ts < last_ts and last_ts - ts > 1 << 31:
                    wraps += 1                      # 32-bit timestamp wrapped
                last_ts = ts
                transit = now - (ts + (wraps << 32)) / 90000.0

                if prev_transit is not None:        # RFC 3550 interarrival jitter
                    jitter += (abs(transit - prev_transit) - jitter) / 16.0
                prev_transit = transit

                if d[1] & 0x80:                     # marker bit: last packet of a frame
                    hist.append((now, transit))
                    while mins and mins[-1][1] >= transit:
                        mins.pop()
                    mins.append((now, transit))
                    while hist and now - hist[0][0] > WINDOW:
                        hist.popleft()
                    while mins and now - mins[0][0] > WINDOW:
                        mins.popleft()
                    sec_extra.append((transit - mins[0][1]) * 1000.0)

        if now >= next_tick:
            next_tick += 1.0
            if now - next_tick > 1.0:               # we fell behind; resync
                next_tick = now + 1.0
            if sec_extra:
                v = sorted(sec_extra)
                p50 = v[len(v) // 2]
                p95 = v[min(len(v) - 1, int(len(v) * 0.95))]
                line = f"{len(v)}:{p50:.1f}:{p95:.1f}:{v[-1]:.1f}:{jitter * 1000:.2f}"
            else:
                line = "0::::"
            log.write(f"{int(now * 1000)}\tLAT\t{line}\n")
            sec_extra = []


if __name__ == "__main__":
    main()
