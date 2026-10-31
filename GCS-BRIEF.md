# Read this first — you are building the ground station

Point of this file: the situation, what is already proven, and the traps that
have actually bitten on this project. The step-by-step procedure is in
[AGENT-SETUP-GCS.md](AGENT-SETUP-GCS.md) — follow that once you have read this.

## The situation

A two-machine wfb-ng digital video link over RTL8812AU adapters.

| | |
|---|---|
| **Drone** | Raspberry Pi 5, Debian 13 trixie, kernel 6.18.50, aarch64. **Done and working.** |
| **Ground** | Your machine. **Arch Linux.** Not started. |

The drone side is finished and verified, so if something fails, suspect your
end. Do not change shared settings unilaterally — `config.sh` is a contract
between the two machines and a mismatch makes the link fail *silently*.

## Already proven on the drone — do not re-litigate

- adapter `0bda:881a` bound to `rtl88xxau_wfb`, surviving reboots
- monitor mode holding on **channel 165 (5825 MHz), HT20, 30 dBm**
- `selftest.sh` **PASS at 93%** over virtual radios: real FEC 8/12, real
  libsodium encryption, the real key pair, real monitor-mode injection
- a decoded frame was a genuine picture, not corruption
- camera `/dev/video0` (USB, MJPG 1280x720), encoder `x264enc`, ~4 Mbit/s

So the keys in `keys/` are known good, the FEC and crypto paths are known good,
and the wire format is known good. Your job is to reproduce that on Arch and
then receive.

## Your target numbers — these must match exactly

| | |
|---|---|
| wfb-ng version | `26.10.2.80819-59adeac0` (the drone's Debian package; see gcs/GCS-INSTRUCTIONS.md) |
| channel / bandwidth | 165 (5825 MHz) / HT20 |
| FEC | k=8 n=12 |
| MCS | 1 |
| radio port / link id | 0 / 0 |

`build-wfb.sh` builds from a pinned commit and prints the version. **If yours
differs, stop** — a version mismatch can change the wire format and the link
goes silent with no error, because wfb-ng is stateless broadcast and has no
handshake to fail.

## Arch-specific notes

`setup-driver.sh` detects `pacman` and installs the right names. Two things it
cannot fix for you:

**Headers must match the RUNNING kernel.** Arch's `linux-headers` tracks the
kernel *package*, not the running version. If you updated the kernel and have
not rebooted, you have headers for the new kernel while running the old one,
and the DKMS build fails. The script checks `/lib/modules/$(uname -r)/build`
and tells you to reboot. Do that rather than working around it.

**Arch kernels are new, so the rtw88 conflict is near-certain.** See below.

**Kernel 7.x: svpcom's driver oopses without `patches/`.** Kernel 7.x passes
`struct wireless_dev *` to the cfg80211 key and station callbacks; the driver
still takes `struct net_device *`, and its Makefile demotes the type mismatch
to a warning. It builds, loads, and crashes in `cfg80211_rtw_del_key` on the
first `ip link set down`, holding RTNL so every network command on the machine
hangs until reboot. `setup-driver.sh` applies
`patches/rtl8812au-cfg80211-wdev-ops.patch` (inert on older kernels). Gate: the
dkms `make.log` has no `incompatible-pointer-types` warnings.

**No gstreamer plugins? `view.sh` falls back to `ffplay`**, and
`selftest.sh` to ffmpeg, so a ground station works with ffmpeg alone.

## The traps that actually bit on this project

**1. The adapter "disappears" from USB.** Kernels from ~6.15 ship an in-tree
`rtw88_8812au`. It wins the hotplug race against `88XXau_wfb`, fails to
download firmware (`write 0x1000 ... failed: -71`), and knocks the adapter off
the bus entirely. `lsusb` then shows nothing and it reads as a dead adapter or
a bad cable. It is not. `setup-driver.sh` blacklists it — but after that you
**must physically unplug and replug the adapter**, because a device that has
left the bus cannot re-enumerate on its own.

`rtw88` also cannot inject, so it is useless here even when it works.

**2. Your own wifi may sit on top of the test channel.** An 80 MHz home channel
covers four 20 MHz channels: a router on channel 157 at 80 MHz occupies
5735–5815 MHz and swallows 149/153/157/161. Channel 165 was chosen for exactly
this reason on the drone's network. `verify.sh` checks yours. If 165 is not
clear on your side, say so — it must then change on **both** machines, not one.

**3. `iw` and `rfkill` live in `/usr/sbin`.** Not on a non-root PATH on some
distros, so they look missing when installed. `lib.sh` already fixes this for
every script; only relevant if you run commands by hand.

**4. Set the channel with the link UP.** On this driver, setting it while the
interface is down fails with `Device or resource busy (-16)`.

**5. First `radio.sh` run may report "NOT in monitor mode".** NetworkManager
sometimes only completes the unmanage *during* that run. Run it a second time
before investigating.

**6. `stop wpa_supplicant on it — exit 1` is normal.** It means none was
running.

## Known unresolved issue — not yours, but be aware

On a third machine (Ubuntu laptop, kernel 6.8, x86-64), `iw dev <if> set
channel 165 HT20` is **SIGKILLed** and wedges the driver so every later query
to that phy blocks forever. The same adapter and the same driver commit work
fine on the Pi, so it is specific to that laptop. `diag-channel.sh` exists to
isolate it. If you hit the same thing on Arch, run it and report — that would
be a valuable third data point.

## Hard rules

- **Never run `wfb_keygen`.** `keys/drone.key` and `keys/gs.key` are one matched
  pair and both machines carry both. Regenerating on one side kills the link
  silently.
- **Keep the antennas 2–3 m apart on the bench.** At 30 dBm into a receiver
  10 cm away the front end saturates and the result is worse than at 100 m.
- **Both antennas must be fitted before transmitting.** Running a radio at
  power into an unterminated connector destroyed the previous transmitter on
  this project.
- **Override, do not edit `config.sh`**: `sudo CHANNEL=173 ./radio.sh`.

## What to do

1. `sudo ./setup-driver.sh` — then **replug the adapter**
2. `./build-wfb.sh` — must print `26.10.19.60646-89f50a36`
3. `./verify.sh` — must reach **0 failed**
4. `sudo ./selftest.sh` — must PASS
5. `sudo ./radio.sh` — must show `type monitor` on 5825 MHz
6. `sudo ./gcs.sh` — leave running
7. `./view.sh` — second terminal

Then say the drone can start. Report back: the `verify.sh` pass/fail count, the
wfb-ng version string, the `radio.sh` result, and once running, a `wfb_rx`
stats line plus the distance between the antennas when it was taken.

## Reading the receiver

`wfb_rx` prints the only instrument that matters.

- **packets in rising** — frames arriving
- **fec_rec rising** — packets being rebuilt from parity. Working, but
  spending margin. Brief is fine; constant is a warning.
- **lost rising** — past the FEC cliff. k=8/n=12 survives 33% loss then falls
  off hard. No graceful fade like analog.
- **rssi / snr** — per antenna; a large gap means a bad pigtail or a missing
  antenna.
