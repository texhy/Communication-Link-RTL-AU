# Ground Station setup — handoff

You are setting up **the ground station (GCS)** half of a wfb-ng digital video
link. The other machine is already built and acts as the drone. Both machines
run Ubuntu and each has its own RTL8812AU USB adapter.

Work through this top to bottom. Each stage has a gate: do not continue past a
gate that fails, because every later stage depends on it and a failure further
down will be misattributed.

---

## 1. What this link is

Not WiFi. The adapter is put into monitor mode and frames are injected raw —
no association, no ACKs, no retransmission, no rate control. Loss is absorbed
by forward error correction instead of retries, because a retransmitted video
frame arrives too late to be worth anything.

```
DRONE machine                                   GROUND machine (you)
camera -> H.264 -> UDP 5602
UDP 5602 -> wfb_tx -> adapter
                         ~~ 5.8 GHz ~~
                                      adapter -> wfb_rx -> UDP 5600
                                      UDP 5600 -> decode -> window
```

The two UDP ports are seams. Everything above them knows about video and
nothing about radio; everything below knows about radio and nothing about
video. Debug one half at a time.

## 2. Hardware gate

```bash
lsusb | grep -i 0bda
```

Required: `0bda:8812` or `0bda:881a` (RTL8812AU). **`0bda:8812bu`,
`0bda:b812`, 8811, 8812CU and 8814AU will not work** — wfb-ng needs the
8812AU specifically, and no amount of configuration substitutes.

Also needed: both antennas screwed on. Running an adapter at power into an
unterminated connector is how the previous radio on this project was
destroyed.

## 3. Install

```bash
sudo ./setup-driver.sh
```

Installs dkms, kernel headers, libsodium, iw, v4l-utils, rfkill and the
gstreamer plugins, then builds the patched driver.

Why a patched driver: the stock Realtek driver will enter monitor mode but
silently refuses to **inject**, which is the one thing wfb-ng needs. This is
svpcom's fork, which registers as `88XXau_wfb` (USB driver name
`rtl88xxau_wfb`).

It builds into `~/rtl8812au`. **That path must contain no spaces.** The
driver's Makefile splits unquoted paths on whitespace and fails with a
misleading `hal/phydm/phydm.mk: No such file or directory`. Do not relocate
the build into a directory with a space in its name.

If the source is not bundled in `driver-src/`, the script clones
`https://github.com/svpcom/rtl8812au.git`, so that case needs network.

**Gate:** the script must end with `adapter bound to the patched driver`.
If it stops on `key was rejected by service`, Secure Boot is refusing the
unsigned module — it must be disabled in BIOS. Nothing else will work until
then.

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

Must reach **`0 failed`**. Warnings are fine. It checks the adapter ID, the
bound driver, monitor-mode support, whether your channel is legal in this
machine's regulatory domain, binary architecture, library resolution, both
key files, bandwidth consistency, bitrate against radio capacity, and the
gstreamer elements.

Two warnings are expected on this machine and are not problems:

- **no camera** — the ground side does not need one
- **not in monitor mode yet** — that is stage 6

### Pay attention to the channel-interference check

It compares your configured channel against every other wireless interface on
*this* machine. An 80 MHz home WiFi channel covers four 20 MHz channels: a
router on channel 157 at 80 MHz occupies 5735–5815 MHz and swallows
149/153/157/161.

The drone machine's own WiFi forced the default to channel **165** (5825 MHz).
If this machine's WiFi overlaps 165, do **not** just change it here — the
channel must be identical on both ends. Pick one clear on both and set it on
both, e.g. `sudo CHANNEL=173 ./radio.sh` on each.

## 5. Rehearse without the radio

```bash
sudo ./selftest.sh
```

Creates two virtual radios with `mac80211_hwsim` and runs the real wfb-ng
across them — real FEC, real libsodium encryption, the real key pair. Only the
RF is simulated. It does not touch your RTL8812AU.

This machine has no camera, so point it at any webcam, or skip this stage and
rely on the drone machine's result:

```bash
sudo CAM=/dev/video0 ./selftest.sh
```

**Gate:** `PASS`. If this fails, the problem is software or keys, and there is
no point touching the radio. If it passes, every piece of software and both
keys are proven and any later failure is in the radio or the air.

## 6. Monitor mode

```bash
sudo ./radio.sh
```

Must report `type monitor` and the right frequency. Every step is labelled and
time-limited, so a failure names the call rather than a line number.

### Known open bug — read before running

On the drone machine, `iw dev <iface> set channel 165 HT20` is **SIGKILLed**,
and it wedges the driver so that every later query to that phy blocks forever.
Monitor mode and link-up both succeed; only the channel call dies.

It is unresolved. If it happens here too:

```bash
sudo ./diag-channel.sh
```

That reloads the driver before each of seven attempts (a wedged driver poisons
everything after it) and tries: channel with HT20, channel bare, channel NOHT,
`set freq` instead of `set channel`, channel while the link is down, a 2.4 GHz
channel, and channel 149. It prints the kernel messages each attempt produced
and flags an oops or call trace.

Interpretation:
- **one attempt reports WORKS** — that is the call `radio.sh` should use
- **all attempts die with a kernel crash** — the driver build is at fault, not
  the command. svpcom's fork is v5.2.20 and its monitor-channel path is old
  against kernel 6.8. The fix is different driver source, not different syntax.

Record which it is. If this machine's kernel differs from the drone machine's,
that comparison is itself the most useful datapoint available.

## 7. Run the link

Receiver first. The link is stateless broadcast so order does not strictly
matter, but starting the sink first means the counters climb from zero and you
never have to wonder whether something was lost before the listener existed.

```bash
sudo ./gcs.sh        # leave running
./view.sh            # second terminal
```

Then the drone machine runs `sudo ./radio.sh`, `sudo ./drone.sh`, `./camera.sh`.

When finished, on both machines:

```bash
sudo ./cleanup.sh
```

## 8. Reading the receiver

The `wfb_rx` stats line is the instrument.

| | |
|---|---|
| packets in rising | frames are arriving |
| **fec_rec** rising | packets are being *rebuilt* from parity — the link works but is spending margin. Brief is fine; constant is a warning. |
| **lost** rising | past the FEC cliff. With k=8/n=12 you survive 33% loss and then fall off hard. There is no graceful fade like analog. |
| rssi / snr | per antenna. Both should read within a few dB. A large gap means a bad pigtail or a missing antenna. |

## 9. Hard rules

- **Never run `wfb_keygen`.** `keys/drone.key` and `keys/gs.key` are one
  matched pair and both machines carry both. Regenerating on one side kills
  the link **silently** — there is no handshake to fail, so you get a healthy
  transmitter and a receiver showing nothing at all.
- **`CHANNEL`, `BANDWIDTH`, `RADIO_PORT` and `LINK_ID` must be identical on
  both ends**, and `BANDWIDTH` must agree with `WFB_BW` (HT20 ↔ 20). Any
  mismatch produces silence, not an error.
- **Keep the antennas 2–3 m apart on the bench.** At 30 dBm into a receiver
  10 cm away the front end saturates and the result is worse than at 100 m.
  This causes more failed bench tests than anything else.
- **Do not edit `config.sh` to change a setting for one run.** Override it:
  `sudo CHANNEL=173 ./radio.sh`. The file is the shared contract between the
  two machines.
- **These keys are bench keys** committed to a private repo. Generate a fresh
  pair before the link carries anything real.

## 10. Reference — the drone machine, as measured

| | |
|---|---|
| adapter | `0bda:881a` RTL8812AU-VS, driver `rtl88xxau_wfb` |
| regulatory domain | PK — 5725–5875 MHz, channels 149–173 at 30 dBm |
| camera | `/dev/video2`, USB Camera2034; MJPG 1280x720 up to 200 fps |
| measured rate | 30.13 fps, 4.10 Mbit/s encoded |
| encoder | `vah264enc` (GPU, 8% CPU); `x264enc` fallback 29% |
| link budget | 4.10 Mbit/s x FEC 12/8 = 6.2 Mbit/s against MCS 1's ~13 Mbit/s |

MJPG matters: raw YUYV at 1280x720 caps at **10 fps** on that camera because
raw frames do not fit the USB bandwidth. `camera.sh` detects this.

## 11. What to report back

1. `./verify.sh` output — the pass/fail count and any failures
2. `sudo ./selftest.sh` result — PASS or the logs
3. `sudo ./radio.sh` output — in particular whether the channel call survives
4. If it does not: full `sudo ./diag-channel.sh` output, plus `uname -r`
5. Once the link runs: a `wfb_rx` stats line, and the distance between the
   antennas when it was taken
