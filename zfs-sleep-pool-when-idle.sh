#!/bin/sh
# One look at each pool named in POOLS, on the NAS itself, as root. A pool whose spinning disks have all gone SLEEP_AFTER seconds with nothing read
# or written is put to sleep, all its disks together. What the last look saw is kept in /run.
# It says when a pool sleeps, when it wakes and which disks were read or written. VERBOSE=1 says what every look saw, and WATCH_ONLY=1 says what
# it would do and stops no disk.
set -u

state=/run/zfs-sleep-pool-when-idle
after="${SLEEP_AFTER:-1800}"
awake="${AWAKE_AT_LEAST:-1800}"
watch="${WATCH_ONLY:-0}"
verbose="${VERBOSE:-0}"
now=$(date +%s)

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

# how many reads and writes each disk has finished since the NAS started, a line a disk: "sda 1200 340". asking a disk how it is does not count
counts_of() {
    for disk in "$@"; do
        awk -v disk="$disk" '{ print disk, $1, $5 }' "/sys/block/$disk/stat"
    done
}

# what has been read and written since the counts kept in a file, given the counts now: "12 reads and 0 writes on sda sdb; 3 reads and 1 write on sdc"
moved() {
    awk 'NR == FNR { reads[$1] = $2; writes[$1] = $3; next }
        {
            r = $2 - reads[$1]; w = $3 - writes[$1]
            if (!r && !w) next
            what = r (r == 1 ? " read" : " reads") " and " w (w == 1 ? " write" : " writes")
            if (!(what in who)) order[++n] = what
            who[what] = who[what] " " $1
        }
        END { for (i = 1; i <= n; i++) printf "%s%s on%s", (i > 1 ? "; " : ""), order[i], who[order[i]] }' "$1" -
}

# asked in a way that does not wake it
asleep() { hdparm -C "/dev/$1" 2>/dev/null | grep -qE 'standby|sleeping'; }

# a disk that is asleep is not asked, and is not running one
testing() { smartctl -n standby -c "/dev/$1" 2>/dev/null | grep -q 'Self-test routine in progress'; }

# only a SATA disk is stopped: hdparm's command is the one known to let a disk wake by itself at the next read
sata() { grep -q '^ATA' "/sys/block/$1/device/vendor" 2>/dev/null; }

# says a thing about the pool that stays true from look to look once, and again only after it has stopped being true
once() {
    [ "$1" != "$(cat "$dir/said" 2>/dev/null)" ] || return 0

    echo "$1" > "$dir/said"
    rm -f "$dir/disks"
    echo "$pool: $1"
}

# a pool that is not to sleep yet waits the whole quiet time again, so a reason that lasts is said once a wait and not once a look
hold() {
    echo "$now" > "$dir/quiet-since"
    echo "$pool: quiet for $(span "$quiet"), $1"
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

    other=
    for disk in "$@"; do
        sata "$disk" || other="$other $disk"
    done

    # stopping nothing: asked to, or the pool has a disk this cannot stop and stopping the rest would only wear them
    pretend=$watch
    [ -z "$other" ] || pretend=1

    # the first look, or the pool's disks have changed: everything starts from now
    if [ "$disks" != "$(cat "$dir/disks" 2>/dev/null)" ]; then
        echo "$disks" > "$dir/disks"
        echo "$counts" > "$dir/counts"
        echo "$now" > "$dir/quiet-since"
        echo "$now" > "$dir/awake-since"
        rm -f "$dir/asleep-since" "$dir/said"

        echo "$pool: watching $# spinning disks: $disks"
        [ -z "$other" ] || echo "$pool: only watching, as these are not SATA disks and this cannot stop them yet:$other"
        return
    fi

    if [ "$counts" != "$(cat "$dir/counts")" ]; then
        what=$(echo "$counts" | moved "$dir/counts")
        echo "$counts" > "$dir/counts"
        echo "$now" > "$dir/quiet-since"

        if [ -e "$dir/asleep-since" ]; then
            if [ "$pretend" = 1 ]; then woke="would have woken"; else woke=woke; fi
            echo "$pool: $woke after $(span "$(since "$dir/asleep-since")") asleep: $what"

            rm -f "$dir/asleep-since"
            echo "$now" > "$dir/awake-since"
        elif [ "$verbose" = 1 ]; then
            echo "$pool: in use: $what"
        fi

        return
    fi

    quiet=$(since "$dir/quiet-since")

    if [ -e "$dir/asleep-since" ]; then
        up=
        if [ "$pretend" != 1 ]; then
            for disk in "$@"; do
                asleep "$disk" || up="$up $disk"
            done
        fi

        # a disk can be woken by a question that is not a read, and then waits the whole quiet time again like any other wake
        if [ -n "$up" ]; then
            echo "$pool: woke after $(span "$(since "$dir/asleep-since")") asleep with nothing read or written:$up"

            rm -f "$dir/asleep-since"
            echo "$now" > "$dir/quiet-since"
            echo "$now" > "$dir/awake-since"
        elif [ "$verbose" = 1 ]; then
            echo "$pool: asleep for $(span "$(since "$dir/asleep-since")")"
        fi

        return
    fi

    up_for=$(since "$dir/awake-since")

    if [ "$after" = never ]; then
        [ "$verbose" != 1 ] || echo "$pool: quiet for $(span "$quiet"), and not put to sleep at this hour"
        return
    fi

    if [ "$quiet" -lt "$after" ]; then
        [ "$verbose" != 1 ] || echo "$pool: quiet for $(span "$quiet") of $(span "$after")"
        return
    fi

    if [ "$up_for" -lt "$awake" ]; then
        [ "$verbose" != 1 ] || echo "$pool: quiet for $(span "$quiet"), awake for $(span "$up_for") of the $(span "$awake") it stays awake"
        return
    fi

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

    if [ "$pretend" = 1 ]; then
        echo "$now" > "$dir/asleep-since"
        echo "$pool: quiet for $(span "$quiet") after $(span "$up_for") awake, would put its $# disks to sleep"
        return
    fi

    slept=0
    refused=
    for disk in "$@"; do
        ! asleep "$disk" || continue

        if said=$(hdparm -y "/dev/$disk" 2>&1); then
            slept=$((slept + 1))
        else
            refused="$refused $disk ($(echo "$said" | tail -1 | sed 's/^ *//'))"
        fi
    done

    # the disks that did stop stay stopped, and the next try comes after the whole quiet time, not at the next look
    if [ -n "$refused" ]; then
        hold "put $slept of its $# disks to sleep, could not stop:$refused"
        return
    fi

    echo "$now" > "$dir/asleep-since"

    if [ "$slept" = $# ]; then
        did="put its $# disks to sleep"
    elif [ "$slept" = 0 ]; then
        did="its $# disks were asleep already"
    else
        did="put $slept of its $# disks to sleep, the rest were asleep already"
    fi

    echo "$pool: quiet for $(span "$quiet") after $(span "$up_for") awake, $did"
}

for pool in ${POOLS:-}; do
    look_at "$pool"
done
