#!/usr/bin/env python3
"""Live link telemetry for the ground station.

Tails the stats wfb_rx prints once a second (gcs.sh tees them to
wfb_rx.log) and serves a page that plots them:

    RSSI and SNR per antenna, FEC-recovered and lost packets, video bitrate,
    plus a link-status summary and a table view.

Standard library only -- no matplotlib, no pip.

Usage:  ./dashboard.py                    (reads ./wfb_rx.log, serves :8088)
        ./dashboard.py --log FILE --port 8090 --open

wfb_rx stats lines (wfb-ng src/rx.cpp):
    <ms>  RX_ANT   freq:mcs:bw  <ant_id hex>  count:rssi_min:rssi_avg:rssi_max:snr_min:snr_avg:snr_max
    <ms>  PKT      all:all_bytes:dec_err:session:data:uniq:fec_rec:lost:bad:out:out_bytes
    <ms>  SESSION  epoch:fec_type:k:n
"""
import argparse
import collections
import json
import os
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
KEEP = 3600                     # seconds of history held in memory
PKT_KEYS = ["all", "all_bytes", "dec_err", "session", "data", "uniq",
            "fec_rec", "lost", "bad", "out", "out_bytes"]


class Stats:
    def __init__(self):
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        with self.lock:
            self.rows = collections.deque(maxlen=KEEP)
            self.seq = 0
            self.epoch = time.time()
            self.session = None
            self.radio = None
            self.pending_ants = {}

    def feed(self, line):
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3 or not parts[0].isdigit():
            return                      # "Unable to decrypt ..." and the like
        ts, kind = int(parts[0]), parts[1]
        try:
            if kind == "RX_ANT" and len(parts) >= 5:
                freq, mcs, bw = (int(x) for x in parts[2].split(":"))
                v = [int(x) for x in parts[4].split(":")]
                with self.lock:
                    self.radio = {"freq": freq, "mcs": mcs, "bw": bw}
                    self.pending_ants[parts[3]] = {
                        "count": v[0], "rssi": v[1:4], "snr": v[4:7]}
            elif kind == "PKT":
                v = [int(x) for x in parts[2].split(":")]
                if len(v) < len(PKT_KEYS):
                    return
                row = dict(zip(PKT_KEYS, v))
                with self.lock:
                    row["t"] = ts
                    row["ant"] = self.pending_ants
                    self.pending_ants = {}
                    self.seq += 1
                    row["seq"] = self.seq
                    self.rows.append(row)
            elif kind == "SESSION":
                _epoch, _fec_type, k, n = parts[2].split(":")
                with self.lock:
                    self.session = {"k": int(k), "n": int(n)}
        except ValueError:
            pass

    def since(self, after):
        with self.lock:
            rows = [r for r in self.rows if r["seq"] > after]
            return {"epoch": self.epoch, "session": self.session,
                    "radio": self.radio, "rows": rows}


class Latency:
    """Per-second delay stats written by gcs/rtp-relay.py (same clock as wfb_rx)."""
    def __init__(self):
        self.lock = threading.Lock()
        self.reset()

    def reset(self):
        with self.lock:
            self.rows = collections.deque(maxlen=KEEP)
            self.seq = 0
            self.epoch = time.time()

    def feed(self, line):
        parts = line.rstrip("\n").split("\t")
        if len(parts) < 3 or parts[1] != "LAT" or not parts[0].isdigit():
            return
        f = parts[2].split(":")
        if len(f) != 5:
            return
        num = lambda x: float(x) if x else None
        with self.lock:
            self.seq += 1
            self.rows.append({"t": int(parts[0]), "seq": self.seq, "frames": int(f[0] or 0),
                              "p50": num(f[1]), "p95": num(f[2]), "max": num(f[3]),
                              "jitter": num(f[4])})

    def since(self, after):
        with self.lock:
            return {"lat_epoch": self.epoch, "lat": [r for r in self.rows if r["seq"] > after]}


def follow(path, stats):
    """tail -F: start at the top (history), reopen on truncation or rotation."""
    f, ino, buf = None, None, ""
    while True:
        try:
            st = os.stat(path)
            if f is None or st.st_ino != ino or st.st_size < f.tell():
                if f:
                    f.close()
                    stats.reset()       # a new gcs.sh run started a new log
                f = open(path, "r", errors="replace")
                ino, buf = st.st_ino, ""
            chunk = f.read()
            if chunk:
                buf += chunk
                *lines, buf = buf.split("\n")
                for ln in lines:
                    stats.feed(ln)
            else:
                time.sleep(0.25)
        except FileNotFoundError:
            time.sleep(1)


class Handler(BaseHTTPRequestHandler):
    stats = None
    latency = None

    def log_message(self, *a):
        pass

    def send(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/":
            self.send(200, "text/html; charset=utf-8", PAGE.encode())
        elif u.path == "/data":
            q = parse_qs(u.query)
            after = int(q.get("after", ["0"])[0] or 0)
            lafter = int(q.get("lafter", ["0"])[0] or 0)
            out = self.stats.since(after)
            out.update(self.latency.since(lafter))
            body = json.dumps(out).encode()
            self.send(200, "application/json", body)
        else:
            self.send(404, "text/plain", b"not found")


PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Link Telemetry</title>
<style>
:root {
  color-scheme: light;
  --page: #f9f9f7; --surface-1: #fcfcfb;
  --text-primary: #0b0b0b; --text-secondary: #52514e; --text-muted: #898781;
  --grid: #e1e0d9; --axis: #c3c2b7; --ring: rgba(11,11,11,0.10);
  --s-ant0: #2a78d6; --s-ant1: #eb6834; --s-fec: #1baf7a; --s-lost: #e34948; --s-rate: #6250d6; --s-lat: #eda100;
  --good: #0ca30c; --warning: #fab219; --serious: #ec835a; --critical: #d03b3b;
}
@media (prefers-color-scheme: dark) {
  :root:where(:not([data-theme="light"])) {
    color-scheme: dark;
    --page: #0d0d0d; --surface-1: #1a1a19;
    --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #898781;
    --grid: #2c2c2a; --axis: #383835; --ring: rgba(255,255,255,0.10);
    --s-ant0: #3987e5; --s-ant1: #d95926; --s-fec: #199e70; --s-lost: #e66767; --s-rate: #9085e9; --s-lat: #c98500;
  }
}
:root[data-theme="dark"] {
  color-scheme: dark;
  --page: #0d0d0d; --surface-1: #1a1a19;
  --text-primary: #f0efec; --text-secondary: #c3c2b7; --text-muted: #898781;
  --grid: #2c2c2a; --axis: #383835; --ring: rgba(255,255,255,0.10);
  --s-ant0: #3987e5; --s-ant1: #d95926; --s-fec: #199e70; --s-lost: #e66767; --s-rate: #9085e9; --s-lat: #c98500;
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--page); color: var(--text-primary);
  font: 14px/1.4 system-ui, -apple-system, "Segoe UI", sans-serif; }
main { max-width: 1240px; margin: 0 auto; padding: 20px 16px 40px; }
header { display: flex; flex-wrap: wrap; align-items: baseline; gap: 4px 16px; }
h1 { font-size: 20px; font-weight: 600; margin: 0; }
.sub { color: var(--text-secondary); }
.live { color: var(--text-muted); margin-left: auto; font-variant-numeric: tabular-nums; }
.live .dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%;
  background: var(--good); margin-right: 6px; vertical-align: 1px; }
.live.stale .dot { background: var(--critical); }
.controls { display: flex; flex-wrap: wrap; gap: 8px; margin: 16px 0; align-items: center; }
.seg { display: inline-flex; border: 1px solid var(--ring); border-radius: 8px; overflow: hidden; }
.seg button, .btn { font: inherit; color: var(--text-secondary); background: var(--surface-1);
  border: 0; padding: 6px 12px; cursor: pointer; }
.seg button + button { border-left: 1px solid var(--ring); }
.seg button[aria-pressed="true"] { color: var(--text-primary); font-weight: 600;
  background: color-mix(in srgb, var(--text-primary) 8%, var(--surface-1)); }
.btn { border: 1px solid var(--ring); border-radius: 8px; }
.tiles { display: grid; grid-template-columns: repeat(auto-fit, minmax(160px, 1fr)); gap: 12px; }
.tile { background: var(--surface-1); border: 1px solid var(--ring); border-radius: 12px; padding: 12px 14px; }
.tile .k { color: var(--text-secondary); font-size: 13px; }
.tile .v { font-size: 26px; font-weight: 600; margin-top: 2px; }
.tile .v small { font-size: 14px; font-weight: 400; color: var(--text-secondary); margin-left: 3px; }
.tile .d { color: var(--text-muted); font-size: 12px; margin-top: 2px; }
.status .v { display: flex; align-items: center; gap: 8px; font-size: 18px; }
.status svg { flex: none; }
.charts { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 520px), 1fr));
  gap: 12px; margin-top: 12px; }
.card { background: var(--surface-1); border: 1px solid var(--ring); border-radius: 12px;
  padding: 12px 14px 8px; position: relative; min-width: 0; }
.card h2 { font-size: 14px; font-weight: 600; margin: 0; }
.card .what { color: var(--text-muted); font-size: 12px; margin: 1px 0 6px; }
.legend { display: flex; flex-wrap: wrap; gap: 4px 14px; color: var(--text-secondary); font-size: 12px; margin-bottom: 4px; }
.legend i { display: inline-block; width: 14px; height: 2px; border-radius: 1px; vertical-align: 3px; margin-right: 5px; }
.legend i.dotted { width: 8px; height: 8px; border-radius: 50%; vertical-align: 0; }
.plot { position: relative; height: 210px; }
.plot svg { display: block; width: 100%; height: 100%; overflow: visible; }
.plot text { fill: var(--text-muted); font-size: 11px; font-variant-numeric: tabular-nums; }
.plot text.end { fill: var(--text-secondary); font-size: 12px; }
.tip { position: absolute; pointer-events: none; background: var(--surface-1); color: var(--text-primary);
  border: 1px solid var(--ring); border-radius: 8px; padding: 6px 9px; font-size: 12px;
  box-shadow: 0 4px 14px rgba(0,0,0,.12); white-space: nowrap; display: none; z-index: 2; }
.tip .r { display: flex; align-items: center; gap: 6px; }
.tip .r b { margin-left: auto; padding-left: 12px; font-weight: 600; font-variant-numeric: tabular-nums; }
.tip .sw { width: 8px; height: 8px; border-radius: 50%; }
.tip .h { color: var(--text-muted); margin-bottom: 3px; }
.empty { color: var(--text-muted); padding: 60px 0; text-align: center; }
table { width: 100%; border-collapse: collapse; font-variant-numeric: tabular-nums; font-size: 13px; }
th, td { text-align: right; padding: 5px 8px; border-bottom: 1px solid var(--grid); }
th { color: var(--text-secondary); font-weight: 600; position: sticky; top: 0; background: var(--surface-1); }
th:first-child, td:first-child { text-align: left; }
.tablewrap { max-height: 420px; overflow: auto; margin-top: 12px; }
[hidden] { display: none !important; }
</style>
</head>
<body>
<main>
  <header>
    <h1>Link telemetry</h1>
    <span class="sub" id="sub">waiting for wfb_rx…</span>
    <span class="live stale" id="live"><span class="dot"></span><span id="age">connecting</span></span>
  </header>

  <div class="controls">
    <div class="seg" role="group" aria-label="Time window" id="win">
      <button data-s="60">1 min</button><button data-s="300" aria-pressed="true">5 min</button><button data-s="900">15 min</button>
    </div>
    <button class="btn" id="tbl" aria-pressed="false">Table view</button>
  </div>

  <section class="tiles" id="tiles"></section>
  <section class="charts" id="charts"></section>
  <section class="card tablewrap" id="table" hidden></section>
</main>

<script>
const $ = s => document.querySelector(s);
const css = v => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
let win = 300, epoch = null, after = 0, rows = [], session = null, radio = null;
let latEpoch = null, lafter = 0, latRows = [];
let lastData = 0, hoverT = null;
const antIds = [];                 // first-seen order; colour follows the antenna, never rank
const ANT_VARS = ['--s-ant0', '--s-ant1'];

function antLabel(id) { return 'Antenna ' + parseInt(id, 16); }
function antVar(id) { return ANT_VARS[antIds.indexOf(id)] || '--text-muted'; }
function noteAnts(r) { for (const id of Object.keys(r.ant).sort()) if (!antIds.includes(id)) antIds.push(id); }

async function poll() {
  try {
    const d = await (await fetch('/data?after=' + after + '&lafter=' + lafter, {cache: 'no-store'})).json();
    if (d.lat_epoch !== latEpoch) { latEpoch = d.lat_epoch; latRows = []; lafter = 0; }
    for (const r of d.lat || []) latRows.push(r);
    if (latRows.length > 3600) latRows = latRows.slice(-3600);
    if (latRows.length) lafter = latRows[latRows.length - 1].seq;
    if (d.epoch !== epoch) {               // gcs.sh restarted: start over
      const first = epoch === null;
      epoch = d.epoch; rows = []; after = 0; antIds.length = 0;
      if (!first) { setTimeout(poll, 0); return; }
    }
    for (const r of d.rows) { noteAnts(r); rows.push(r); }
    if (rows.length > 3600) rows = rows.slice(-3600);
    if (rows.length) after = rows[rows.length - 1].seq;
    session = d.session; radio = d.radio;
    if (d.rows.length) lastData = Date.now();
    render();
  } catch (e) { /* server gone; keep the last render */ }
  setTimeout(poll, 1000);
}

// ---------- derived values
const rssi = id => r => r.ant[id] ? r.ant[id].rssi[1] : null;
const rssiBand = id => r => r.ant[id] ? [r.ant[id].rssi[0], r.ant[id].rssi[2]] : null;
const snr = id => r => r.ant[id] ? r.ant[id].snr[1] : null;
const snrBand = id => r => r.ant[id] ? [r.ant[id].snr[0], r.ant[id].snr[2]] : null;
const mbps = r => r.out_bytes * 8 / 1e6;
const fmt1 = v => v == null ? '—' : v.toFixed(1);
const fmt0 = v => v == null ? '—' : Math.round(v).toString();
const minus = s => s.replace(/^-/, '−');

function chartsSpec() {
  const ants = antIds.length ? antIds : [];
  return [
    { id: 'rssi', title: 'Signal strength (RSSI)', what: 'dBm per antenna, 1 s average · higher is stronger · hover for each second’s min–max',
      unit: 'dBm', fmt: v => minus(fmt0(v)),
      series: ants.map(id => ({ label: antLabel(id), color: antVar(id), get: rssi(id), band: rssiBand(id) })) },
    { id: 'snr', title: 'Signal-to-noise ratio (SNR)', what: 'dB per antenna, 1 s average · above ~10 dB is comfortable for MCS 1',
      unit: 'dB', zero: true, fmt: fmt0,
      series: ants.map(id => ({ label: antLabel(id), color: antVar(id), get: snr(id), band: snrBand(id) })) },
    { id: 'fec', title: 'Forward error correction', what: 'packets per second · recovered = rebuilt from parity, lost = past the FEC cliff',
      unit: 'pkt/s', zero: true, fmt: fmt0,
      series: [ { label: 'Recovered by FEC', color: '--s-fec', get: r => r.fec_rec },
                { label: 'Lost', color: '--s-lost', get: r => r.lost, dots: true } ] },
    { id: 'rate', title: 'Video bitrate delivered', what: 'Mbit/s handed to the viewer on UDP 5600',
      unit: 'Mbit/s', zero: true, fmt: fmt1,
      series: [ { label: 'Video', color: '--s-rate', get: mbps } ] },
    { id: 'lat', src: 'lat', title: 'Frame delay above best case',
      what: 'ms each frame arrives later than the best frame of the last 30 s · includes drone-side buffering as well as the radio · relative, not camera-to-screen',
      unit: 'ms', zero: true, fmt: fmt0,
      series: [ { label: '95th percentile', color: '--s-lat', get: r => r.p95 },
                { label: 'Median', color: '--text-muted', get: r => r.p50 } ] },
  ];
}

// ---------- tiles
const ICON = {
  good: '<path d="M4 8.5l2.5 2.5L12 5.5" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>',
  warning: '<path d="M8 4.5v4.5M8 11.5v.01" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>',
  serious: '<path d="M8 4.5v4.5M8 11.5v.01" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>',
  critical: '<path d="M5.5 5.5l5 5M10.5 5.5l-5 5" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>',
};
function linkStatus(recent) {
  if (!recent.length || Date.now() - lastData > 3000 || recent.every(r => r.uniq === 0))
    return ['critical', 'No signal', 'nothing decoded in the last few seconds'];
  const lost = recent.reduce((a, r) => a + r.lost, 0);
  const rec = recent.reduce((a, r) => a + r.fec_rec, 0);
  const uniq = recent.reduce((a, r) => a + r.uniq, 0) || 1;
  if (lost > 0) return ['serious', 'Losing packets', lost + ' lost in the last ' + recent.length + ' s'];
  if (rec / uniq > 0.10) return ['warning', 'Using FEC margin', Math.round(100 * rec / uniq) + '% of packets rebuilt'];
  return ['good', 'Healthy', Math.round(100 * rec / uniq) + '% rebuilt, 0 lost'];
}
function tile(k, v, unit, d) {
  return `<div class="tile"><div class="k">${k}</div><div class="v">${v}${unit ? `<small>${unit}</small>` : ''}</div><div class="d">${d || '&nbsp;'}</div></div>`;
}
function renderTiles() {
  const last = rows[rows.length - 1];
  const recent = rows.slice(-10);
  const [st, label, why] = linkStatus(recent);
  const perAnt = f => antIds.filter(id => last && last.ant[id]).map(id => `${antLabel(id).replace('Antenna', 'Ant')} ${f(last.ant[id])}`).join(' · ');
  const best = (key) => {
    if (!last) return null;
    const v = antIds.map(id => last.ant[id] && last.ant[id][key][1]).filter(x => x != null);
    return v.length ? Math.max(...v) : null;
  };
  const sum = k => recent.reduce((a, r) => a + r[k], 0);
  $('#tiles').innerHTML =
    `<div class="tile status"><div class="k">Link status</div><div class="v" style="color:var(--${st})">
       <svg width="18" height="18" viewBox="0 0 16 16" aria-hidden="true">${ICON[st]}</svg>
       <span style="color:var(--text-primary)">${label}</span></div><div class="d">${why}</div></div>` +
    tile('Signal (best antenna)', minus(fmt0(best('rssi'))), 'dBm', minus(perAnt(a => a.rssi[1]))) +
    tile('SNR (best antenna)', fmt0(best('snr')), 'dB', perAnt(a => a.snr[1])) +
    tile('Video bitrate', last ? fmt1(mbps(last)) : '—', 'Mbit/s', last ? `${last.out} pkt/s to viewer` : '') +
    tile('Recovered by FEC', last ? last.fec_rec : '—', 'pkt/s', recent.length ? `${sum('fec_rec')} in last ${recent.length} s` : '') +
    tile('Lost', last ? last.lost : '—', 'pkt/s', recent.length ? `${sum('lost')} in last ${recent.length} s` : '') +
    tile('Packets received', last ? last.all : '—', 'pkt/s', last ? `${last.dec_err} undecryptable · ${last.bad} bad` : '') +
    (() => { const L = [...latRows].reverse().find(r => r.p95 != null);
             return tile('Frame delay (p95)', L ? fmt0(L.p95) : '—', 'ms',
               L ? `median ${fmt0(L.p50)} ms · jitter ${fmt1(L.jitter)} ms · ${L.frames} fps`
                 : 'start ./gcs-link.sh view to measure'); })();
  if (radio) {
    const fec = session ? ` · FEC ${session.k}/${session.n}` : '';
    $('#sub').textContent = `${radio.freq} MHz · MCS ${radio.mcs} · ${radio.bw} MHz${fec}`;
  }
}

// ---------- charts
function niceTicks(lo, hi, n) {
  const span = hi - lo || 1, raw = span / n, mag = Math.pow(10, Math.floor(Math.log10(raw)));
  const step = [1, 2, 2.5, 5, 10].map(m => m * mag).find(s => s >= raw);
  const t0 = Math.floor(lo / step) * step, out = [];
  for (let t = t0; t <= hi + step * 0.001; t += step) out.push(+t.toFixed(6));
  return out;
}
function ensureCards(spec) {
  const host = $('#charts');
  for (const c of spec) {
    if (document.getElementById('c-' + c.id)) continue;
    host.insertAdjacentHTML('beforeend',
      `<div class="card" id="c-${c.id}"><h2>${c.title}</h2><div class="what">${c.what}</div>
       <div class="legend"></div><div class="plot"><svg></svg><div class="tip"></div></div></div>`);
    const plot = document.querySelector(`#c-${c.id} .plot`);
    plot.addEventListener('pointermove', e => { plot._px = e.offsetX; hoverFrom(plot, e); });
    plot.addEventListener('pointerleave', () => { hoverT = null; hoverCard = null; render(); });
  }
}
let hoverCard = null;
function hoverFrom(plot, e) {
  const g = plot._geom; if (!g) return;
  const t = g.t0 + (e.offsetX - g.L) / g.W * (g.t1 - g.t0);
  hoverT = Math.max(g.t0, Math.min(g.t1, t)); hoverCard = plot; render();
}
function nearest(vis, t) {
  let best = null, bd = Infinity;
  for (const r of vis) { const d = Math.abs(r.t - t); if (d < bd) { bd = d; best = r; } }
  return bd <= 1500 ? best : null;
}
function drawChart(c, vis, t0, t1) {
  const card = document.getElementById('c-' + c.id);
  const plot = card.querySelector('.plot'), svg = plot.querySelector('svg'), tip = plot.querySelector('.tip');
  card.querySelector('.legend').innerHTML = c.series.length > 1
    ? c.series.map(s => `<span><i class="${s.dots ? 'dotted' : ''}" style="background:var(${s.color})"></i>${s.label}</span>`).join('')
    : '';
  const Wt = plot.clientWidth, Ht = plot.clientHeight, L = 40, R = 56, T = 8, B = 22;
  const W = Wt - L - R, H = Ht - T - B;
  plot._geom = { L, W, t0, t1 };
  if (!vis.length || !c.series.length) {
    svg.innerHTML = `<text x="${Wt / 2}" y="${Ht / 2}" text-anchor="middle">no data yet</text>`; tip.style.display = 'none'; return;
  }
  let lo = Infinity, hi = -Infinity;
  for (const s of c.series) for (const r of vis) {
    const v = s.get(r); if (v != null) { lo = Math.min(lo, v); hi = Math.max(hi, v); }
  }
  if (lo === Infinity) { lo = 0; hi = 1; }
  if (c.zero) lo = Math.min(0, lo);
  if (hi - lo < 4) { const m = (hi + lo) / 2; lo = c.zero ? Math.min(lo, 0) : m - 2; hi = Math.max(hi, (c.zero ? 0 : m) + 4); }
  const pad = (hi - lo) * 0.08; hi += pad; if (!c.zero) lo -= pad;
  const ticks = niceTicks(lo, hi, 4); lo = Math.min(lo, ticks[0]); hi = Math.max(hi, ticks[ticks.length - 1]);
  const x = t => L + (t - t0) / (t1 - t0) * W, y = v => T + (1 - (v - lo) / (hi - lo)) * H;
  let o = '';
  for (const tv of ticks) o += `<line x1="${L}" x2="${L + W}" y1="${y(tv)}" y2="${y(tv)}" stroke="var(--grid)" stroke-width="1"/>
    <text x="${L - 6}" y="${y(tv) + 4}" text-anchor="end">${minus(String(tv))}</text>`;
  o += `<line x1="${L}" x2="${L + W}" y1="${T + H}" y2="${T + H}" stroke="var(--axis)" stroke-width="1"/>`;
  const span = (t1 - t0) / 1000, step = span <= 60 ? 15 : span <= 300 ? 60 : 180;
  for (let s = 0; s <= span + 0.01; s += step) {
    const tx = x(t1 - s * 1000);
    o += `<text x="${tx}" y="${T + H + 16}" text-anchor="${s === 0 ? 'end' : 'middle'}">${s === 0 ? 'now' : '−' + (s >= 60 ? (s / 60) + ' min' : s + ' s')}</text>`;
  }
  // split into runs at gaps > 2.5 s or missing values
  const runs = get => { const out = []; let cur = [], prev = null;
    for (const r of vis) { const v = get(r);
      if (v == null || (prev && r.t - prev.t > 2500)) { if (cur.length) out.push(cur); cur = []; }
      if (v != null) cur.push([r, v]); prev = r; }
    if (cur.length) out.push(cur); return out; };
  const ends = [];
  for (const s of c.series) {
    for (const run of runs(s.get)) {
      if (run.length === 1) { const [r, v] = run[0]; o += `<circle cx="${x(r.t)}" cy="${y(v)}" r="2" fill="var(${s.color})"/>`; continue; }
      o += `<polyline points="${run.map(([r, v]) => `${x(r.t).toFixed(1)},${y(v).toFixed(1)}`).join(' ')}" fill="none" stroke="var(${s.color})" stroke-width="2" stroke-linejoin="round" stroke-linecap="round"/>`;
    }
    if (s.dots) for (const r of vis) { const v = s.get(r);
      if (v > 0) o += `<circle cx="${x(r.t)}" cy="${y(v)}" r="4" fill="var(${s.color})" stroke="var(--surface-1)" stroke-width="2"/>`; }
    const lastR = [...vis].reverse().find(r => s.get(r) != null);
    if (lastR) ends.push({ s, v: s.get(lastR), yy: y(s.get(lastR)) });
  }
  // direct end labels, nudged apart so they never collide
  ends.sort((a, b) => a.yy - b.yy);
  for (let i = 1; i < ends.length; i++) if (ends[i].yy - ends[i - 1].yy < 14) ends[i].yy = ends[i - 1].yy + 14;
  for (const e of ends) o += `<circle cx="${L + W + 8}" cy="${e.yy}" r="3" fill="var(${e.s.color})"/>
    <text class="end" x="${L + W + 15}" y="${e.yy + 4}">${c.fmt(e.v)}</text>`;
  // crosshair (synchronised across charts) + tooltip on the hovered one
  const hr = hoverT != null ? nearest(vis, hoverT) : null;
  if (hr) {
    o += `<line x1="${x(hr.t)}" x2="${x(hr.t)}" y1="${T}" y2="${T + H}" stroke="var(--text-muted)" stroke-width="1"/>`;
    for (const s of c.series) { const v = s.get(hr);
      if (v != null) o += `<circle cx="${x(hr.t)}" cy="${y(v)}" r="4" fill="var(${s.color})" stroke="var(--surface-1)" stroke-width="2"/>`; }
  }
  svg.innerHTML = o;
  if (hr && hoverCard === plot) {
    const ago = Math.round((t1 - hr.t) / 1000);
    tip.innerHTML = `<div class="h">${ago === 0 ? 'now' : ago + ' s ago'}</div>` + c.series.map(s => {
      const v = s.get(hr), b = s.band && s.band(hr);
      const range = b ? ` <span style="color:var(--text-muted)">(${minus(c.fmt(b[0]))} to ${minus(c.fmt(b[1]))})</span>` : '';
      return `<div class="r"><span class="sw" style="background:var(${s.color})"></span>${s.label}${range}<b>${v == null ? '—' : c.fmt(v)} ${c.unit}</b></div>`;
    }).join('');
    tip.style.display = 'block';
    const tw = tip.offsetWidth, px = x(hr.t);
    tip.style.left = (px + 12 + tw > Wt ? px - 12 - tw : px + 12) + 'px';
    tip.style.top = '4px';
  } else tip.style.display = 'none';
}

function renderTable() {
  const el = $('#table'); if (el.hidden) return;
  const ants = antIds;
  const head = ['Time', ...ants.flatMap(id => [antLabel(id) + ' RSSI', antLabel(id) + ' SNR']), 'Received', 'Recovered', 'Lost', 'Mbit/s'];
  const t1 = rows.length ? rows[rows.length - 1].t : 0;
  const body = rows.slice(-120).reverse().map(r => '<tr>' + [
    Math.round((t1 - r.t) / 1000) === 0 ? 'now' : '−' + Math.round((t1 - r.t) / 1000) + ' s',
    ...ants.flatMap(id => r.ant[id] ? [minus(String(r.ant[id].rssi[1])) + ' dBm', r.ant[id].snr[1] + ' dB'] : ['—', '—']),
    r.all, r.fec_rec, r.lost, fmt1(mbps(r))].map(v => `<td>${v}</td>`).join('') + '</tr>').join('');
  el.innerHTML = `<table><thead><tr>${head.map(h => `<th>${h}</th>`).join('')}</tr></thead><tbody>${body}</tbody></table>`;
}

function render() {
  renderTiles();
  const spec = chartsSpec(); ensureCards(spec);
  const t1 = Math.max(rows.length ? rows[rows.length - 1].t : 0,
                      latRows.length ? latRows[latRows.length - 1].t : 0), t0 = t1 - win * 1000;
  const vis = rows.filter(r => r.t >= t0), lvis = latRows.filter(r => r.t >= t0);
  for (const c of spec) drawChart(c, c.src === 'lat' ? lvis : vis, t0, t1);
  renderTable();
}
function tickAge() {
  const live = $('#live'), age = lastData ? Math.round((Date.now() - lastData) / 1000) : null;
  live.classList.toggle('stale', age == null || age > 3);
  $('#age').textContent = age == null ? 'no data yet' : age <= 1 ? 'live' : `no update for ${age} s`;
}
$('#win').addEventListener('click', e => {
  const b = e.target.closest('button'); if (!b) return;
  win = +b.dataset.s;
  for (const x of $('#win').children) x.setAttribute('aria-pressed', x === b ? 'true' : 'false');
  render();
});
$('#tbl').addEventListener('click', e => {
  const t = $('#table'); t.hidden = !t.hidden;
  e.target.setAttribute('aria-pressed', String(!t.hidden)); render();
});
addEventListener('resize', render);
setInterval(tickAge, 500);
poll();
</script>
</body>
</html>
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--log", default=os.environ.get("WFB_LOG", os.path.join(HERE, "wfb_rx.log")),
                    help="wfb_rx output to follow (default: wfb_rx.log next to this script)")
    ap.add_argument("--lat-log", default="/tmp/gcs-latency.log",
                    help="delay stats from gcs/rtp-relay.py (written while ./gcs-link.sh view runs)")
    ap.add_argument("--port", type=int, default=8088)
    ap.add_argument("--open", action="store_true", help="open the page in a browser")
    a = ap.parse_args()

    stats = Stats()
    threading.Thread(target=follow, args=(a.log, stats), daemon=True).start()
    latency = Latency()
    threading.Thread(target=follow, args=(a.lat_log, latency), daemon=True).start()
    Handler.stats = stats
    Handler.latency = latency
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    url = f"http://127.0.0.1:{a.port}/"
    print(f"dashboard : {url}")
    print(f"following : {a.log}")
    if a.open:
        webbrowser.open(url)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
