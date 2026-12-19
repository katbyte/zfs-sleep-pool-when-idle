#!/bin/sh
# One look at each pool named in POOLS, on the machine itself, as root. A pool whose spinning disks have all gone SLEEP_AFTER seconds with nothing
# read or written is put to sleep, all its disks together. What the last look saw is kept in /run.
# It says when a pool sleeps, when it wakes, which disks were read or written and which datasets were used. VERBOSE=1 says what every look saw,
# WATCH_ONLY=1 says what it would do and stops no disk, STOP_SAS=1 lets it stop a disk that is not SATA, and TRACE_WAKES=1 has the kernel
# note which programs touch a sleeping pool, which needs trace.sh run in front of this.
set -u

state=/run/zfs-sleep-pool-when-idle
after="${SLEEP_AFTER:-1800}"
awake="${AWAKE_AT_LEAST:-1800}"
watch="${WATCH_ONLY:-0}"
verbose="${VERBOSE:-0}"
sas="${STOP_SAS:-0}"
trace="${TRACE_WAKES:-0}"
most="${STOPS_A_DAY:-12}"
now=$(date +%s)

# where ZFS keeps its counts for each dataset. the tests point this at made-up files, as nothing can be put under /proc
kstats="${ZFS_KSTATS:-/proc/spl/kstat/zfs}"

# span 5400 -> "1 h 30 m"
span() {
    if [ "$1" -lt 60 ]; then
        echo "$1 s"
    elif [ "$1" -lt 3600 ]; then
        echo "$(($1 / 60)) m"
    elif [ $(($1 % 3600 / 60)) = 0 ]; then
        echo "$(($1 / 3600)) h"
    else
        echo "$(($1 / 3600)) h $(($1 % 3600 / 60)) m"
    fi
}

# the seconds since the time kept in a file
since() { echo $((now - $(cat "$1"))); }

# the spinning disks in what zpool status says of a pool, by name: sda sdb. a partition is traced back to its disk, and an SSD is left out
disks_of() {
    echo "$1" | awk '$1 ~ "^/dev/" { sub("^/dev/", "", $1); print $1 }' | while read -r part; do
        [ -e "/sys/class/block/$part" ] || continue

        disk=$part
        [ ! -e "/sys/class/block/$part/partition" ] || disk=$(basename "$(dirname "$(readlink -f "/sys/class/block/$part")")")

        [ "$(cat "/sys/block/$disk/queue/rotational" 2>/dev/null)" != 1 ] || echo "$disk"
    done | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# how many reads and writes each disk has finished since the machine started, a line a disk: "sda 1200 340". asking a disk how it is does not count
counts_of() {
    for disk in "$@"; do
        awk -v disk="$disk" '{ print disk, $1, $5 }' "/sys/block/$disk/stat"
    done
}

# what has been read and written since the counts kept in a file, given the counts now: "12 reads and 0 writes on sda sdb; 3 reads and 1 write on sdc".
# disks with more than three different counts between them are added up, so a big pool's line stays short: "9000 reads and 40 writes on all 57
# disks", or "on 9 of the 57 disks: sda sdb ..."
moved() {
    awk 'function counted(r, w) { return r (r == 1 ? " read" : " reads") " and " w (w == 1 ? " write" : " writes") }
        NR == FNR { reads[$1] = $2; writes[$1] = $3; next }
        {
            all++
            r = $2 - reads[$1]; w = $3 - writes[$1]
            if (!r && !w) next

            used++; names = names " " $1; rs += r; ws += w
            what = counted(r, w)
            if (!(what in who)) order[++n] = what
            who[what] = who[what] " " $1
        }
        END {
            if (n > 3) { printf "%s on %s", counted(rs, ws), (used == all ? "all " all " disks" : used " of the " all " disks:" names); exit }
            for (i = 1; i <= n; i++) printf "%s%s on%s", (i > 1 ? "; " : ""), order[i], who[order[i]]
        }' "$1" -
}

# how often each dataset of a pool has been read and written since it was mounted, a line a dataset: "410 22 tank/media". these count what
# programs asked for, so a read that was answered from memory counts too
datasets_of() {
    set -- "$kstats/$1"/objset-*
    [ -e "$1" ] || return 0

    awk 'function out() { if (name != "") print reads + 0, writes + 0, name; name = ""; reads = 0; writes = 0 }
        FNR == 1 { out() }
        $1 == "dataset_name" { name = $0; sub(/^dataset_name +[0-9]+ +/, "", name) }
        $1 == "reads" { reads = $3 }
        $1 == "writes" { writes = $3 }
        END { out() }' "$@"
}

# the datasets used since the counts kept in a file, given the counts now, busiest first: "tank/media (40 reads, 2 writes), tank/apps (0 reads, 3 writes)"
used() {
    awk 'function name_of(  n) { n = $0; sub(/^[0-9]+ [0-9]+ /, "", n); return n }
        NR == FNR { reads[name_of()] = $1; writes[name_of()] = $2; next }
        {
            n = name_of(); r = $1 - reads[n]; w = $2 - writes[n]
            if (r < 0) r = $1
            if (w < 0) w = $2
            if (r + w > 0) print r + w, n " (" r (r == 1 ? " read" : " reads") ", " w (w == 1 ? " write" : " writes") ")"
        }' "$1" - | sort -rn | awk '{ sub(/^[0-9]+ /, "") }
        NR <= 8 { printf "%s%s", (NR > 1 ? ", " : ""), $0 }
        NR > 8 { more++ }
        END { if (more) printf " and %d more", more }'
}

# only a SATA disk is stopped unless STOP_SAS is on. the kernel gives every SATA disk's maker as ATA
sata() { grep -q '^ATA' "/sys/block/$1/device/vendor" 2>/dev/null; }

# asked in a way that does not wake it
asleep() {
    if sata "$1"; then
        hdparm -C "/dev/$1" 2>/dev/null | grep -qE 'standby|sleeping'
    else
        smartctl -d scsi -n standby -i "/dev/$1" 2>/dev/null | grep -qE 'Device is in .*(STANDBY|SLEEP)'
    fi
}

# a disk that is asleep is not asked, and is not running one
testing() {
    if sata "$1"; then
        smartctl -n standby -c "/dev/$1" 2>/dev/null | grep -q 'Self-test routine in progress'
    else
        smartctl -d scsi -n standby -l selftest "/dev/$1" 2>/dev/null | grep -q 'Self test in progress'
    fi
}

# tells a disk to sleep in the way that lets it wake by itself at the next read, and says what the command said.
# a SAS disk is first set so that the kernel starts it again should it turn out to need telling: a disk that stayed down would fail its reads
stop() {
    if sata "$1"; then
        hdparm -y "/dev/$1" 2>&1
        return
    fi

    restart=$(echo "/sys/block/$1/device/scsi_disk"/*/allow_restart)
    if ! { echo 1 > "$restart"; } 2>/dev/null; then
        echo "could not set the kernel to start it again"
        return 1
    fi

    sg_start --readonly --pc=3 "/dev/$1" 2>&1
}

# says a thing about the pool that stays true from look to look once, and again only after it has stopped being true
once() {
    [ "$1" != "$(cat "$dir/said" 2>/dev/null)" ] || return 0

    echo "$1" > "$dir/said"
    rm -f "$dir/disks"
    echo "$pool: $1"
}

# a pool that is not to sleep yet waits the whole idle time again, so a reason that lasts is said once a wait and not once a look
hold() {
    echo "$now" > "$dir/idle-since"
    echo "$pool: idle for $(span "$idle"), $1"
}

look_at() {
    pool=$1
    dir="$state/$pool"
    mkdir -p "$dir"

    if ! status=$(zpool status -LP "$pool" 2>/dev/null); then
        once "no such pool"
        return
    fi

    disks=$(disks_of "$status")

    if [ -z "$disks" ]; then
        once "has no spinning disks, so there is nothing to do"
        return
    fi

    # shellcheck disable=SC2086 # one disk per word
    set -- $disks
    counts=$(counts_of "$@")

    # which datasets were used since the last look, to go after what the disks did. nothing is said where ZFS keeps no such counts
    datasets=$(datasets_of "$pool")
    touched=
    if [ -s "$dir/datasets" ]; then
        touched=$(echo "$datasets" | used "$dir/datasets")
        if [ -n "$touched" ]; then touched=". datasets used: $touched"; else touched=". no dataset was read or written"; fi
    fi
    printf '%s' "$datasets" > "$dir/datasets"

    other=
    if [ "$sas" != 1 ]; then
        for disk in "$@"; do
            sata "$disk" || other="$other $disk"
        done
    fi

    # stopping nothing: asked to, or the pool has a disk this is not to stop and stopping the rest would only wear them
    pretend=$watch
    [ -z "$other" ] || pretend=1

    # the first look, or the pool's disks have changed: everything starts from now
    if [ "$disks" != "$(cat "$dir/disks" 2>/dev/null)" ]; then
        echo "$disks" > "$dir/disks"
        echo "$counts" > "$dir/counts"
        echo "$now" > "$dir/idle-since"
        echo "$now" > "$dir/awake-since"
        rm -f "$dir/asleep-since" "$dir/said"

        echo "$pool: watching $# spinning disks: $disks"
        [ -z "$other" ] || echo "$pool: only watching, as these are not SATA disks and STOP_SAS is not on:$other"
        return
    fi

    if [ "$counts" != "$(cat "$dir/counts")" ]; then
        what=$(echo "$counts" | moved "$dir/counts")
        echo "$counts" > "$dir/counts"
        echo "$now" > "$dir/idle-since"

        if [ -e "$dir/asleep-since" ]; then
            who=
            if [ "$trace" = 1 ] && trace_on "$pool"; then
                who=$(trace_said "$pool")
                if [ -n "$who" ]; then who=". programs behind it, first first: $who"; else who=". no program was caught at it"; fi
                trace_stop "$pool"
            fi

            if [ "$pretend" = 1 ]; then woke="would have woken"; else woke=woke; fi
            echo "$pool: $woke after $(span "$(since "$dir/asleep-since")") asleep: $what$touched$who"

            rm -f "$dir/asleep-since"
            echo "$now" > "$dir/awake-since"
        elif [ "$verbose" = 1 ]; then
            echo "$pool: in use: $what$touched"
        fi

        return
    fi

    idle=$(since "$dir/idle-since")

    if [ -e "$dir/asleep-since" ]; then
        up=
        if [ "$pretend" != 1 ]; then
            for disk in "$@"; do
                asleep "$disk" || up="$up $disk"
            done
        fi

        # a disk can be woken by a question that is not a read, and then waits the whole idle time again like any other wake
        if [ -n "$up" ]; then
            echo "$pool: woke after $(span "$(since "$dir/asleep-since")") asleep with nothing read or written:$up"

            [ "$trace" != 1 ] || trace_stop "$pool"
            rm -f "$dir/asleep-since"
            echo "$now" > "$dir/idle-since"
            echo "$now" > "$dir/awake-since"
        else
            # what is kept of who touched the pool is only what happened since this look, as it is for the disks and the datasets
            [ "$trace" != 1 ] || trace_clear "$pool"
            [ "$verbose" != 1 ] || echo "$pool: asleep for $(span "$(since "$dir/asleep-since")")"
        fi

        return
    fi

    up_for=$(since "$dir/awake-since")

    if [ "$after" = never ]; then
        [ "$verbose" != 1 ] || echo "$pool: idle for $(span "$idle"), and not put to sleep at this hour"
        return
    fi

    if [ "$idle" -lt "$after" ]; then
        [ "$verbose" != 1 ] || echo "$pool: idle for $(span "$idle") of $(span "$after")"
        return
    fi

    if [ "$up_for" -lt "$awake" ]; then
        [ "$verbose" != 1 ] || echo "$pool: idle for $(span "$idle"), awake for $(span "$up_for") of the $(span "$awake") it stays awake"
        return
    fi

    # stopping and starting is what wears a disk, so a pool that something keeps waking is in the end left awake
    recent=$(awk -v from=$((now - 86400)) '$1 > from' "$dir/stops" 2>/dev/null)

    if [ "$(printf '%s' "$recent" | grep -c '')" -ge "$most" ]; then
        if [ ! -e "$dir/capped" ]; then
            touch "$dir/capped"
            echo "$pool: idle for $(span "$idle"), left awake as that would be more than the $most stops a day STOPS_A_DAY allows"
        elif [ "$verbose" = 1 ]; then
            echo "$pool: idle for $(span "$idle"), and at its $most stops a day"
        fi

        return
    fi

    rm -f "$dir/capped"

    if echo "$status" | grep -qE '^ *scan: (scrub|resilver) in progress'; then
        hold "left awake as a scrub or a rebuild is running"
        return
    fi

    tested=
    for disk in "$@"; do
        ! testing "$disk" || tested="$tested $disk"
    done

    if [ -n "$tested" ]; then
        hold "left awake as a SMART self-test is running on:$tested"
        return
    fi

    # from here the kernel notes who touches the pool, so that its wake can say who it was. said once where the kernel will not
    if [ "$trace" = 1 ] && ! trace_start "$pool" "$@" && [ ! -e "$dir/untraced" ]; then
        touch "$dir/untraced"
        echo "$pool: cannot find the programs behind a wake, as this kernel will not trace"
    fi

    if [ "$pretend" = 1 ]; then
        echo "$now" > "$dir/asleep-since"
        printf '%s\n' "$recent" "$now" | grep . > "$dir/stops"
        echo "$pool: idle for $(span "$idle") after $(span "$up_for") awake, would put its $# disks to sleep"
        return
    fi

    slept=0
    refused=
    for disk in "$@"; do
        ! asleep "$disk" || continue

        if said=$(stop "$disk"); then
            slept=$((slept + 1))
        else
            refused="$refused $disk ($(echo "$said" | tail -1 | sed 's/^ *//'))"
        fi
    done

    # the disks that did stop stay stopped, and the next try comes after the whole idle time, not at the next look
    if [ -n "$refused" ]; then
        [ "$trace" != 1 ] || trace_stop "$pool"
        hold "put $slept of its $# disks to sleep, could not stop:$refused"
        return
    fi

    echo "$now" > "$dir/asleep-since"
    [ "$slept" = 0 ] || printf '%s\n' "$recent" "$now" | grep . > "$dir/stops"

    if [ "$slept" = $# ]; then
        did="put its $# disks to sleep"
    elif [ "$slept" = 0 ]; then
        did="its $# disks were asleep already"
    else
        did="put $slept of its $# disks to sleep, the rest were asleep already"
    fi

    echo "$pool: idle for $(span "$idle") after $(span "$up_for") awake, $did"
}

for pool in ${POOLS:-}; do
    look_at "$pool"
done
