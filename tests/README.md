# Tests

`make test` builds the image and runs it against a stand-in NAS: a container with made-up disks and pools. It needs docker, and no NAS and no disks.

| File | What it is |
|---|---|
| [test-on-a-stand-in-nas.sh](test-on-a-stand-in-nas.sh) | The tests. Each sets up disks and pools, runs the image the way the compose file does, and checks what it logged and which disks it asked to sleep |
| [stand-in/nas](stand-in/nas) | Sets the stand-in NAS up for a test: makes a disk or a pool, reads from a disk, starts a scrub |
| [stand-in/zpool](stand-in/zpool), [hdparm](stand-in/hdparm), [smartctl](stand-in/smartctl) | Stand-ins for the three commands the app runs on a real NAS. `hdparm` writes down every disk it is asked to put to sleep |

What they cannot show is how a real disk behaves: that it stops, and that it wakes by itself at the next read.
