# zfs-sleep-pool-when-idle

Puts a ZFS pool's spinning disks to sleep once the whole pool has been idle for a while, and logs every sleep and every wake.

A disk's own sleep timer often never fires, because something keeps asking the disk how it is. This goes by what is read and written instead.

## Install

It runs on any Linux machine with ZFS, and the image comes for amd64, arm64, arm, 386, ppc64le, riscv64 and s390x. The machine itself needs `hdparm` and `smartctl`; it says at the start if one is missing.

- **With docker:** put your pool's name in `POOLS` in [docker-compose.yml](docker-compose.yml) and run `docker compose up -d`.
- **On TrueNAS:** Apps, Discover Apps, Install via YAML, and paste that file.
- **Without docker:** `make install` as root sets up a systemd service, with its settings in `/etc/default/zfs-sleep-pool-when-idle`.

It starts with `WATCH_ONLY` on, which logs what it would do and stops no disk. Run it that way for a day, read the log, then set it to `false`.

Every image is signed with cosign and carries a record of how it was built. To check it:

```bash
gh attestation verify oci://ghcr.io/katbyte/zfs-sleep-pool-when-idle:latest --repo katbyte/zfs-sleep-pool-when-idle
```

## What it does

Every minute it looks at how much each spinning disk in the pool has read and written. Once none has read or written anything for `SLEEP_AFTER`, it tells them all to sleep. A disk wakes by itself at the next read.

Stopping and starting is what wears a disk, so an idle pool is left awake for `AWAKE_AT_LEAST` after it last woke, and is stopped no more than `STOPS_A_DAY` times a day. It is also left awake during a scrub, a rebuild or a SMART self-test.

Only the pools named are touched, and only their spinning disks.

## Settings

| Setting | Default | |
|---|---|---|
| `POOLS` | none | The pools to watch, by name |
| `WATCH_ONLY` | `false` | `true` logs what it would do and stops no disk |
| `SLEEP_AFTER` | `30m` | How long a pool has to be idle before it sleeps, or `never` |
| `AWAKE_AT_LEAST` | `30m` | A pool that has woken stays awake at least this long |
| `STOPS_A_DAY` | `12` | The most times a pool is put to sleep in a day |
| `CHECK_EVERY` | `1m` | How often it looks |
| `SLEEP_SCHEDULE` | none | A different idle time by pool, day and hour |
| `TRACE_WAKES` | `false` | `true` finds the programs behind a wake |
| `STOP_SAS` | `false` | `true` also stops SAS disks |
| `LOG_LEVEL` | `normal` | `verbose` logs every look, `quiet` only the start, `silent` nothing |

A length of time is a number and `s`, `m` or `h`.

## Schedule

One rule a line: a pool, days, hours and an idle time. All but the time can be left out.

```yaml
SLEEP_SCHEDULE: |
  backup: 10m
  tank: mon-fri 18:00-23:00 60m
  01:00-05:00 never
```

The first rule that covers the pool and the moment wins, and `SLEEP_AFTER` covers the rest. Hours are on the machine's clock, and hours that run past midnight belong to the day they started on.

A rule that cannot be read, or names a pool that `POOLS` does not, is named in the log, and no pool is put to sleep until it is fixed.

## Logs

```text
2026-12-16T18:00:00-0800 zfs-sleep-pool-when-idle v0.1.0 (50a04dc) started: log level normal, a look every 1m, a pool sleeps once idle for 30m and awake for 30m, at most 12 times a day
2026-12-16T18:00:00-0800 pools: tank
2026-12-16T18:00:00-0800 tank: watching 4 spinning disks: sda sdb sdc sdd
2026-12-16T19:42:00-0800 tank: idle for 30 m after 1 h 42 m awake, put its 4 disks to sleep
2026-12-17T03:10:00-0800 tank: woke after 7 h 28 m asleep: 12 reads and 0 writes on sda sdb sdc sdd. datasets used: tank/media (40 reads, 2 writes)
2026-12-17T03:40:00-0800 tank: idle for 30 m after 30 m awake, put its 4 disks to sleep
2026-12-17T04:15:00-0800 tank: woke after 35 m asleep with nothing read or written: sdb
```

A wake line names the disks read or written since the last look, and the datasets used in that time, busiest first. A dataset counts even when the answer came from memory, so the list is where to look, not proof.

With `WATCH_ONLY` the lines say `would put` and `would have woken`. Times are the machine's own.

## The programs behind a wake

With `TRACE_WAKES` on, the kernel notes who touches a pool while it sleeps, and the wake line ends with them, the first first:

```text
... programs behind it, first first: smbd (pid 4121: /usr/sbin/smbd --foreground) asked for data that was not in memory; zfs (pid 9001) changed something
```

It catches a program that reads or writes one of the pool's disks directly, one that asks ZFS for data it has to fetch from disk, and one that has ZFS change something.

Nothing is installed: it uses the kernel's own tracing, only while a pool sleeps. A kernel that will not trace is left alone, and the log says so.

## SAS disks

A pool with a SAS disk is only watched unless `STOP_SAS` is `true`, which needs `sg_start` on the machine. Drives differ, so first try what it does on one disk that is not in a pool:

```sh
echo 1 > /sys/block/sdX/device/scsi_disk/*/allow_restart
sg_start --readonly --pc=3 /dev/sdX
smartctl -d scsi -n standby -i /dev/sdX
dd if=/dev/sdX of=/dev/null bs=1M count=1 iflag=direct
```

The third line should say the disk is in standby, and the last should wait a few seconds and then read without an error.

## Before using it

- **It has full control of the machine.** It has to, to tell disks to sleep.
- **It does not make a pool idle.** A pool that is written to all day will not sleep. On TrueNAS that is the pool holding the system dataset or the apps.
- **Every disk in a pool spins up at once when it wakes.** A large shelf draws a lot in that moment; make sure its power supply is up to it.
- **The first read after a sleep waits about ten seconds** for the disks to spin up.
- **On TrueNAS, its own 90-minute SMART check wakes disks without reading them.** [truenas-standby-aware-smart-check](https://github.com/katbyte/truenas-standby-aware-smart-check) stops that.

`make test` runs the image against a stand-in NAS with made-up disks; see [tests](tests/README.md).
