# rtlu-wfb — wfb-ng video link, two-laptop bench test

Same scripts on both machines. Which role a laptop plays is decided by which
script you run, not by which copy you installed — put the camera on whichever
machine you want to be the drone.

**Setting a machine up for the first time?** Start at
[AGENT-SETUP.md](AGENT-SETUP.md), which routes you to the drone or ground
procedure. This file is the short operating reference once both ends exist.

```
  DRONE laptop                                  GROUND laptop
  camera.sh   camera -> H.264 -> UDP 5602
  drone.sh    UDP 5602 -> wfb_tx -> radio
                                    ~ 5.8 GHz ~
                                                radio -> wfb_rx -> UDP 5600   gcs.sh
                                                UDP 5600 -> decode -> window  view.sh
```

The two UDP ports are seams. Everything above them knows about video and
nothing about radio; everything below knows about radio and nothing about
video. That is what makes this debuggable one half at a time.

## Install (each laptop, once)

```
sudo ./setup-driver.sh      # patched driver; the stock one cannot inject
./build-wfb.sh              # compiles wfb-ng for THIS machine's architecture
./verify.sh                 # must reach "0 failed"
```

`build-wfb.sh` exists because the drone may be ARM and the ground x86-64 — one
prebuilt binary cannot serve both — and because two ends built from different
upstream commits can disagree about the wire format and go silent with no
error. Both ends build from one pinned commit; the script prints the version
and both machines must report the same one.

## Rehearse on one laptop (no second machine, no real radio)

```
sudo ./selftest.sh
```

Creates two fake kernel radios and runs the real wfb-ng across them — real FEC,
real encryption, your real keys. Proves everything except the RF. Do this
before you involve the second laptop; if it fails, the problem is software or
keys, and there is no point touching the radio yet.

## Run the real link

Order matters only for your sanity (the link is stateless broadcast), but
receiver-first means the stats climb from zero and you never wonder whether
something was lost before the listener existed.

| # | Drone laptop | Ground laptop |
|---|---|---|
| 1 | `sudo ./radio.sh` | `sudo ./radio.sh` |
| 2 | | `sudo ./gcs.sh` — leave running |
| 3 | `sudo ./drone.sh` — leave running | |
| 4 | | `./view.sh` — second terminal |
| 5 | `./camera.sh` — second terminal | |

`camera.sh` and `verify.sh` pick the camera automatically (`CAM=auto`),
preferring an external one over a built-in webcam. Override with
`CAM=/dev/videoN` or `./camera.sh /dev/videoN` if it guesses wrong.

Afterwards, on both: `sudo ./cleanup.sh` returns the adapter to normal wifi.

## Must be identical on both ends

Get one of these wrong and you see a healthy transmitter and a silent
receiver — no error, because there is no handshake to fail.

- `CHANNEL` and `BANDWIDTH` (and `BANDWIDTH` must agree with `WFB_BW`)
- `RADIO_PORT` and `LINK_ID`
- the **key pair** — copy `keys/` across; never run `wfb_keygen` on one side
- the patched driver

All of it lives in `config.sh`. Override per-run instead of editing:
`sudo CHANNEL=173 ./radio.sh`.

## Reading the wfb_rx stats

That line is your instrument.

- **packets in rising** — frames are arriving
- **fec_rec rising** — packets are being *rebuilt* from parity. The link works
  but is spending margin. Fine briefly, a warning if constant.
- **lost rising** — past the FEC cliff. With k=8/n=12 you survive 33% loss and
  then fall off hard. There is no graceful fade like analog.
- **rssi / snr** — per antenna. Both antennas should read within a few dB; a
  large gap means a bad pigtail or a missing antenna.

### Logs and live plots (ground side)

`gcs.sh` writes the stats to `wfb_rx.log` and keeps every run in `logs/` with
wall-clock times: `<run>.csv` (one row per second), `<run>-loss.txt` (each
second that lost packets, plus a summary on Ctrl-C) and `<run>-raw.txt`.
Follow loss live with `tail -f logs/latest-loss.txt`; plot it with
`./dashboard.py --open` (http://127.0.0.1:8088/, Python standard library only).

## Bench gotchas

- **Keep the antennas 2–3 m apart.** At 30 dBm into a receiver 10 cm away the
  front end saturates and you get a worse result than at 100 m. This causes
  more failed bench tests than anything else.
- **Mind your own wifi.** `verify.sh` checks this. An 80 MHz home channel
  covers four 20 MHz channels; channel 157 at 80 MHz occupies 5735–5815 MHz
  and swallows 149/153/157/161. Default here is 165 (5825 MHz) for that reason.
- **One adapter per laptop.** A two-laptop test needs two 8812AUs.

## Files

| | |
|---|---|
| `config.sh` | every tunable; nothing else holds settings |
| `lib.sh` | shared helpers (adapter lookup, encoder choice) |
| `setup-driver.sh` | install the patched driver (once per laptop) |
| `verify.sh` | preflight; no root needed |
| `selftest.sh` | full link over two virtual radios |
| `radio.sh` | monitor mode — both laptops |
| `drone.sh` / `gcs.sh` | wfb_tx / wfb_rx |
| `camera.sh` / `view.sh` | video in / video out |
| `cleanup.sh` | adapter back to normal wifi |
| `make-bundle.sh` | build a tarball for the other machine (either role) |
| `AGENT-SETUP.md` | role router -> drone or ground procedure |
| `diag-channel.sh` | isolate the open channel-set crash |
| `build-wfb.sh` | compile wfb-ng for this machine from the pinned commit |
| `bin/` | build output — not in git, architecture-specific |
| `keys/` | drone.key + gs.key — one matched pair, copy both |
| `patches/` | driver fixes applied by `setup-driver.sh` (kernel 7.x cfg80211 API) |
| `linklog.py` | permanent per-run logs in `logs/` (called by `gcs.sh`) |
| `dashboard.py` | live plots of RSSI, SNR, FEC and bitrate (`./dashboard.py --open`, ground side) |

## Reference figures

Measured on the machine this package was built on. Another machine will differ
— particularly the encoder, since VA-API availability depends on the GPU, and
the camera device number. `verify.sh` reports what is true where you run it.

- adapter `0bda:881a` RTL8812AU-VS, driver `rtl88xxau_wfb`, `phy1`
- channels 149–173 allowed at 30 dBm (regulatory domain PK, 5725–5875 MHz)
- camera: USB Camera2034, MJPG 1280x720 up to 200 fps
- measured **30.13 fps**, **4.10 Mbit/s** encoded
- encoder `vah264enc` (GPU, 8% CPU); `x264enc` fallback measured 29%
- 4.10 Mbit/s x FEC 12/8 = **6.2 Mbit/s** against MCS 1's ~13 Mbit/s

Raw YUYV at 1280x720 caps at **10 fps** on that camera — raw frames do not fit
the USB bandwidth. MJPG is why 30 fps is achievable at all.

## Open issue

`iw dev <iface> set channel 165 HT20` is SIGKILLed on the build machine and
wedges the driver; monitor mode and link-up both succeed. Run
`sudo ./diag-channel.sh` to determine whether a different call variant survives
or the driver build is at fault. Both setup documents cover the interpretation.
