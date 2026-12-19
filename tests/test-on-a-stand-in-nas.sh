#!/usr/bin/env bash
# Runs the image the way the compose file does, against a stand-in NAS: a container with made-up disks, pools and datasets, stand-ins for the
# commands the app runs on a real machine (zpool, hdparm, smartctl, sg_start), and plain files where the kernel keeps its tracing.
# No real disk is touched and no real kernel is traced.
# Usage: tests/test-on-a-stand-in-nas.sh <image>
set -uo pipefail

image=${1:?usage: tests/test-on-a-stand-in-nas.sh <image>}

here=$(cd "$(dirname "$0")" && pwd)
nas=zfs-sleep-pool-when-idle-test-nas
nas_image=${NAS_IMAGE:-mirror.gcr.io/library/debian:stable-slim}
failed=0
id=

ok() { echo "  ok    $1"; }
fail() { echo "  FAIL  $1"; failed=1; }
check() { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else fail "$1"; fi; }

nas() { docker exec "$nas" nas "$@"; }

# starts the image the way the compose file does, against the stand-in NAS. it watches tank, looks every second and sleeps a pool that has
# been idle for three, unless the arguments, which are passed to docker run, say otherwise
start() { id=$(docker run -d --privileged --pid "container:$nas" -e ZFS_KSTATS=/fake/kstat -e POOLS=tank -e CHECK_EVERY=1s -e SLEEP_AFTER=3s -e AWAKE_AT_LEAST=1s "$@" "$image"); }
logs() { if [ "$id" = service ]; then docker exec "$nas" cat /var/log/service.log 2>/dev/null; else docker logs "$id" 2>&1; fi; }
finish() { docker rm -f "$id" >/dev/null; }

# said <pattern> [times]: waits up to 20 s for a line to have been logged, that many times
# shellcheck disable=SC2329 # called through check
said() {
    for _ in $(seq 40); do
        [ "$(logs | grep -cE "$1")" -ge "${2:-1}" ] && return 0
        sleep 0.5
    done

    return 1
}

# the SATA disks that have been asked to sleep, in the order asked: "sda sdb"
stops() { docker exec "$nas" sh -c 'cat /var/log/hdparm.log 2>/dev/null' | tr '\n' ' ' | sed 's/ $//'; }

# how each SAS disk that has been asked to sleep was asked, a line a time
sas_stops() { docker exec "$nas" sh -c 'cat /var/log/sg_start.log 2>/dev/null'; }

# stopped <disks>: waits up to 20 s for just those disks to have been asked to sleep
# shellcheck disable=SC2329 # called through check
stopped() {
    for _ in $(seq 40); do
        [ "$(stops)" = "$1" ] && return 0
        sleep 0.5
    done

    return 1
}

# shellcheck disable=SC2329 # called through check
never_said() { ! logs | grep -qE "$1"; }

# a NAS with one pool, tank, of two spinning SATA disks and an SSD
tank() {
    nas reset
    nas disk sda spinning
    nas disk sdb spinning
    nas disk nvme0n1 ssd
    nas pool tank sda sdb nvme0n1
}

test_sleeps_and_wakes() {
    tank
    nas dataset tank 0 0 tank/media
    nas dataset tank 0 0 tank/apps
    start

    check "says which disks it watches, and leaves out the SSD" said ' tank: watching 2 spinning disks: sda sdb$'
    check "says when it puts the pool to sleep, and how long it was idle and awake" said ' tank: idle for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    check "asks each spinning disk to sleep, and not the SSD" test "$(stops)" = "sda sdb"

    sleep 3
    check "leaves a sleeping pool alone" test "$(stops)" = "sda sdb"

    nas next dataset tank 40 2 tank/media
    nas next dataset tank 0 1 tank/apps
    nas next io 12 0 sda sdb
    check "says when it wakes, after how long, what was read from which disks and which datasets were used, busiest first" said ' tank: woke after [0-9]+ s asleep: 12 reads and 0 writes on sda sdb\. datasets used: tank/media \(40 reads, 2 writes\), tank/apps \(0 reads, 1 write\)$'
    check "puts it to sleep again once it has been idle again" said ' put its 2 disks to sleep$' 2

    nas next io 3 0 sda
    check "a wake that no dataset was used for says so" said ' tank: woke after [0-9]+ s asleep: 3 reads and 0 writes on sda\. no dataset was read or written$'
    check "and only the disk that woke is put back to sleep" said ' put 1 of its 2 disks to sleep, the rest were asleep already$'

    nas wake sda
    check "says when a disk wakes with nothing read or written" said ' tank: woke after [0-9]+ s asleep with nothing read or written: sda$'
    check "and then puts only that disk back to sleep" said ' put 1 of its 2 disks to sleep, the rest were asleep already$' 2
    check "by then each disk has been asked no more than it had to be" test "$(stops)" = "sda sdb sda sdb sda sda"

    local began=$SECONDS
    docker stop "$id" >/dev/null
    check "stop: is heard at once" test $((SECONDS - began)) -lt 5
    check "stop: says the disks are left as they are" said ' stopping; the disks are left as they are$'
    check "stop: leaves the disks asleep" test "$(docker exec "$nas" cat /fake/state/sda /fake/state/sdb | tr '\n' ' ')" = "standby standby "

    finish
}

test_in_use() {
    tank
    nas dataset tank 0 0 "tank/tv shows"
    docker exec -d "$nas" sh -c 'for i in $(seq 14); do nas dataset tank 3 0 "tank/tv shows"; nas io 2 1 sda; sleep 0.5; done'
    start -e LOG_LEVEL=verbose

    sleep 6
    check "a pool that is read and written is not put to sleep" test -z "$(stops)"
    check "verbose: says what each look saw read and written, and the datasets used, with a space in a name kept" said ' tank: in use: [0-9]+ reads and [0-9]+ writes? on sda\. datasets used: tank/tv shows \([0-9]+ reads, 0 writes\)$'
    check "once it goes idle it is put to sleep" said ' put its 2 disks to sleep$'
    check "verbose: says how long it has been idle at each look" said ' tank: idle for [0-9]+ s of 3 s$'
    check "verbose: says how long it has been asleep at each look" said ' tank: asleep for [0-9]+ s$'

    finish
}

# the things that keep an idle pool awake
test_left_awake() {
    tank
    nas scrub tank
    start
    check "a scrub: says the pool is left awake" said ' tank: idle for [0-9]+ s, left awake as a scrub or a rebuild is running$'
    sleep 4
    check "a scrub: no disk is asked to sleep" test -z "$(stops)"
    check "a scrub: said once a wait, not once a look" test "$(logs | grep -c 'a scrub or a rebuild')" -le 3
    finish

    tank
    nas test sdb
    start
    check "a self-test: says the pool is left awake, and which disk" said ' tank: idle for [0-9]+ s, left awake as a SMART self-test is running on: sdb$'
    sleep 2
    check "a self-test: no disk is asked to sleep" test -z "$(stops)"
    finish

    tank
    start -e AWAKE_AT_LEAST=8s
    check "awake at least: the pool is put to sleep in the end" said ' put its 2 disks to sleep$'
    check "awake at least: and not before it has been awake that long" test "$(logs | sed -n -E 's/.* after ([0-9]+) s awake, put .*/\1/p')" -ge 8
    finish

    tank
    nas refuse sdb
    start
    check "a disk that refuses: says which, and what hdparm said" said ' tank: idle for [0-9]+ s, put 1 of its 2 disks to sleep, could not stop: sdb \(HDIO_DRIVE_CMD\(standby\) failed: Input/output error\)$'
    sleep 5
    check "a disk that refuses: is tried again once a wait, not once a look" test "$(stops | tr ' ' '\n' | grep -c sdb)" -le 3
    check "a disk that refuses: the other disk is asked once" test "$(stops | tr ' ' '\n' | grep -c sda)" = 1
    finish
}

test_which_pools() {
    tank
    nas disk sdc spinning
    nas disk sdd spinning
    nas pool other sdc sdd
    nas pool fast nvme0n1

    start -e POOLS="tank,fast nope"
    check "names the pools it was given" said ' pools: tank fast nope$'
    check "a pool with no spinning disks: says there is nothing to do" said ' fast: has no spinning disks, so there is nothing to do$'
    check "a pool that is not there: says so" said ' nope: no such pool$'
    check "the pool named is put to sleep" said ' tank: .* put its 2 disks to sleep$'
    sleep 3
    check "a pool that is not named is never touched" test "$(stops)" = "sda sdb"
    check "what stays true is said once" test "$(logs | grep -cE ' (fast: has no|nope: no such)')" = 2
    finish

    tank
    nas pool other sda sdb
    start -e POOLS=
    check "no pool named: says so, and which pools there are" said ' POOLS names no pool, so there is nothing to watch. the pools here are: other tank$'
    sleep 5
    check "no pool named: no disk is asked to sleep" test -z "$(stops)"
    finish

    tank
    start -e POOLS="../etc tank"
    check "a name that is not a pool's: says so and leaves it out" said ' POOLS: ../etc is not a pool.s name, leaving it out$'
    check "a name that is not a pool's: the others are still watched" said ' pools: tank$'
    finish
}

# a NAS with one pool, data, of a spinning SAS disk and a spinning SATA disk
data() {
    nas reset
    nas disk sde spinning SEAGATE
    nas disk sdf spinning
    nas pool data sde sdf
}

test_sas() {
    data
    start -e POOLS=data
    check "SAS, not asked for: says which disks, and that the pool is only watched" said ' data: only watching, as these are not SATA disks and STOP_SAS is not on: sde$'
    check "SAS, not asked for: says when it would have put the pool to sleep" said ' data: idle for [0-9]+ s after [0-9]+ s awake, would put its 2 disks to sleep$'
    nas next io 4 0 sde
    check "SAS, not asked for: says when it would have woken, with nothing said of datasets where ZFS counts none" said ' data: would have woken after [0-9]+ s asleep: 4 reads and 0 writes on sde$'
    check "SAS, not asked for: no disk is asked to sleep" test -z "$(stops)$(sas_stops)"
    finish

    data
    start -e POOLS=data -e STOP_SAS=true
    check "SAS: the start line says SAS disks are stopped too" said ' started: .*, SAS disks are stopped too$'
    check "SAS: the pool is put to sleep" said ' data: idle for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    check "SAS: the SAS disk is asked for standby, the kind it wakes from by itself" test "$(sas_stops)" = "--readonly --pc=3 /dev/sde"
    check "SAS: the kernel is first set to start that disk again" test "$(docker exec "$nas" cat /sys/block/sde/device/scsi_disk/0:0:0:0/allow_restart)" = 1
    check "SAS: the SATA disk is asked the SATA way" test "$(stops)" = "sdf"
    sleep 3
    check "SAS: a sleeping pool is left alone" test "$(sas_stops | grep -c '')" = 1

    nas wake sde
    check "SAS: says when the SAS disk wakes with nothing read or written" said ' data: woke after [0-9]+ s asleep with nothing read or written: sde$'
    check "SAS: and puts it back to sleep" said ' put 1 of its 2 disks to sleep, the rest were asleep already$'
    finish

    data
    nas test sde
    start -e POOLS=data -e STOP_SAS=true
    check "SAS, a self-test: says the pool is left awake, and which disk" said ' data: idle for [0-9]+ s, left awake as a SMART self-test is running on: sde$'
    check "SAS, a self-test: no disk is asked to sleep" test -z "$(stops)$(sas_stops)"
    finish

    data
    docker exec "$nas" rm /sys/block/sde/device/scsi_disk/0:0:0:0/allow_restart
    start -e POOLS=data -e STOP_SAS=true
    check "SAS, the kernel cannot be set: the disk is not stopped, and it says why" said ' data: idle for [0-9]+ s, put 1 of its 2 disks to sleep, could not stop: sde \(could not set the kernel to start it again\)$'
    check "SAS, the kernel cannot be set: the disk is not asked to sleep" test -z "$(sas_stops)"
    finish

    data
    docker exec "$nas" sh -c 'mkdir -p /aside && mv /usr/local/bin/sg_start /aside/'
    start -e POOLS=data -e STOP_SAS=true
    check "SAS, no sg_start: says so" said ' found no sg_start or no smartctl on this machine, so SAS disks are not stopped$'
    check "SAS, no sg_start: the pool is only watched" said ' data: only watching, as these are not SATA disks and STOP_SAS is not on: sde$'
    finish
    docker exec "$nas" mv /aside/sg_start /usr/local/bin/

    data
    start -e POOLS=data -e STOP_SAS=perhaps
    check "SAS, a setting that cannot be read: says so and stops none" said ' STOP_SAS perhaps is not true or false, so SAS disks are not stopped$'
    finish
}

test_watch_only() {
    tank
    nas dataset tank 0 0 tank/media
    start -e WATCH_ONLY=true

    check "watch only: says so at the start" said ' started: .*, watching only: no disk is stopped$'
    check "watch only: says when it would have put the pool to sleep" said ' tank: idle for [0-9]+ s after [0-9]+ s awake, would put its 2 disks to sleep$'

    nas next dataset tank 7 0 tank/media
    nas next io 5 2 sda
    check "watch only: says when it would have woken, what was read and written and which dataset was used" said ' tank: would have woken after [0-9]+ s asleep: 5 reads and 2 writes on sda\. datasets used: tank/media \(7 reads, 0 writes\)$'
    check "watch only: no disk is asked to sleep" test -z "$(stops)"

    finish
}

# which idle time a schedule gives a pool at a given day and time, where day 1 is monday. each case is: schedule | day | time | pool | what is
# expected, which is the seconds and then the rule that set them, or 1800, standing for SLEEP_AFTER, where no rule covers the pool and the moment
test_schedule_rules() {
    local cases answers n=0 schedule day time pool expect
    cases='mon-fri 18:00-23:00 60m|3|1900|tank|3600 mon-fri 18:00-23:00 60m
mon-fri 18:00-23:00 60m|3|1759|tank|1800
mon-fri 18:00-23:00 60m|3|2300|tank|1800
mon-fri 18:00-23:00 60m|6|1900|tank|1800
sat,sun 15m|7|0300|tank|900 sat,sun 15m
sat,sun 15m|1|0300|tank|1800
22:00-06:00 never|2|2330|tank|never 22:00-06:00 never
22:00-06:00 never|2|0559|tank|never 22:00-06:00 never
22:00-06:00 never|2|0600|tank|1800
fri 22:00-06:00 10m|5|2200|tank|600 fri 22:00-06:00 10m
fri 22:00-06:00 10m|6|0100|tank|600 fri 22:00-06:00 10m
fri 22:00-06:00 10m|5|0100|tank|1800
fri-mon 2h|7|1200|tank|7200 fri-mon 2h
fri-mon 2h|1|0000|tank|7200 fri-mon 2h
fri-mon 2h|2|1200|tank|1800
mon 9-17 45m; mon 20m|1|1000|tank|2700 mon 9-17 45m
mon 9-17 45m; mon 20m|1|1800|tank|1200 mon 20m
mon 9-17 45m; mon 20m|2|1000|tank|1800
Mon-Fri 08:00-18:00 90s|1|0800|tank|90 mon-fri 08:00-18:00 90s
00:00-24:00 5m|4|2359|tank|300 00:00-24:00 5m
08:30-09:05 120|4|0904|tank|120 08:30-09:05 120
backup: 10m|3|1200|backup|600 backup: 10m
backup: 10m|3|1200|tank|1800
backup: 10m; 2h|3|1200|backup|600 backup: 10m
backup: 10m; 2h|3|1200|tank|7200 2h
2h; backup: 10m|3|1200|backup|7200 2h
tank: sat,sun never; tank: 45m; backup: 22:00-06:00 5m|6|1200|tank|never tank: sat,sun never
tank: sat,sun never; tank: 45m; backup: 22:00-06:00 5m|1|1200|tank|2700 tank: 45m
tank: sat,sun never; tank: 45m; backup: 22:00-06:00 5m|1|2300|backup|300 backup: 22:00-06:00 5m
tank: sat,sun never; tank: 45m; backup: 22:00-06:00 5m|1|1200|backup|1800
Tank: Mon 10M|1|1200|Tank|600 Tank: mon 10m
Tank: Mon 10M|1|1200|tank|1800
my-pool.2: 18:00-23:00 1h|1|1800|my-pool.2|3600 my-pool.2: 18:00-23:00 1h
mon-fri 25:00-26:00 60m|1|1200|tank|not understood
mon-fri 18:00-18:00 60m|1|1200|tank|not understood
funday 30m|1|1200|tank|not understood
mon 30x|1|1200|tank|not understood
mon 0m|1|1200|tank|not understood
mon tue 30m|1|1200|tank|not understood
9-17 18-20 30m|1|1200|tank|not understood
mon, 30m|1|1200|tank|not understood
mon|1|1200|tank|not understood
tank:|1|1200|tank|not understood
: 30m|1|1200|tank|not understood
tank: backup: 30m|1|1200|tank|not understood
sat 10m; sun soon|6|1200|tank|not understood'

    # shellcheck disable=SC2016 # the script is for the shell in the image
    answers=$(cut -d'|' -f1-4 <<<"$cases" | docker run --rm -i --entrypoint sh "$image" -c '. /usr/local/share/schedule.sh; while IFS="|" read -r schedule day time pool; do if rules=$(read_schedule "$schedule" 2>/dev/null); then wait_at "$rules" 1800 "$day" "$time" "$pool"; else echo "not understood"; fi; done')

    while IFS='|' read -r schedule day time pool expect; do
        n=$((n + 1))
        check "\"$schedule\" for $pool on day $day at $time gives: $expect" test "$(sed -n "${n}p" <<<"$answers")" = "$expect"
    done <<<"$cases"
}

test_schedule_in_force() {
    local tomorrow

    tank
    start -e SLEEP_AFTER=never -e SLEEP_SCHEDULE=$'mon-fri 3s\nsat,sun 3s'
    check "a schedule: each rule is said at the start" said ' schedule: (mon-fri|sat,sun) 3s$' 2
    check "a schedule: the start line says a pool sleeps only when a rule says" said ' started: log level normal, a look every 1s, a pool sleeps only when a rule says, once awake for 1s, at most 12 times a day$'
    check "a schedule: says which rule is in force for the pool" said ' tank: in force now: (mon-fri|sat,sun) 3s$'
    check "a schedule: the pool sleeps after the time its rule gives" said ' put its 2 disks to sleep$'
    finish

    tank
    start -e SLEEP_SCHEDULE='mon-sun never'
    check "a rule of never: says it is in force" said ' tank: in force now: mon-sun never$'
    sleep 6
    check "a rule of never: no disk is asked to sleep" test -z "$(stops)"
    finish

    tank
    tomorrow=$(docker exec "$nas" date -d tomorrow +%a | tr '[:upper:]' '[:lower:]')
    start -e SLEEP_SCHEDULE="$tomorrow never"
    check "no rule for now: says SLEEP_AFTER is in force" said ' tank: in force now: SLEEP_AFTER 3s, as no rule covers this hour$'
    check "no rule for now: the pool sleeps after SLEEP_AFTER" said ' put its 2 disks to sleep$'
    finish

    tank
    start -e SLEEP_SCHEDULE='mon-fri 30x; sat 10m'
    check "a rule that cannot be read: says which" said ' SLEEP_SCHEDULE rule "mon-fri 30x" is not understood, so no pool is put to sleep until it is fixed$'
    check "a rule that cannot be read: the start line says nothing is put to sleep" said ' started: log level normal, a look every 1s, a pool is not put to sleep$'
    sleep 5
    check "a rule that cannot be read: no disk is asked to sleep" test -z "$(stops)"
    finish
}

# two pools, each with its own idle time
test_a_time_for_each_pool() {
    tank
    nas disk sdc spinning
    nas disk sdd spinning
    nas pool other sdc sdd

    start -e POOLS="tank other" -e SLEEP_AFTER=never -e SLEEP_SCHEDULE='other: 3s'
    check "a rule for one pool: is in force for that pool" said ' other: in force now: other: 3s$'
    check "a rule for one pool: and not for the other, which goes by SLEEP_AFTER" said ' tank: in force now: SLEEP_AFTER never, as no rule covers this hour$'
    check "a rule for one pool: that pool is put to sleep" said ' other: idle for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    sleep 3
    check "a rule for one pool: the other pool is not" test "$(stops)" = "sdc sdd"
    finish

    tank
    nas disk sdc spinning
    nas disk sdd spinning
    nas pool other sdc sdd

    start -e POOLS="tank other" -e SLEEP_SCHEDULE='other: 9s'
    check "two times: the pool with the short one sleeps first" said ' tank: idle for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    check "two times: by then the other is still awake" test "$(stops)" = "sda sdb"
    check "two times: the other sleeps when its own time is up" said ' other: idle for (9|[1-9][0-9]) s after [0-9]+ s awake, put its 2 disks to sleep$'
    finish

    tank
    start -e SLEEP_SCHEDULE='tnak: 3s'
    check "a rule for a pool that is not watched: says which" said ' SLEEP_SCHEDULE rule "tnak: 3s" is for a pool that POOLS does not name, so no pool is put to sleep until it is fixed$'
    sleep 5
    check "a rule for a pool that is not watched: no disk is asked to sleep" test -z "$(stops)"
    finish
}

test_settings() {
    tank
    start -e CHECK_EVERY=soon -e SLEEP_AFTER=0 -e AWAKE_AT_LEAST=long -e WATCH_ONLY=maybe
    check "a look time that cannot be read: says so and uses a minute" said ' CHECK_EVERY soon is not a length of time such as 90s, 30m or 2h, using 1m$'
    check "a time awake that cannot be read: says so and uses 30 minutes" said ' AWAKE_AT_LEAST long is not a length of time such as 90s, 30m or 2h, using 30m$'
    check "an idle time that cannot be read: says so and puts nothing to sleep" said ' SLEEP_AFTER 0 is not never or a length of time such as 90s, 30m or 2h, so no pool is put to sleep until it is fixed$'
    check "a watch only that cannot be read: says so and only watches" said ' WATCH_ONLY maybe is not true or false, so only watching$'
    finish
}

# a big pool whose disks were each read a different amount: the wake adds them up
test_a_big_pool() {
    nas reset
    for disk in sda sdb sdc sdd sde sdf; do nas disk $disk spinning; done
    nas pool tank sda sdb sdc sdd sde sdf
    start

    check "a big pool: is put to sleep" said ' put its 6 disks to sleep$'
    nas next io 10 1 sda
    nas next io 20 2 sdb
    nas next io 30 3 sdc
    nas next io 40 4 sdd
    nas next io 50 5 sde
    nas next io 60 6 sdf
    check "a big pool: disks read different amounts are added up" said ' tank: woke after [0-9]+ s asleep: 210 reads and 21 writes on all 6 disks$'

    check "a big pool: sleeps again" said ' put its 6 disks to sleep$' 2
    nas next io 10 0 sda
    nas next io 20 0 sdb
    nas next io 30 0 sdc
    nas next io 40 0 sdd
    check "a big pool: and when only some were read, they are named" said ' tank: woke after [0-9]+ s asleep: 100 reads and 0 writes on 4 of the 6 disks: sda sdb sdc sdd$'

    check "a big pool: sleeps a third time" said ' put 4 of its 6 disks to sleep, the rest were asleep already$'
    nas next io 12 0 sda sdb sdc sdd sde
    nas next io 3 1 sdf
    check "a big pool: a few different amounts are still said disk by disk" said ' tank: woke after [0-9]+ s asleep: 12 reads and 0 writes on sda sdb sdc sdd sde; 3 reads and 1 write on sdf$'
    finish
}

# a pool that something keeps waking is in the end left awake
test_stops_a_day() {
    tank
    start -e STOPS_A_DAY=2

    check "a day's stops: the pool is put to sleep" said ' put its 2 disks to sleep$'
    nas next io 1 0 sda sdb
    check "a day's stops: and again after a wake" said ' put its 2 disks to sleep$' 2
    nas next io 1 0 sda sdb
    check "a day's stops: a third time it is left awake, and says why" said ' tank: idle for [0-9]+ s, left awake as that would be more than the 2 stops a day STOPS_A_DAY allows$'
    sleep 5
    check "a day's stops: no disk is asked to sleep after that" test "$(stops)" = "sda sdb sda sdb"
    check "a day's stops: it is said once" test "$(logs | grep -c 'STOPS_A_DAY allows')" = 1
    finish

    tank
    start -e STOPS_A_DAY=lots
    check "a day's stops that cannot be read: says so and uses 12" said ' STOPS_A_DAY lots is not a number of one or more, using 12$'
    finish
}

# which programs touched a sleeping pool, from what the kernel noted
test_programs() {
    local at=/sys/kernel/tracing/instances/zfs-sleep-tank

    tank
    start -e TRACE_WAKES=true
    check "programs: the start line says they are looked for" said ' started: .*, the programs behind a wake are looked for$'
    check "programs: the pool is put to sleep" said ' put its 2 disks to sleep$'
    check "programs: the kernel is asked to note who reads or writes the pool's disks, and no others" test "$(docker exec "$nas" cat $at/events/block/block_bio_queue/filter $at/events/block/block_bio_queue/enable | tr '\n' ' ')" = "dev == 8388608 || dev == 8388624 1 "
    check "programs: and who asks ZFS for data that is not in memory" docker exec "$nas" grep -qxF "p:zfs_sleep/missed zio_read pool=+0(\$arg2):string" /sys/kernel/tracing/kprobe_events
    check "programs: and who has ZFS change something" docker exec "$nas" grep -qxF "p:zfs_sleep/changed dmu_tx_create pool=+0(+8(\$arg1)):string" /sys/kernel/tracing/kprobe_events
    check "programs: both for this pool only" test "$(docker exec "$nas" cat $at/events/zfs_sleep/missed/filter $at/events/zfs_sleep/changed/filter $at/events/zfs_sleep/missed/enable $at/events/zfs_sleep/changed/enable | tr '\n' ' ')" = 'pool == "tank" pool == "tank" 1 1 '
    check "programs: the first of a flood is kept, and the noting is on" test "$(docker exec "$nas" cat $at/options/overwrite $at/tracing_on | tr '\n' ' ')" = "0 1 "

    nas next trace tank login
    nas next io 12 0 sda sdb
    check "programs: the wake names them, first first and each once, with ZFS's own threads left out and a running one named in full" said ' tank: woke after [0-9]+ s asleep: 12 reads and 0 writes on sda sdb\. programs behind it, first first: asyncio_0 \(pid 4194998\) asked for data that was not in memory; \(udev-worker\) \(pid 1: sleep infinity\) read a disk directly; my-backup-2 \(pid 4194999\) changed something; blkid \(pid 4194997\) read a disk directly; a program that has gone \(pid 4194996\) changed something$'
    check "programs: once awake the kernel is no longer asked" test "$(docker exec "$nas" cat $at/tracing_on $at/events/block/block_bio_queue/enable $at/events/zfs_sleep/missed/enable | tr '\n' ' ')" = "0 0 0 "

    check "programs: it sleeps again" said ' put its 2 disks to sleep$' 2
    nas next trace tank zfs
    nas next io 3 0 sda sdb
    check "programs: only ZFS's own threads: says so" said " tank: woke after [0-9]+ s asleep: 3 reads and 0 writes on sda sdb\\. programs behind it, first first: ZFS's own z_rd_int_1 read or wrote the disks, and the kernel did not say for whom\$"

    check "programs: it sleeps again" said ' put its 2 disks to sleep$' 3
    nas next io 2 0 sda sdb
    check "programs: nothing noted: says so" said ' tank: woke after [0-9]+ s asleep: 2 reads and 0 writes on sda sdb\. no program was caught at it$'

    docker stop "$id" >/dev/null
    check "programs: stopping takes the kernel's probes away" test "$(docker exec "$nas" grep -c '^-:zfs_sleep/' /sys/kernel/tracing/kprobe_events)" = 2
    finish

    tank
    start -e TRACE_WAKES=true -e WATCH_ONLY=true
    check "programs, watch only: says when it would have put the pool to sleep" said ' would put its 2 disks to sleep$'
    nas next trace tank login
    nas next io 12 0 sda
    check "programs, watch only: says who would have woken it" said ' tank: would have woken after [0-9]+ s asleep: 12 reads and 0 writes on sda\. programs behind it, first first: asyncio_0 '
    finish

    tank
    docker exec "$nas" rm -rf $at
    start -e TRACE_WAKES=true
    check "programs, a kernel that will not trace: says so" said ' tank: cannot find the programs behind a wake, as this kernel will not trace$'
    check "programs, a kernel that will not trace: the pool is still put to sleep" said ' put its 2 disks to sleep$'
    nas next io 1 0 sda sdb
    check "programs, a kernel that will not trace: the wake says nothing of programs" said ' tank: woke after [0-9]+ s asleep: 1 read and 0 writes on sda sdb$'
    check "programs, a kernel that will not trace: it is said once" test "$(said ' put its 2 disks to sleep$' 2 && logs | grep -c 'will not trace')" = 1
    finish

    tank
    start
    check "programs, not asked for: the kernel is left alone" test "$(said ' put its 2 disks to sleep$' && docker exec "$nas" cat /sys/kernel/tracing/kprobe_events $at/events/block/block_bio_queue/enable | tr '\n' ' ')" = "0 "
    finish
}

# run straight on the machine, as the systemd service runs it, with no container to step out of
test_without_docker() {
    tank
    docker exec "$nas" rm -rf /usr/local/share/zfs-sleep-pool-when-idle /var/log/service.log
    docker exec "$nas" mkdir -p /usr/local/share/zfs-sleep-pool-when-idle
    for script in entrypoint.sh schedule.sh trace.sh zfs-sleep-pool-when-idle.sh; do docker cp -q "$here/../$script" "$nas:/usr/local/share/zfs-sleep-pool-when-idle/"; done

    # shellcheck disable=SC2016 # the script is for the shell in the stand-in NAS
    docker exec -d "$nas" sh -c 'echo $$ > /run/service.pid; POOLS=tank CHECK_EVERY=1s SLEEP_AFTER=3s AWAKE_AT_LEAST=1s TRACE_WAKES=true ZFS_KSTATS=/fake/kstat exec sh /usr/local/share/zfs-sleep-pool-when-idle/entrypoint.sh > /var/log/service.log 2>&1'
    id=service

    check "without docker: starts" said ' zfs-sleep-pool-when-idle dev \(unknown\) started: log level normal, a look every 1s, '
    check "without docker: watches the pool" said ' tank: watching 2 spinning disks: sda sdb$'
    check "without docker: puts it to sleep" said ' tank: idle for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    check "without docker: asks each disk to sleep" test "$(stops)" = "sda sdb"
    nas next trace tank login
    nas next io 12 0 sda sdb
    check "without docker: says when it wakes, and who was behind it" said ' tank: woke after [0-9]+ s asleep: 12 reads and 0 writes on sda sdb\. programs behind it, first first: asyncio_0 '

    # shellcheck disable=SC2016 # the script is for the shell in the stand-in NAS
    docker exec "$nas" sh -c 'kill -TERM "$(cat /run/service.pid)"'
    check "without docker: a stop is heard, and says the disks are left as they are" said ' stopping; the disks are left as they are$'
    check "without docker: a stop takes the kernel's probes away" test "$(docker exec "$nas" grep -c '^-:zfs_sleep/' /sys/kernel/tracing/kprobe_events)" = 2
    id=
}

# a machine without one of the commands the app runs on it
test_missing_commands() {
    tank
    docker exec "$nas" sh -c 'mkdir -p /aside && mv /usr/local/bin/hdparm /usr/local/bin/smartctl /aside/'
    start
    check "no hdparm: says so, and that it only watches" said ' found no hdparm on this machine, so no disk can be stopped: only watching$'
    check "no hdparm: the start line says no disk is stopped" said ' started: .*, watching only: no disk is stopped$'
    check "no hdparm: says when it would have put the pool to sleep" said ' would put its 2 disks to sleep$'
    check "no smartctl: says a self-test will not keep a pool awake" said ' found no smartctl on this machine, so a SMART self-test will not keep a pool awake$'
    finish
    docker exec "$nas" sh -c 'mv /aside/* /usr/local/bin/'

    tank
    docker exec "$nas" mv /usr/local/bin/zpool /aside/
    start
    check "no zpool: says no pool can be watched" said ' found no zpool on this machine, so no pool can be watched$'
    check "no zpool: says the pool is not there" said ' tank: no such pool$'
    finish
    docker exec "$nas" mv /aside/zpool /usr/local/bin/

    tank
    start
    check "all of them there: nothing is said to be missing" test "$(said ' pools: ' && logs | grep -c ' found no ')" = 0
    finish
}

# what is logged at each level. the pool is put to sleep whatever the level
test_logging() {
    tank
    nas zone Asia/Tokyo
    start
    check "normal: starts with its version and settings" grep -qE '^[^ ]+ zfs-sleep-pool-when-idle [^ ]+ \([^ ]+\) started: log level normal, a look every 1s, a pool sleeps once idle for 3s and awake for 1s, at most 12 times a day$' <<<"$(said ' pools: ' && logs | head -1)"
    check "normal: the pool is put to sleep" said ' put its 2 disks to sleep$'
    check "normal: every line carries the time, on the machine's clock" test "$(logs | grep -cvE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}\+0900 ')" = 0
    check "normal: a look that changes nothing is not logged" never_said ' tank: (idle for [0-9]+ s of|asleep for) '

    nas zone America/Vancouver
    nas next io 1 0 sda
    check "a change of the machine's time zone is followed without a restart" said '^[^ ]+-0[78]00 tank: woke after '
    finish
    nas zone Etc/UTC

    tank
    start -e LOG_LEVEL=quiet
    check "quiet: the pool is still put to sleep" stopped "sda sdb"
    check "quiet: the start is logged" grep -qE '^[^ ]+ zfs-sleep-pool-when-idle .* started: log level quiet' <<<"$(logs | head -1)"
    check "quiet: and nothing after it" test "$(logs | grep -c '')" = 2
    finish

    tank
    start -e LOG_LEVEL=silent
    check "silent: the pool is still put to sleep" stopped "sda sdb"
    check "silent: nothing is logged" test -z "$(logs)"
    finish

    tank
    start -e LOG_LEVEL=loud
    check "an unknown level: says so and logs as normal" said ' LOG_LEVEL loud is not normal, verbose, quiet or silent, using normal$'
    check "an unknown level: the pool is put to sleep and it is said" said ' put its 2 disks to sleep$'
    finish
}

cleanup() {
    [ -z "$id" ] || [ "$id" = service ] || docker rm -f "$id" >/dev/null 2>&1
    docker rm -f "$nas" >/dev/null 2>&1
}
trap cleanup EXIT

cleanup
docker run -d --name "$nas" --privileged "$nas_image" sleep infinity >/dev/null || exit 2
docker cp -q "$here/stand-in/." "$nas:/usr/local/bin/"

# made-up disks go where the kernel shows real ones, over the top of the ones this machine has, and plain files where its tracing is
docker exec "$nas" sh -c 'mount -t tmpfs tmpfs /sys/block && mount -t tmpfs tmpfs /sys/class/block && mount -t tmpfs tmpfs /sys/kernel/tracing' || exit 2

echo "an idle pool sleeps, and wakes"
test_sleeps_and_wakes

echo "a pool in use"
test_in_use

echo "what keeps an idle pool awake"
test_left_awake

echo "which pools"
test_which_pools

echo "SAS disks"
test_sas

echo "watch only"
test_watch_only

echo "what a schedule gives"
test_schedule_rules

echo "a schedule in force"
test_schedule_in_force

echo "a time for each pool"
test_a_time_for_each_pool

echo "a big pool"
test_a_big_pool

echo "the most stops in a day"
test_stops_a_day

echo "the programs behind a wake"
test_programs

echo "without docker"
test_without_docker

echo "settings that cannot be read"
test_settings

echo "a machine without one of the commands"
test_missing_commands

echo "what is logged"
test_logging

[ "$failed" = 0 ] && echo "all passed" || echo "FAILED"
exit "$failed"
