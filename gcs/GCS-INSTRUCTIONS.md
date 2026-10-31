# Ground station — read this first

You are building the **receiving** half of a video + telemetry downlink. The
drone half is finished, verified and auto-starting; if something does not work,
suspect this end.

## What the drone sends

A Raspberry Pi 5 with a Hailo-8 runs a balloon detector/tracker. It transmits
**two independent streams over one RTL8812AU**, multiplexed by wfb-ng radio port:

| radio port | content | UDP here |
|---|---|---|
| 0 | annotated H.264 video — **boxes already drawn into the pixels** | 5600 |
| 1 | track rows + flight-controller telemetry, as JSON | 5610 (not 5601: that is the RTCP port of an RTP receiver on 5600) |

The boxes are burned in on the drone deliberately. An earlier design sent raw
video plus coordinates and redrew them on the ground; the box always trailed
the balloon, because the streamed frame and the frame the boxes described were
different frames. Do not try to redraw them. The port-1 stream is for logging
and analysis, not for drawing.

## These must match exactly or the link fails silently

There is no handshake in wfb-ng — it is stateless broadcast. A mismatch gives
you a healthy transmitter and a receiver showing nothing, with no error
anywhere.

| | value |
|---|---|
| **wfb-ng version** | `26.10.2.80819-59adeac0` |
| channel / bandwidth | **165 (5825 MHz) / HT20** |
| link id | 0 |
| key | `gs.key`, md5 starts `0a22d758619d` |

FEC and MCS are **not** set here — `wfb_rx` reads them from the session packet.

### Getting the right wfb-ng version

The drone runs the Debian package `wfb-ng 26.10.2.80819-0~trixie`. Match it, by
package if your distro has it, otherwise build from commit `59adeac0` of
`https://github.com/svpcom/wfb-ng.git`. Verify with:

```bash
wfb_rx 2>&1 | grep -o 'WFB-ng version [^,]*'
```

## Hardware

An **RTL8812AU** (`lsusb` shows `0bda:8812` or `0bda:881a`). `0bda:8812bu`,
`b812`, 8811, 8812CU and 8814AU will **not** work — wfb-ng needs this chip.

It needs the **patched driver** (`svpcom/rtl8812au`, binds as
`rtl88xxau_wfb`). The stock driver enters monitor mode but silently refuses to
inject, and `rtw88` cannot inject at all.

Both antennas fitted. The card is 2T2R and `wfb_rx` uses software diversity —
it takes the better copy of each packet, worth several dB in multipath.

## Two traps that cost real time on this project

**1. The adapter "disappears" from USB.** Kernels from ~6.15 ship an in-tree
`rtw88_8812au`. It wins the hotplug race, fails its firmware download
(`write 0x1000 ... failed: -71`), and knocks the adapter clean off the bus —
observed as eight re-enumeration cycles 1.15 s apart, then nothing in `lsusb`.
It looks exactly like dead hardware. Fix:

```
# /etc/modprobe.d/wfb-blacklist-rtw88.conf
blacklist rtw88_8812au
blacklist rtw88_8812a
blacklist rtw88_8814au
install rtw88_8812au /bin/false
install rtw88_8812a  /bin/false
```

Then `sync`, unload the modules, and **physically replug** — a device that has
left the bus cannot re-enumerate itself. Leave `rtw88_core` and `rtw88_usb`
alone. Check nothing else on your machine needs rtw88 first (on the drone, the
built-in wifi is Broadcom, so it was free).

**2. UDP receive buffers must be large, or you lose packets that never reach
wfb_rx.** H.264 delivers a whole frame into the socket at once — measured on
this camera, a P-frame is 21.5 KB (~20 packets) and a keyframe 68.5 KB (**49
packets**). With default buffers the transmitter was dropping 292 pkt/s while
only 2.85 Mbit/s of a 4.2 Mbit/s stream arrived. It is not a throughput limit;
the same radio sustained 19.3 Mbit/s. Fix:

```
# /etc/sysctl.d/99-wfb-ng.conf   <-- 99, see below
net.core.rmem_max = 26214400
net.core.rmem_default = 26214400
net.core.wmem_max = 26214400
```

**Name it `99-`.** The wfb-ng package ships `98-wifibroadcast.conf` setting
5000000, which sorts later and wins — it silently reverted this on reboot here.
Do not edit the package file. Then pass `-R 26214400` to `wfb_rx`;
`gcs-link.sh` already does.

Verify after a reboot: `cat /proc/sys/net/core/rmem_max` must read 26214400.

## Running it

```bash
sudo ./gcs-link.sh      # monitor mode + both receivers
./gcs-link.sh view      # video window          (second terminal)
./gcs-link.sh telem     # decoded track rows    (third terminal)
```

`gcs-link.sh` retries monitor mode up to three times — NetworkManager often
only finishes its unmanage *during* the first pass, so one attempt lands in
`managed` and the second sticks. That is expected, not a fault.

### Latency — do not skip this

The viewer runs `avdec_h264 thread-type=slice max-threads=1`. The default
`auto` selects **frame** threading, which buffers one frame per core before
emitting the first: about **260 ms on an 8-core laptop**, and nothing logs it.
This was the single largest latency source on this project, worth more than
every other tuning combined. Keep it.

Expected end-to-end is roughly 90–150 ms.

## Reading the link

`tail -f /tmp/gcs-video.log`. The stats line is the instrument:

- **packets in rising** — frames arriving
- **`fec_recovered` rising** — packets rebuilt from parity. This is **not
  loss**; it is the FEC doing its job. Healthy is a small nonzero number — on
  the bench it ran 0.89%, peaking at 2.8%, against a 33% tolerance. Zero would
  mean the 50% overhead was being wasted.
- **`lost` rising** — gone for good. With k=8/n=12 you survive 33% loss and
  then fall off hard. No graceful fade like analog.
- **`rssi` / `snr`** — per antenna. Both should read within a few dB; a large
  gap means a bad pigtail or a missing antenna. Expect roughly −50 dBm and
  22 dB SNR at bench distance.
- **`undecryptable` in the first second only** — normal. `wfb_rx` cannot
  decrypt until the first session-key packet arrives. If it persists, your
  `gs.key` is wrong.

## Range, so you know what to expect

With the stock 9 cm omnis at both ends — which are 2.4 GHz parts giving about
2–3 dBi at 5.8 GHz — expect **250–350 m** at MCS 3. Both antennas vertical;
a 45° bank costs 3 dB, 90° costs 20–30 dB and the link drops. A 9 dBi patch on
the ground takes it to ~820 m with no software change.

## Hard rules

- **Never run `wfb_keygen`.** `gs.key` must stay the exact file shipped with
  this directory. Regenerating silently kills the link.
- **Do not change channel, bandwidth or link id alone.** They are a contract
  with the drone; both ends change together or not at all.
- **Keep the antennas 2–3 m from the drone's on the bench.** At 30 dBm into a
  receiver 10 cm away the front end saturates and performs worse than at 100 m.

## What to report back

1. `wfb_rx 2>&1 | grep version` — must be `26.10.2.80819-59adeac0`
2. `cat /proc/sys/net/core/rmem_max` after a reboot — must be 26214400
3. `sudo ./gcs-link.sh` output — must reach `type monitor` on channel 165
4. A stats line from `/tmp/gcs-video.log` once the drone transmits
5. Whether `./gcs-link.sh view` shows a picture, and whether boxes appear on it
