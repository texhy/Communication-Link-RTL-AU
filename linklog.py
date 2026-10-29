#!/usr/bin/env python3
"""Record wfb_rx stats permanently, one run per set of files.

gcs.sh pipes wfb_rx through this. Every input line is passed to stdout
unchanged (so the terminal and wfb_rx.log look as before), and written to
logs/ with the wall-clock time:

    logs/<run>-raw.log    everything wfb_rx printed, timestamped
    logs/<run>.csv        one row per second: RSSI/SNR per antenna,
                          packets, FEC recovered, lost, loss %, bitrate
    logs/<run>-loss.log   human-readable: every second that lost packets,
                          signal lost / back, session changes, and a summary
                          when the run ends

logs/latest.csv and logs/latest-loss.log point at the current run, so
    tail -f logs/latest-loss.log
follows packet loss live.

Usage:  wfb_rx ... 2>&1 | ./linklog.py [--dir logs]
        ./linklog.py --dir logs < old-wfb_rx.log     (convert a saved log)
"""
import argparse
import csv
import datetime
import os
import signal
import sys

ANTS = ["0", "1"]                       # RTL8812AU is 2T2R: antennas 0 and 1
PKT_KEYS = ["all", "all_bytes", "dec_err", "session", "data", "uniq",
            "fec_rec", "lost", "bad", "out", "out_bytes"]


def now():
    return datetime.datetime.now().astimezone()


class Recorder:
    def __init__(self, d):
        os.makedirs(d, exist_ok=True)
        self.run = now().strftime("%Y%m%d-%H%M%S")
        base = os.path.join(d, self.run)
        self.paths = [base + "-raw.log", base + ".csv", base + "-loss.log"]
        self.raw = open(self.paths[0], "w", buffering=1)
        self.csvf = open(self.paths[1], "w", buffering=1, newline="")
        self.loss = open(self.paths[2], "w", buffering=1)
        for name, target in (("latest.csv", self.paths[1]), ("latest-loss.log", self.paths[2])):
            link = os.path.join(d, name)
            try:
                if os.path.islink(link) or os.path.exists(link):
                    os.remove(link)
                os.symlink(os.path.basename(target), link)
            except OSError:
                pass
        self.give_to_user(d)

        self.csv = csv.writer(self.csvf)
        head = ["time", "wfb_ms", "received", "undecryptable", "unique",
                "fec_recovered", "lost", "bad", "delivered", "video_mbps",
                "loss_pct", "fec_pct"]
        for a in ANTS:
            head += [f"ant{a}_{k}" for k in
                     ("rssi_min", "rssi_avg", "rssi_max", "snr_min", "snr_avg", "snr_max")]
        self.csv.writerow(head)

        self.ants = {}
        self.signal = None              # None until the first decoded second
        self.t_start = now()
        self.tot = dict(seconds=0, uniq=0, fec_rec=0, lost=0, loss_secs=0,
                        dead_secs=0, dec_err=0)
        self.worst = (0, None)
        self.note(f"run {self.run} started")

    def give_to_user(self, d):
        # gcs.sh runs under sudo; leave the files owned by the person who ran it
        uid, gid = os.environ.get("SUDO_UID"), os.environ.get("SUDO_GID")
        if uid is None:
            return
        for p in [d] + self.paths + [os.path.join(d, "latest.csv"), os.path.join(d, "latest-loss.log")]:
            try:
                os.lchown(p, int(uid), int(gid))
            except OSError:
                pass

    def note(self, msg, t=None):
        self.loss.write(f"{(t or now()).strftime('%Y-%m-%d %H:%M:%S')}  {msg}\n")

    def feed(self, line):
        t = now()
        self.raw.write(f"{t.isoformat(timespec='milliseconds')}\t{line}\n")
        parts = line.split("\t")
        if len(parts) < 3 or not parts[0].isdigit():
            if line.startswith("Unable to decrypt"):
                self.tot["dec_err"] += 1
            return
        kind = parts[1]
        try:
            if kind == "RX_ANT" and len(parts) >= 5:
                self.ants[parts[3]] = [int(x) for x in parts[4].split(":")][1:7]
            elif kind == "SESSION":
                _e, _f, k, n = parts[2].split(":")
                self.note(f"session: FEC {k}/{n} (keys match)", t)
            elif kind == "PKT":
                v = dict(zip(PKT_KEYS, (int(x) for x in parts[2].split(":"))))
                if len(v) == len(PKT_KEYS):
                    self.second(t, int(parts[0]), v)
        except ValueError:
            pass

    def second(self, t, ms, v):
        ants, self.ants = self.ants, {}
        want = v["uniq"] + v["lost"]
        loss_pct = 100.0 * v["lost"] / want if want else 0.0
        fec_pct = 100.0 * v["fec_rec"] / v["uniq"] if v["uniq"] else 0.0
        mbps = v["out_bytes"] * 8 / 1e6
        row = [t.strftime("%Y-%m-%d %H:%M:%S"), ms, v["all"], v["dec_err"], v["uniq"],
               v["fec_rec"], v["lost"], v["bad"], v["out"], f"{mbps:.2f}",
               f"{loss_pct:.2f}", f"{fec_pct:.2f}"]
        for a in ANTS:
            row += ants.get(a, [""] * 6)
        self.csv.writerow(row)

        T = self.tot
        T["seconds"] += 1
        T["uniq"] += v["uniq"]
        T["fec_rec"] += v["fec_rec"]
        T["lost"] += v["lost"]

        alive = v["uniq"] > 0
        if alive and self.signal is not True:
            self.note("signal " + ("back" if self.signal is False else "acquired")
                      + f": {v['uniq']} pkt/s, {self.ant_text(ants)}", t)
        elif not alive and self.signal is True:
            self.note("SIGNAL LOST: nothing decoded", t)
        if not alive and self.signal is not None:
            T["dead_secs"] += 1
        self.signal = alive if (alive or self.signal is not None) else None

        if v["lost"] > 0:
            T["loss_secs"] += 1
            if v["lost"] > self.worst[0]:
                self.worst = (v["lost"], t)
            self.note(f"LOST {v['lost']:>4} pkt ({loss_pct:4.1f}%)   fec_rec {v['fec_rec']:>3}   "
                      f"{mbps:.1f} Mbit/s   {self.ant_text(ants)}", t)

    @staticmethod
    def ant_text(ants):
        s = [f"ant{a} {ants[a][1]} dBm / {ants[a][4]} dB" for a in ANTS if a in ants]
        return ", ".join(s) if s else "no antenna data"

    def close(self):
        T = self.tot
        want = T["uniq"] + T["lost"]
        dur = now() - self.t_start
        self.note("run ended")
        lines = [
            f"summary for run {self.run} ({str(dur).split('.')[0]}, {T['seconds']} s of stats)",
            f"  packets delivered      {T['uniq']}",
            f"  rebuilt by FEC         {T['fec_rec']}  ({100.0 * T['fec_rec'] / T['uniq'] if T['uniq'] else 0:.2f}%)",
            f"  lost                   {T['lost']}  ({100.0 * T['lost'] / want if want else 0:.3f}%)",
            f"  seconds with loss      {T['loss_secs']} of {T['seconds']}",
            f"  seconds with no signal {T['dead_secs']}",
            f"  undecryptable lines    {T['dec_err']}  (normal before the first session key)",
        ]
        if self.worst[1]:
            lines.append(f"  worst second           {self.worst[0]} lost at {self.worst[1].strftime('%H:%M:%S')}")
        for ln in lines:
            self.loss.write(ln + "\n")
        sys.stderr.write("\n".join(lines) + f"\n  logs: {self.paths[1]}\n")
        for f in (self.raw, self.csvf, self.loss):
            f.close()


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--dir", default=os.path.join(here, "logs"))
    ap.add_argument("--quiet", action="store_true", help="do not echo input to stdout")
    a = ap.parse_args()

    rec = Recorder(a.dir)
    # Ctrl-C reaches the whole pipeline; finish the summary instead of dying
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, lambda *_: sys.stdin.close())
    try:
        for line in sys.stdin:
            line = line.rstrip("\n")
            if not a.quiet:
                try:
                    sys.stdout.write(line + "\n")
                    sys.stdout.flush()
                except BrokenPipeError:
                    a.quiet = True
            rec.feed(line)
    except (ValueError, OSError):
        pass                            # stdin closed by SIGTERM
    finally:
        rec.close()


if __name__ == "__main__":
    main()
