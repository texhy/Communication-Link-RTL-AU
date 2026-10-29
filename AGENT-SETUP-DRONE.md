# Drone (air side) setup — handoff

You are setting up **the drone / air side** of a wfb-ng digital video link.
The other machine is the ground station and follows `AGENT-SETUP-GCS.md`.
Both machines run Ubuntu and each needs its own RTL8812AU USB adapter.

Either machine can play either role — the package is symmetric and the role is
decided by which script you run, not by which copy you installed. This machine
is the drone because it has the camera attached.

Work top to bottom. Each stage has a gate: do not continue past a failed gate,
because everything later depends on it and the failure will be misattributed.

---

## 1. What this link is

Not WiFi. The adapter is put into monitor mode and frames are injected raw —
no association, no ACKs, no retransmission, no rate control. Loss is absorbed
by forward error correction sent up front, because a retransmitted video frame
arrives too late to be worth anything.

```
THIS machine (drone)                            GROUND machine
camera -> H.264 -> UDP 5602          camera.sh
UDP 5602 -> wfb_tx -> adapter        drone.sh
                         ~~ 5.8 GHz ~~
                                     adapter -> wfb_rx -> UDP 5600   gcs.sh
                                     UDP 5600 -> decode -> window    view.sh
```

UDP 5602 is a seam. `camera.sh` writes to it and knows nothing about radio —
it would behave identically over a cable. That is what lets you test the video
half and the radio half separately.

## 2. Hardware gate

```bash
lsusb | grep -i 0bda
ls /dev/video*
```

Required: `0bda:8812` or `0bda:881a` (RTL8812AU). **`0bda:8812bu`,
`0bda:b812`, 8811, 8812CU and 8814AU will not work** — wfb-ng needs the
8812AU specifically and no configuration substitutes.

Both antennas must be screwed on before anything transmits. Running a radio at
power into an unterminated connector is how the previous transmitter on this
project was destroyed.

## 3. Install

```bash
sudo ./setup-driver.sh
```

Installs dkms, kernel headers, libsodium, iw, v4l-utils, rfkill and the
gstreamer plugins, then builds the patched driver.

Why patched: the stock Realtek driver enters monitor mode but silently refuses
to **inject**, which is the one thing wfb-ng needs. This is svpcom's fork,
which registers as `88XXau_wfb` (USB driver name `rtl88xxau_wfb`).

It builds into `~/rtl8812au`. **That path must contain no spaces.** The
driver's Makefile splits unquoted paths on whitespace and fails with a
misleading `hal/phydm/phydm.mk: No such file or directory`. Do not move the
build into a directory whose name has a space.

**Gate:** must end with `adapter bound to the patched driver`. If it stops on
`key was rejected by service`, Secure Boot is refusing the unsigned module and
must be turned off in BIOS. Nothing works until then.

### Arch Linux

`setup-driver.sh` detects `pacman` and installs the Arch equivalents
(`base-devel`, the `-headers` package matching the running kernel, `libsodium`,
`libpcap`, `gst-plugins-{base,good,bad,ugly}`, `gst-libav`). Two further
differences are handled automatically:

- **The bundled `bin/` binaries do not run on Arch.** They link
  `libsodium.so.23` and `libpcap.so.0.8`; Arch ships `.so.26` and `.so.1`.
  `setup-driver.sh` calls `./build-wfb.sh`, which builds the same wfb-ng commit
  (`3504a387`, the one `bin/` came from, so the wire protocol matches an Ubuntu
  peer) into `bin-local/`. The scripts use `bin-local/` whenever it exists.
  You can run `./build-wfb.sh` by itself, without sudo.
- **The in-kernel `rtw88_8812au` driver (kernel 6.14 and later) claims the
  adapter first.** It cannot inject frames, and while it holds the device
  `88XXau_wfb` never binds. On some machines it also makes the adapter reset
  about once a second. `setup-driver.sh` blacklists it in
  `/etc/modprobe.d/wfb-rtw88-blacklist.conf`. **Unplug and replug the adapter
  afterwards.**

- **svpcom's driver crashes the kernel on 7.x.** Recent kernels pass a
  `struct wireless_dev *` to the key and station callbacks where they used to
  pass a `struct net_device *`. The driver's Makefile turns
  `incompatible-pointer-types` into a warning, so the module builds and loads,
  and then oopses in `cfg80211_rtw_del_key` on the first `ip link set down`.
  That thread still holds RTNL, so every network call on the machine
  (NetworkManager, `ip`, `iw`) blocks until you **reboot**. Unplugging does not
  clear it. `patches/rtl8812au-cfg80211-wdev-ops.patch` fixes this, and
  `setup-driver.sh` applies it. The patch detects the API from the kernel's
  own declarations, so it is a no-op on Ubuntu 6.8. **Gate:** the dkms build
  log shows no `incompatible-pointer-types` warnings for `ioctl_cfg80211.c`.

## 4. Preflight gate

```bash
./verify.sh
```

Must reach **`0 failed`**. Warnings are fine.

The drone-specific checks are the camera ones. `CAM` defaults to `auto`, which
picks a device that actually supports the configured mode, preferring an
external camera over a built-in one — on a laptop, `/dev/video0` is almost
always the lid webcam. Confirm it chose the camera you intend; if not, override
it: `CAM=/dev/video4 ./verify.sh`.

**MJPG matters.** Raw YUYV at 1280x720 caps at about **10 fps** on a typical
USB camera because raw frames do not fit the bus bandwidth. MJPG at the same
size goes far higher. `verify.sh` fails the mode check if the camera cannot do
the configured resolution and framerate, and warns if it has no MJPG.

Also read the channel-interference check: it compares your channel against
every other wireless interface on this machine. An 80 MHz home WiFi channel
covers four 20 MHz channels — a router on channel 157 at 80 MHz occupies
5735–5815 MHz and swallows 149/153/157/161. That is why the default is channel
**165** (5825 MHz) rather than 149. If this machine's WiFi overlaps 165, do not
just change it here: the channel must be identical on both ends. Pick one clear
on both and set it on both.

## 5. Rehearse without the radio

```bash
sudo ./selftest.sh
```

Creates two virtual radios with `mac80211_hwsim` and runs the real wfb-ng
across them — real FEC, real libsodium encryption, the real key pair, your
real camera. Only the RF is simulated. It does not touch your RTL8812AU.

**Gate:** `PASS`, and open the `selftest-frame.jpg` it writes to confirm the
picture is real rather than green mush. If this fails, the problem is software,
keys or camera, and there is no point touching the radio yet.

## 6. Monitor mode

```bash
sudo ./radio.sh
```

Must report `type monitor` and the right frequency. Every step is labelled and
time-limited, so a failure names the call rather than a line number.

### Known open bug — read before running

On the machine this package was built on, `iw dev <iface> set channel 165 HT20`
is **SIGKILLed**, and it wedges the driver so every later query to that phy
blocks forever. Monitor mode and link-up both succeed; only the channel call
dies. Unresolved.

If it happens here:

```bash
sudo ./diag-channel.sh
```

Reloads the driver before each of seven attempts (a wedged driver poisons
everything after it) and tries: channel with HT20, channel bare, channel NOHT,
`set freq` instead of `set channel`, channel while the link is down, a 2.4 GHz
channel, and channel 149. It prints the kernel messages each attempt produced
and flags an oops or call trace.

- **one attempt reports WORKS** — that is the call `radio.sh` should use
- **all die with a kernel crash** — the driver build is at fault, not the
  command. svpcom's fork is v5.2.20 and its monitor-channel path is old against
  kernel 6.8. The fix is different driver source, not different syntax.

Record which, and note `uname -r`. If this machine's kernel differs from the
other one's, that comparison is the most useful datapoint available.

## 7. Run the link

Start the ground station first. The link is stateless broadcast so order does
not strictly matter, but a receiver that is already listening means the
counters climb from zero and you never wonder whether something was lost before
anyone was listening.

Ground machine: `sudo ./radio.sh`, then `sudo ./gcs.sh`, then `./view.sh`.

Then here:

```bash
sudo ./drone.sh      # leave running
./camera.sh          # second terminal
```

`camera.sh` takes an optional device: `./camera.sh /dev/video4`.

When finished, on both machines:

```bash
sudo ./cleanup.sh
```

## 8. Tuning, if the picture is poor

Change one thing at a time, and remember the radio settings must stay identical
on both ends.

| Symptom | Try |
|---|---|
| picture arrives but stutters | raise the viewer's jitter buffer on the ground: `./view.sh 60` |
| latency too high | lower it: `./view.sh 0` — lowest latency, stutters on loss |
| `lost` climbing on the ground | lower the bitrate: `CAM_BITRATE=2500 ./camera.sh` |
| still losing packets | more redundancy: `FEC_N=16` on **both** ends (k=8/n=16 survives 50% loss, costs 2x bandwidth) |
| want more range | lower MCS on both: `MCS=0` — slower but needs less signal |
| want more framerate | `CAM_FPS=60 ./camera.sh`, but raise `CAM_BITRATE` with it and re-check it fits |

Capacity check before raising anything: MCS 1 at 20 MHz carries about
13 Mbit/s. Your video bitrate multiplied by `FEC_N/FEC_K` must stay comfortably
under that. `verify.sh` does this arithmetic and fails if it does not fit.

## 9. Hard rules

- **Never run `wfb_keygen`.** `keys/drone.key` and `keys/gs.key` are one
  matched pair and both machines carry both. Regenerating on one side kills the
  link **silently** — there is no handshake to fail, so you get a healthy
  transmitter and a receiver showing nothing.
- **`CHANNEL`, `BANDWIDTH`, `RADIO_PORT`, `LINK_ID`, `FEC_K`, `FEC_N`, `MCS`
  and `WFB_BW` must match on both ends**, and `BANDWIDTH` must agree with
  `WFB_BW` (HT20 ↔ 20). Any mismatch produces silence, not an error.
- **Keep the antennas 2–3 m apart on the bench.** At 30 dBm into a receiver
  10 cm away the front end saturates and the result is worse than at 100 m.
  This causes more failed bench tests than anything else.
- **Do not edit `config.sh` for a single run.** Override it:
  `sudo CHANNEL=173 ./radio.sh`. That file is the contract between the two
  machines and they must agree.
- **These are bench keys** in a private repo. Generate a fresh pair before the
  link carries anything real.

## 10. What to report back

1. `./verify.sh` output — pass/fail count, and which camera `auto` chose
2. `sudo ./selftest.sh` result — PASS, plus whether `selftest-frame.jpg` is a
   real picture
3. `sudo ./radio.sh` output — in particular whether the channel call survives
4. If not: full `sudo ./diag-channel.sh` output plus `uname -r`
5. Once running: a `wfb_rx` stats line from the ground machine, the camera
   settings used, and the distance between the antennas when it was taken
