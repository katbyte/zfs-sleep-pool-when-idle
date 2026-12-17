# zfs-sleep-pool-when-idle

Puts a ZFS pool's spinning disks to sleep once the whole pool has been quiet for a while, and logs every sleep and every wake.

A disk's own sleep timer often never fires on a NAS, because something keeps asking the disk how it is. This goes by what is read and written instead.

## Install

In the TrueNAS web interface: Apps, Discover Apps, Install via YAML, paste [docker-compose.yml](docker-compose.yml) and put your pool's name in `POOLS`.

It starts with `WATCH_ONLY` on, which logs what it would do and stops no disk. Run it that way for a day, read `docker logs zfs-sleep-pool-when-idle`, then set it to `false`.

## What it does

Every minute it looks at how much each spinning disk in the pool has read and written. Once none has read or written anything for `SLEEP_AFTER`, it tells them all to sleep. A disk wakes by itself at the next read.

A quiet pool is left awake during a scrub, a rebuild or a SMART self-test, and for `AWAKE_AT_LEAST` after it last woke, as stopping and starting is what wears a disk.

Only the pools named are touched, and only their spinning SATA disks.

## Settings

| Setting | Default | |
|---|---|---|
| `POOLS` | none | The pools to watch, by name |
| `WATCH_ONLY` | `false` | `true` logs what it would do and stops no disk |
| `SLEEP_AFTER` | `30m` | How long a pool has to be quiet before it sleeps, or `never` |
| `AWAKE_AT_LEAST` | `30m` | A pool that has woken stays awake at least this long |
| `CHECK_EVERY` | `1m` | How often it looks |
| `SLEEP_SCHEDULE` | none | A different quiet time by day and hour |
| `LOG_LEVEL` | `normal` | `verbose` logs every look, `quiet` only the start, `silent` nothing |

A length of time is a number and `s`, `m` or `h`.

## Schedule

One rule a line: days, hours and a quiet time. Days or hours can be left out.

```yaml
SLEEP_SCHEDULE: |
  mon-fri 18:00-23:00 60m
  sat,sun 08:00-23:00 60m
  01:00-05:00 never
```

The first rule that covers the moment wins, and `SLEEP_AFTER` covers the rest. Hours are on the NAS's clock, and hours that run past midnight belong to the day they started on.

A rule that cannot be read is named in the log, and no pool is put to sleep until it is fixed.

## Logs

```text
2026-12-16T18:00:00-0800 zfs-sleep-pool-when-idle v0.1.0 (50a04dc) started: log level normal, a look every 1m, a pool sleeps once quiet for 30m and awake for 30m
2026-12-16T18:00:00-0800 pools: tank
2026-12-16T18:00:00-0800 tank: watching 4 spinning disks: sda sdb sdc sdd
2026-12-16T19:42:00-0800 tank: quiet for 30 m after 1 h 42 m awake, put its 4 disks to sleep
2026-12-17T03:10:00-0800 tank: woke after 7 h 28 m asleep: 12 reads and 0 writes on sda sdb sdc sdd
2026-12-17T03:40:00-0800 tank: quiet for 30 m after 30 m awake, put its 4 disks to sleep
2026-12-17T04:15:00-0800 tank: woke after 35 m asleep with nothing read or written: sdb
```

The wake lines are for finding what wakes a pool: match their time against what else the NAS was doing. With `WATCH_ONLY` they say `would put` and `would have woken`. Times are the NAS's own.

## Before using it

- **The container has full control of the NAS.** It has to, to tell disks to sleep.
- **It does not make a pool quiet.** A pool that holds TrueNAS's system dataset or its apps is written to all day and will not sleep.
- **The first read after a sleep waits about ten seconds** for the disks to spin up.
- **TrueNAS's own 90-minute SMART check wakes disks without reading them.** [truenas-standby-aware-smart-check](https://github.com/katbyte/truenas-standby-aware-smart-check) stops that.
- **SAS disks are not stopped yet.** Their pool is watched and logged as if `WATCH_ONLY` were on.

`make test` runs the image against a stand-in NAS with made-up disks; see [tests](tests/README.md).
