#!/usr/bin/env python3
"""Follow the tracker's tracks.csv and ship each new row to UDP as JSON.

Read-only on the tracker's output -- it opens the file the tracker is already
writing and follows it, so the tracker needs no change and does not even know
this exists. If this dies, the tracker is unaffected.

Rows are tiny (71 bytes measured), so even 5 simultaneous tracks at 30 fps is
~85 kbit/s: about 1% of the radio budget.

  ./telem-bridge.py flights/20261031_flight01/tracks.csv [--port 5603]
"""
import argparse, json, os, socket, sys, time

COLS = ["frame","track_id","x1","y1","x2","y2","conf","hits","misses",
        "vx","vy","obj_corners","moving","cam_vx","cam_vy","gmc_reliable"]

def follow(path, poll=0.05):
    """Yield new lines, tolerating the file not existing yet and being rotated."""
    f, ino = None, None
    while True:
        try:
            st = os.stat(path)
            if f is None or st.st_ino != ino:        # appeared, or replaced
                if f: f.close()
                f, ino = open(path, "r"), st.st_ino
                f.readline()                          # skip the header
        except FileNotFoundError:
            time.sleep(poll); continue
        line = f.readline()
        if line:
            if line.strip(): yield line.rstrip("\n")
        else:
            time.sleep(poll)

def main():
    p = argparse.ArgumentParser()
    p.add_argument("csv")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=5603)
    a = p.parse_args()
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dst, n = (a.host, a.port), 0
    print(f"following {a.csv} -> udp://{a.host}:{a.port}", flush=True)
    for line in follow(a.csv):
        parts = line.split(",")
        if len(parts) < len(COLS): continue
        try:
            s.sendto(json.dumps(dict(zip(COLS, parts))).encode(), dst)
            n += 1
            if n % 300 == 0: print(f"  {n} rows sent", flush=True)
        except OSError as e:
            # radio down = "No route to host" on every row; do not spam
            if n % 300 == 0: print(f"  send failed: {e}", flush=True)

if __name__ == "__main__":
    main()
