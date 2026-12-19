#!/bin/sh
# Finds the programs behind a wake, with the kernel's own tracing. While a pool sleeps the kernel notes who touches it: who reads or writes one
# of its disks, and inside ZFS who asks for data that is not in memory and who changes something. zfs-sleep-pool-when-idle.sh is run with this
# in front of it. Nothing is installed: it is all files under /sys/kernel/tracing, and a kernel that will not have it is left as it was.
# Each of these runs apart from its caller, so what it sets is gone when it returns, and what the kernel refuses is not said.

tracing=/sys/kernel/tracing

# each pool gets a trace buffer of its own, so nothing else that traces on the machine is disturbed
trace_at() { echo "$tracing/instances/zfs-sleep-$1"; }

# trace_start <pool> <disk>...: from now the kernel notes who touches the pool. fails where the kernel will not trace
trace_start() (
    pool=$1
    shift

    at=$(trace_at "$pool")
    [ -e "$tracing/instances" ] || mount -t tracefs tracefs "$tracing" || exit 1

    # the first of a flood is kept and the rest dropped, as the first is who woke the pool
    mkdir -p "$at" && echo 0 > "$at/tracing_on" && echo 0 > "$at/options/overwrite" && echo > "$at/trace" || exit 1

    # who reads or writes one of the disks. the kernel knows a disk by two numbers, held here as it holds them, in one
    disks=
    for disk in "$@"; do
        IFS=: read -r major minor < "/sys/block/$disk/dev" || exit 1
        disks="$disks${disks:+ || }dev == $((major << 20 | minor))"
    done

    echo "$disks" > "$at/events/block/block_bio_queue/filter" && echo 1 > "$at/events/block/block_bio_queue/enable" || exit 1

    # who asks ZFS for data it has to read from a disk, and who has ZFS change something, each for this pool only. ZFS keeps a pool's name
    # first in what it knows of the pool, and a dataset keeps its pool second: so it has been from ZFS 2.1 to 2.4. where the kernel or ZFS
    # will not have these two, the disks are still watched
    word=$(($(getconf LONG_BIT 2>/dev/null || echo 64) / 8))
    grep -q '^p:zfs_sleep/missed ' "$tracing/kprobe_events" || echo "p:zfs_sleep/missed zio_read pool=+0(\$arg2):string" >> "$tracing/kprobe_events"
    grep -q '^p:zfs_sleep/changed ' "$tracing/kprobe_events" || echo "p:zfs_sleep/changed dmu_tx_create pool=+0(+$word(\$arg1)):string" >> "$tracing/kprobe_events"

    for probe in missed changed; do
        [ -e "$at/events/zfs_sleep/$probe/enable" ] || continue
        echo "pool == \"$pool\"" > "$at/events/zfs_sleep/$probe/filter" && echo 1 > "$at/events/zfs_sleep/$probe/enable"
    done

    echo 1 > "$at/tracing_on"
) 2>/dev/null

# trace_clear <pool>: forgets what has been noted, so that what is kept is only what happened since the last look
trace_clear() ( echo > "$(trace_at "$1")/trace" ) 2>/dev/null

# trace_on <pool>: whether the pool is being traced
trace_on() { [ -e "$(trace_at "$1")/trace" ]; }

# trace_stop <pool>: the kernel stops noting, and the pool's buffer is given back
trace_stop() (
    at=$(trace_at "$1")
    [ -d "$at" ] || exit 0

    echo 0 > "$at/tracing_on"
    for event in block/block_bio_queue zfs_sleep/missed zfs_sleep/changed; do
        [ ! -e "$at/events/$event/enable" ] || echo 0 > "$at/events/$event/enable"
    done

    rmdir "$at"
) 2>/dev/null

# trace_end: everything this has set up in the kernel is taken away again
trace_end() (
    for at in "$tracing"/instances/zfs-sleep-*; do
        [ -d "$at" ] && trace_stop "${at##*/zfs-sleep-}"
    done

    for probe in missed changed; do
        ! grep -q "^p:zfs_sleep/$probe " "$tracing/kprobe_events" || echo "-:zfs_sleep/$probe" >> "$tracing/kprobe_events"
    done
) 2>/dev/null

# trace_said <pool>: who touched the pool since it was last cleared, the first of them first, each once: "smbd (pid 4121: /usr/sbin/smbd
# --foreground) asked for data that was not in memory; zfs (pid 9001) changed something". ZFS does its own reading and writing of the disks,
# so its own threads are left out, unless they are all there is to say. the kernel forgets the name of a program that is long gone
trace_said() (
    at=$(trace_at "$1")
    [ -r "$at/trace" ] || exit 0

    tab=$(printf '\t')
    said=
    grep -v '^#' "$at/trace" | awk '
        !match($0, /-[0-9]+ +\[[0-9]+\]/) { next }
        {
            name = substr($0, 1, RSTART - 1); sub(/^ +/, "", name)
            pid = substr($0, RSTART + 1); sub(/ .*/, "", pid)
            what = ""

            # a read or a write of a disk carries the name at its end as well
            if (name == "<...>" && match($0, /\[[^]]+\]$/)) name = substr($0, RSTART + 1, RLENGTH - 2)
            if (name == "<...>") name = "a program that has gone"
            if (name ~ /^(z_|zthr|txg_|dp_|arc_|spa_|l2arc|dbu_|zvol|mmp|vdev_)/) { if (own == "") own = name; next }
        }
        / missed: / { what = "asked for data that was not in memory" }
        / changed: / { what = "changed something" }
        match($0, / block_bio_queue: [0-9]+,[0-9]+ [A-Z]+ /) {
            how = substr($0, RSTART, RLENGTH); sub(/^.*[0-9] /, "", how)
            if (how ~ /^R/) what = "read a disk directly"
            if (how ~ /^W/) what = "wrote to a disk directly"
        }
        what == "" || (name, what) in seen { next }
        { seen[name, what]; if (++n <= 6) print pid "\t" name "\t" what }
        END { if (!n && own != "") print "-\t" own "\tread or wrote the disks, and the kernel did not say for whom" }' | {
        while IFS=$tab read -r pid name what; do
            if [ "$pid" = - ]; then
                printf "ZFS's own %s %s" "$name" "$what"
                continue
            fi

            # a program that is still running is named in full. the kernel gives a thread's own name, which for some says little
            full=$(tr '\0' ' ' < "/proc/$pid/cmdline" | cut -c1-80 | sed 's/ *$//')
            printf '%s%s (pid %s%s) %s' "$said" "$name" "$pid" "${full:+: $full}" "$what"
            said="; "
        done
    }
) 2>/dev/null
