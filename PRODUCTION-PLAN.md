# Production flight plan — Hailo tracker over wfb-ng

Target: one flight carrying **live annotated video + live track/telemetry data**
from the production Pi to the ground station, without altering anything the
tracker already does.

Verified on `ali@swift` (192.168.100.57) on 2026-10-31.

---

## 1. The aircraft as it stands

| | |
|---|---|
| board | Raspberry Pi 5 Rev 1.1, 16 GB, 89 GB free, 38 °C, `throttled=0x0` |
| OS / kernel | Debian 13 trixie, 6.18.34, aarch64 |
| accelerator | Hailo-8 on PCIe, `/dev/hailo0`, HailoRT 4.23.0, TAPPAS 5.1.0 |
| camera | USB3.0 Sunplus `1bcf:2034`, MJPG 1080p/720p to 200 fps, `/dev/video0` |
| radio | RTL8812AU `0bda:881a` + 2 × 9 cm stock omni |
| wfb-ng | `26.10.2.80819-59adeac0`, **Debian package**, system-wide |
| model | `balloon_aug.hef`, YOLOv8 decode, foveated input, tracker + ego-motion |
| logs | `~/balloon_hailo/flights/<date>_flightNN/` — 2.9 GB of history |

**Second radio on the airframe:** an analog 5.8 GHz VTX to goggles, running
simultaneously. Its channel must be confirmed in MHz before flight.

---

## 2. Blockers

### B1 — the in-tree rtw88 driver destroys the link (CRITICAL)

Observed this boot:

```
[70.013] usb 3-2: New USB device found, idVendor=0bda, idProduct=881a
[70.015] rtw88_8812au 3-2:1.0: Firmware version 52.14.0
[71.161] usb 3-2: New USB device found  ...repeating every 1.15 s...
```

Eight re-enumeration cycles, then the adapter disappears from USB entirely.
`lsusb` shows nothing, `wlan1` never appears. It reads as dead hardware. It is
not — `rtw88_8812au` claims the chip, fails its firmware download
(`write 0x1000 ... failed: -71`), and knocks it off the bus.

`rtw88` also cannot inject, so it is useless for wfb-ng even when it succeeds.

**Nothing else on this Pi uses it.** Verified: built-in wifi `wlan0` is
`brcmfmac` (Broadcom); zero Realtek PCI devices; the only Realtek USB device is
the 8812AU itself.

Fix — `/etc/modprobe.d/wfb-blacklist-rtw88.conf`:

```
blacklist rtw88_8812au
blacklist rtw88_8812a
blacklist rtw88_8814au
install rtw88_8812au /bin/false
install rtw88_8812a  /bin/false
```

Then `sync`, unload the modules, and **physically replug the adapter** — a
device that has left the bus cannot re-enumerate on its own.

Leave `rtw88_core` and `rtw88_usb` alone; they are shared infrastructure.

**Gate:** `wlan1 -> rtl88xxau_wfb` across three consecutive clean reboots
(`sudo reboot`, never a power pull — that is what emptied this file last time).

### B2 — wfb-ng versions differ between ends

| | version |
|---|---|
| production Pi | `26.10.2.80819-59adeac0` (Debian package) |
| ground station | `26.10.19.60646-89f50a36` |

Different commits can disagree about the wire format, and the failure is
**silent**: healthy transmitter, receiver showing nothing, no error anywhere,
because wfb-ng is stateless broadcast with no handshake to fail.

**Change the ground station, not the Pi.** Three things already call the Pi's
packaged install — `link_lowlat/balloon_annotated_tx.py`, `gcs_field.py`,
`GCS/gcs_field.py` — plus three `wfb-cluster-*` systemd units. Swapping it
risks existing tooling for no benefit; the GCS is a dedicated machine.

Pin everything to **`26.10.2.80819-59adeac0`**.

**Gate:** both ends print that exact string.

### B3 — the analog VTX channel is unknown

"L2" is probably Band L (lowband), which maps to **5373 MHz or 5399 MHz**
depending on manufacturer. If so it is ~470 MHz clear of our channel and
coexistence is a non-issue.

Band letters are **not standardised**. Read the frequency in MHz off the
goggles or the VTX OSD. If it lands inside 5725–5865, we move wfb-ng to the far
end of the band and re-check intermodulation.

Coupling, for context — a 25 dBm VTX near the adapter:

| separation | power into the RTL8812AU |
|---|---|
| 10 cm | −2.7 dBm |
| 20 cm | −8.7 dBm |
| 50 cm | −16.7 dBm |

Saturation begins near −30 dBm, damage risk approaching +10 dBm.

**Mitigating factor:** on the drone our adapter is **transmit-only** — we run
`wfb_tx` and nothing else — so desensitisation does not apply. Only damage and
intermodulation do. If an uplink is ever added, this becomes much harder.

Regardless: ≥30 cm separation, cross-polarised, both terminated before power-up.

**Gate:** VTX frequency confirmed in MHz, and both radios powered together on
the bench with the link still passing traffic.

---

## 3. Architecture

```
         ┌─ Hailo tracker (UNMODIFIED) ─────────────────────────┐
camera ──┤   --out /tmp/annot.mp4   (named pipe)                │
         │   --csv / --record / flights/  unchanged on SD       │
         └──────────────┬───────────────────────────────────────┘
                        │ fragmented MP4, H.264 already encoded
                 ffmpeg -c copy  (no re-encode)
                   ├──→ flights/<id>/flight.mp4      (disk, as before)
                   └──→ RTP/UDP 5602 ──→ wfb_tx -p 0 ─┐
                                                       │
   track rows + FC telemetry ──→ UDP 5603 ──→ wfb_tx -p 1 ─┤  5.8 GHz
                                                       │
GROUND  wfb_rx -p 0 → UDP 5600 → decode → window ◄─────┤
        wfb_rx -p 1 → UDP 5610 → log + analysis   ◄─────┘
```

**The tracker is not edited.** It already pipes annotated BGR24 frames into
ffmpeg, which encodes H.264 and writes *fragmented* MP4 — the format designed
to be read before it is finished — to whatever `--out` names. Point `--out` at
a named pipe and a second ffmpeg reads the finished H.264 and fans it out to
both disk and radio with `-c copy`, no re-encode, no added latency.

**Boxes are burned into the pixels, not drawn on the ground.** The tracker drew
them on that exact frame, so alignment is structural. Your own script header
records why ground-side redrawing failed: the streamed frame and the frame the
boxes described were different frames, so the box trailed the balloon — and
with nothing tracked the tracker emits no rows at all, freezing the counter and
leaving stale boxes on screen.

The port-1 stream is therefore for **logging and analysis**, not for drawing.

---

## 4. Settings

| | value | why |
|---|---|---|
| channel | **165 (5825 MHz)**, pending B3 | tested; move if the VTX conflicts |
| bandwidth | HT20 / `-B 20` | |
| **MCS** | **3** (16QAM 1/2, ~26 Mbit/s) | the tracker's CRF 23 output needs it |
| FEC | **k=8 / n=12** | 4/6 was tried and caused real loss — see §7 |
| FEC flush | `-T 20` ms | blocks fill naturally at 60 fps; this is a safety net |
| radio ports | 0 = video, 1 = telemetry | wfb-ng multiplexes on one adapter |
| link id | 0 both ends | |

### Budget

| stream | payload |
|---|---|
| annotated H.264 (CRF 23, measured) | 7.36 Mbit/s |
| track rows + FC telemetry | 0.10 Mbit/s |
| **total** | **7.46 → 11.2 Mbit/s on air** |
| MCS 3 ceiling | 11.3 Mbit/s payload |

This is tight. The tracker encodes at **constant quality, not constant
bitrate**, so motion spikes it. See §7 for the decision this forces.

---

## 5. Range with the stock 9 cm omnis

These rods are dimensioned for 2.4 GHz (half-wave 6.25 cm); at 5.8 GHz a
half-wave is 2.6 cm. Listings claim 5–6 dBi — expect **2–3 dBi** in reality.

| config | range |
|---|---|
| **MCS 3**, 2 dBi both ends, 10 dB fade | **259 m** |
| MCS 1, 2 dBi both ends | 461 m |
| MCS 1, 2 × 9 dBi patch on the ground | 1.46 km |

**Plan for 250–350 m.** Polarisation costs more than gain here: both linear
antennas must share orientation, and a 45° bank costs 3 dB, 60° costs 6 dB, 90°
costs 20–30 dB and the link is gone. Mount the drone's two antennas at **90° to
each other** so no single attitude nulls both.

The patches you already own take this to 1.46 km with zero software change.
They are by far the cheapest dB available.

---

## 6. Loss and latency targets — both are met with margin

**Loss.** At ~820 pkt/s with FEC 8/12, parity repairs up to **273 pkt/s**
before anything is truly lost. The target of 5–20 pkt/s is 0.6–2.4% — about
**13× inside** the envelope. The bench run already sat there: `fec_recovered`
1–22/s, `lost` **0**.

Note `fec_recovered` is *not* loss. It counts packets rebuilt before the
decoder ever saw a gap. Zero would mean the 50% FEC overhead was being wasted.

**Latency.** Floor at 60 fps after the decoder fix:

| stage | ms |
|---|---|
| sensor integration | 16.7 |
| USB + MJPEG decode | 5 |
| x264 encode | 16.7 |
| FEC fill + serialise | 10 |
| decode (slice-threaded) | 16.7 |
| jitter buffer | 10 |
| display refresh | 16.7 |
| **total** | **~92 ms** |

The 200 ms target has 3× headroom. The single largest win already banked is
`avdec_h264 thread-type=slice` on the ground: the default `auto` selects frame
threading, which buffers one frame per core — ~260 ms on an 8-core laptop, and
nothing logs it.

---

## 7. The one open decision: MCS 3 vs MCS 1

The tracker's encoder is CRF 23 — constant quality, variable bitrate, measured
7.36 Mbit/s average with spikes. We cannot cap it without editing the tracker.

| option | range | cost |
|---|---|---|
| **A. MCS 3, `-c copy`** | 259 m | none — fewest moving parts |
| B. MCS 1 + re-encode capped at 4 Mbit/s | 461 m | ~1 CPU core, 1–2 frames latency, one more failure point |
| C. MCS 3 + fit the patches | 820 m | none in software |

**Recommended: A for this flight.** It is the configuration already proven at
0% loss, and an integration flight should change one thing at a time. If 260 m
proves short, C is an antenna swap, not a code change.

---

## 8. Change list

On the Pi:

1. Write the rtw88 blacklist, `sync`, unload, replug. *(B1)*
2. `mkfifo /tmp/annot.mp4`
3. FIFO reader: `ffmpeg -i /tmp/annot.mp4 -c copy -f mp4 flights/<id>/flight.mp4 -c copy -f rtp -payload_type 96 udp://127.0.0.1:5602`
4. Telemetry bridge: tail the track rows + FC telemetry → UDP 5603
5. `wfb_tx -p 0 -u 5602` (video) and `wfb_tx -p 1 -u 5603` (telemetry)
6. Monitor-mode bring-up for `wlan1` on the agreed channel
7. systemd units with `Restart=always`, reader ordered **before** the tracker

On the ground:

8. Rebuild wfb-ng at `26.10.2.80819-59adeac0`. *(B2)*
9. `wfb_rx -p 0 → 5600` + viewer with `avdec_h264 thread-type=slice max-threads=1`
10. `wfb_rx -p 1 → 5610` + a log writer

Untouched, by design: `balloon_tracker_hailo.py`, the `flights/` layout,
`--record` / `--csv`, the HDMI/OSD path, FC telemetry, and the system wfb-ng
package.

---

## 9. Risks

**A named pipe blocks its writer when nothing is reading.** If the FIFO reader
dies mid-flight, the tracker's ffmpeg stalls on write, and the tracker stalls
with it. This is the most dangerous item here — it can take down tracking,
which currently cannot fail.

Mitigations: reader starts first and is held up by systemd `Requires=`/`After=`;
bench-test killing the reader while the tracker runs and confirm tracking
survives. **If it does not, fall back to a copy of the tracker with a
non-blocking `--stream` writer — a new file, leaving the original untouched.**

**CRF spikes exceed the link.** Watch `fec_recovered` during the bench run with
the camera pointed at high-motion scenes.

**Nothing restarts `wfb_tx` today.** systemd with `Restart=always`, and confirm
the tracker keeps recording locally when the radio link drops — local recording
must never depend on the radio.

---

## 10. Bench checks before flight

1. `wlan1 -> rtl88xxau_wfb` across three clean reboots
2. Both ends print `26.10.2.80819-59adeac0`
3. Tracker fps unchanged with `--out` pointed at the FIFO
4. Kill the FIFO reader — tracking must survive
5. Video + boxes on the ground, boxes aligned with the target
6. Track rows arriving on port 1 with video running; kill video, telemetry continues
7. VTX frequency confirmed in MHz
8. **Both radios powered together**, link still passing traffic
9. Thermals under sustained load (idle is 38 °C; Hailo + x264 + radio is not idle)
10. Pull the radio mid-run — local recording and tracking must continue
