# Tests

`make test` builds the image and runs it against a stand-in NAS: a container with made-up disks, pools and datasets, and plain files where the kernel keeps its tracing. It needs docker, and no NAS and no disks.

| File | What it is |
|---|---|
| [test-on-a-stand-in-nas.sh](test-on-a-stand-in-nas.sh) | The tests. Each sets up disks and pools, runs the image the way the compose file does, and checks what it logged and which disks it asked to sleep |
| [stand-in/nas](stand-in/nas) | Sets the stand-in NAS up for a test: makes a disk or a pool, reads from a disk or a dataset, starts a scrub |
| [stand-in/zpool](stand-in/zpool), [hdparm](stand-in/hdparm), [smartctl](stand-in/smartctl), [sg_start](stand-in/sg_start) | Stand-ins for the commands the app runs on a real machine. `hdparm` and `sg_start` write down every disk they are asked to put to sleep |

What they cannot show is how a real disk and a real kernel behave: that a disk stops and wakes by itself at the next read, and that the kernel notes the programs that touch a pool.
