# Setup — pick a role

This package is symmetric. Both machines install the same thing; the role is
decided by which script you run, not by which copy you installed. Either
machine can be either end — put the camera on whichever one you want to be the
drone.

**Ground-station agent: start with [GCS-BRIEF.md](GCS-BRIEF.md)** — current
project state, what is already proven, and the traps that have actually bitten.

| You are setting up | Read |
|---|---|
| the machine with the camera, transmitting | **[AGENT-SETUP-DRONE.md](AGENT-SETUP-DRONE.md)** |
| the machine with the screen, receiving | **[AGENT-SETUP-GCS.md](AGENT-SETUP-GCS.md)** |

Stages 1–5 (hardware, driver, preflight, virtual-radio rehearsal) are the same
in both; only the run stages differ. Each document is self-contained, so follow
one of them end to end rather than switching between them.

`README.md` is the short operating reference once both ends are built.

Requirements either way: one RTL8812AU USB adapter per machine with both
antennas fitted, Ubuntu or Arch Linux, and the same `config.sh` settings on both ends.
