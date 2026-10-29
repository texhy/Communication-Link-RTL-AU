# rtlu-wfb — wfb-ng video link, two-laptop bench test

Same scripts on both machines. Which role a laptop plays is decided by which
script you run, not by which copy you installed.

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
./verify.sh                 # must reach "0 failed"
```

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
| `make-gcs-bundle.sh` | build the tarball for the ground laptop |
| `bin/` | wfb_tx, wfb_rx, wfb_tx_cmd (x86-64) |
| `keys/` | drone.key + gs.key — one matched pair, copy both |

## This machine, as measured

- adapter `0bda:881a` RTL8812AU-VS, driver `rtl88xxau_wfb`, `phy1`
- channels 149–173 allowed at 30 dBm (regulatory domain PK, 5725–5875 MHz)
- camera `/dev/video2` (USB Camera2034); `/dev/video0` is the built-in webcam
- MJPG 1280x720 up to 200 fps; measured **30.13 fps**, **4.10 Mbit/s** encoded
- encoder `vah264enc` (GPU, 8% CPU) available; `x264enc` fallback measured 29%
- 4.10 Mbit/s x FEC 12/8 = **6.2 Mbit/s** against MCS 1's ~13 Mbit/s
