#!/usr/bin/env bash
# Runs the image the way the compose file does, against a stand-in NAS: a container with made-up disks and pools, and stand-ins for the three
# commands the app runs on a real one (zpool, hdparm, smartctl). No real disk is touched.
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
# been quiet for three, unless the arguments, which are passed to docker run, say otherwise
start() { id=$(docker run -d --privileged --pid "container:$nas" -e POOLS=tank -e CHECK_EVERY=1s -e SLEEP_AFTER=3s -e AWAKE_AT_LEAST=1s "$@" "$image"); }
logs() { docker logs "$id" 2>&1; }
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

# the disks that have been asked to sleep, in the order asked: "sda sdb"
stops() { docker exec "$nas" sh -c 'cat /var/log/hdparm.log 2>/dev/null' | tr '\n' ' ' | sed 's/ $//'; }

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
    start

    check "says which disks it watches, and leaves out the SSD" said ' tank: watching 2 spinning disks: sda sdb$'
    check "says when it puts the pool to sleep, and how long it was quiet and awake" said ' tank: quiet for [0-9]+ s after [0-9]+ s awake, put its 2 disks to sleep$'
    check "asks each spinning disk to sleep, and not the SSD" test "$(stops)" = "sda sdb"

    sleep 3
    check "leaves a sleeping pool alone" test "$(stops)" = "sda sdb"

    nas io 12 0 sda sdb
    check "says when it wakes, after how long, and what was read from which disks" said ' tank: woke after [0-9]+ s asleep: 12 reads and 0 writes on sda sdb$'
    check "puts it to sleep again once it has been quiet again" said ' put its 2 disks to sleep$' 2

    nas wake sda
    check "says when a disk wakes with nothing read or written" said ' tank: woke after [0-9]+ s asleep with nothing read or written: sda$'
    check "and then puts only that disk back to sleep" said ' put 1 of its 2 disks to sleep, the rest were asleep already$'
    check "by then each disk has been asked no more than it had to be" test "$(stops)" = "sda sdb sda sdb sda"

    local began=$SECONDS
    docker stop "$id" >/dev/null
    check "stop: is heard at once" test $((SECONDS - began)) -lt 5
    check "stop: says the disks are left as they are" said ' stopping; the disks are left as they are$'
    check "stop: leaves the disks asleep" test "$(docker exec "$nas" cat /fake/state/sda /fake/state/sdb | tr '\n' ' ')" = "standby standby "

    finish
}

test_in_use() {
    tank
    docker exec -d "$nas" sh -c 'for i in $(seq 14); do nas io 2 1 sda; sleep 0.5; done'
    start -e LOG_LEVEL=verbose

    sleep 6
    check "a pool that is read and written is not put to sleep" test -z "$(stops)"
    check "verbose: says what each look saw read and written" said ' tank: in use: [0-9]+ reads and [0-9]+ writes? on sda$'
    check "once it goes quiet it is put to sleep" said ' put its 2 disks to sleep$'
    check "verbose: says how long it has been quiet at each look" said ' tank: quiet for [0-9]+ s of 3 s$'
    check "verbose: says how long it has been asleep at each look" said ' tank: asleep for [0-9]+ s$'

    finish
}

# the things that keep a quiet pool awake
test_left_awake() {
    tank
    nas scrub tank
    start
    check "a scrub: says the pool is left awake" said ' tank: quiet for [0-9]+ s, left awake as a scrub or a rebuild is running$'
    sleep 4
    check "a scrub: no disk is asked to sleep" test -z "$(stops)"
    check "a scrub: said once a wait, not once a look" test "$(logs | grep -c 'a scrub or a rebuild')" -le 3
    finish

    tank
    nas test sdb
    start
    check "a self-test: says the pool is left awake, and which disk" said ' tank: quiet for [0-9]+ s, left awake as a SMART self-test is running on: sdb$'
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
    check "a disk that refuses: says which, and what hdparm said" said ' tank: quiet for [0-9]+ s, put 1 of its 2 disks to sleep, could not stop: sdb \(HDIO_DRIVE_CMD\(standby\) failed: Input/output error\)$'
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

# a pool with a disk that is not SATA is watched, and none of its disks is stopped
test_not_sata() {
    nas reset
    nas disk sde spinning SEAGATE
    nas disk sdf spinning
    nas pool data sde sdf

    start -e POOLS=data
    check "not SATA: says which disks, and that the pool is only watched" said ' data: only watching, as these are not SATA disks and this cannot stop them yet: sde$'
    check "not SATA: says when it would have put the pool to sleep" said ' data: quiet for [0-9]+ s after [0-9]+ s awake, would put its 2 disks to sleep$'
    sleep 2
    check "not SATA: no disk is asked to sleep" test -z "$(stops)"
    finish
}

test_watch_only() {
    tank
    start -e WATCH_ONLY=true

    check "watch only: says so at the start" said ' started: .*, watching only: no disk is stopped$'
    check "watch only: says when it would have put the pool to sleep" said ' tank: quiet for [0-9]+ s after [0-9]+ s awake, would put its 2 disks to sleep$'

    nas io 5 2 sda
    check "watch only: says when it would have woken, and what was read and written" said ' tank: would have woken after [0-9]+ s asleep: 5 reads and 2 writes on sda$'
    check "watch only: no disk is asked to sleep" test -z "$(stops)"

    finish
}

# which quiet time a schedule gives at a given day and time, where day 1 is monday. each case is: schedule | day | time | what is expected,
# which is the seconds and then the rule that set them, or 1800, standing for SLEEP_AFTER, where no rule covers the moment
test_schedule_rules() {
    local cases answers n=0 schedule day time expect
    cases='mon-fri 18:00-23:00 60m|3|1900|3600 mon-fri 18:00-23:00 60m
mon-fri 18:00-23:00 60m|3|1759|1800
mon-fri 18:00-23:00 60m|3|2300|1800
mon-fri 18:00-23:00 60m|6|1900|1800
sat,sun 15m|7|0300|900 sat,sun 15m
sat,sun 15m|1|0300|1800
22:00-06:00 never|2|2330|never 22:00-06:00 never
22:00-06:00 never|2|0559|never 22:00-06:00 never
22:00-06:00 never|2|0600|1800
fri 22:00-06:00 10m|5|2200|600 fri 22:00-06:00 10m
fri 22:00-06:00 10m|6|0100|600 fri 22:00-06:00 10m
fri 22:00-06:00 10m|5|0100|1800
fri-mon 2h|7|1200|7200 fri-mon 2h
fri-mon 2h|1|0000|7200 fri-mon 2h
fri-mon 2h|2|1200|1800
mon 9-17 45m; mon 20m|1|1000|2700 mon 9-17 45m
mon 9-17 45m; mon 20m|1|1800|1200 mon 20m
mon 9-17 45m; mon 20m|2|1000|1800
Mon-Fri 08:00-18:00 90s|1|0800|90 mon-fri 08:00-18:00 90s
00:00-24:00 5m|4|2359|300 00:00-24:00 5m
08:30-09:05 120|4|0904|120 08:30-09:05 120
mon-fri 25:00-26:00 60m|1|1200|not understood
mon-fri 18:00-18:00 60m|1|1200|not understood
funday 30m|1|1200|not understood
mon 30x|1|1200|not understood
mon 0m|1|1200|not understood
mon tue 30m|1|1200|not understood
9-17 18-20 30m|1|1200|not understood
mon, 30m|1|1200|not understood
mon|1|1200|not understood
sat 10m; sun soon|6|1200|not understood'

    # shellcheck disable=SC2016 # the script is for the shell in the image
    answers=$(cut -d'|' -f1-3 <<<"$cases" | docker run --rm -i --entrypoint sh "$image" -c '. /usr/local/share/schedule.sh; while IFS="|" read -r schedule day time; do if rules=$(read_schedule "$schedule" 2>/dev/null); then wait_at "$rules" 1800 "$day" "$time"; else echo "not understood"; fi; done')

    while IFS='|' read -r schedule day time expect; do
        n=$((n + 1))
        check "\"$schedule\" on day $day at $time gives: $expect" test "$(sed -n "${n}p" <<<"$answers")" = "$expect"
    done <<<"$cases"
}

test_schedule_in_force() {
    local tomorrow

    tank
    start -e SLEEP_AFTER=never -e SLEEP_SCHEDULE=$'mon-fri 3s\nsat,sun 3s'
    check "a schedule: each rule is said at the start" test "$(logs | grep -cE ' schedule: (mon-fri|sat,sun) 3s$')" = 2
    check "a schedule: says which rule is in force" said ' in force now: (mon-fri|sat,sun) 3s$'
    check "a schedule: the pool sleeps after the time its rule gives" said ' put its 2 disks to sleep$'
    finish

    tank
    start -e SLEEP_SCHEDULE='mon-sun never'
    check "a rule of never: says it is in force" said ' in force now: mon-sun never$'
    sleep 6
    check "a rule of never: no disk is asked to sleep" test -z "$(stops)"
    finish

    tank
    tomorrow=$(docker exec "$nas" date -d tomorrow +%a | tr '[:upper:]' '[:lower:]')
    start -e SLEEP_SCHEDULE="$tomorrow never"
    check "no rule for now: says SLEEP_AFTER is in force" said ' in force now: SLEEP_AFTER 3s, as no rule covers this hour$'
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

test_settings() {
    tank
    start -e CHECK_EVERY=soon -e SLEEP_AFTER=0 -e AWAKE_AT_LEAST=long -e WATCH_ONLY=maybe
    check "a look time that cannot be read: says so and uses a minute" said ' CHECK_EVERY soon is not a length of time such as 90s, 30m or 2h, using 1m$'
    check "a time awake that cannot be read: says so and uses 30 minutes" said ' AWAKE_AT_LEAST long is not a length of time such as 90s, 30m or 2h, using 30m$'
    check "a quiet time that cannot be read: says so and puts nothing to sleep" said ' SLEEP_AFTER 0 is not never or a length of time such as 90s, 30m or 2h, so no pool is put to sleep until it is fixed$'
    check "a watch only that cannot be read: says so and only watches" said ' WATCH_ONLY maybe is not true or false, so only watching$'
    finish
}

# what is logged at each level. the pool is put to sleep whatever the level
test_logging() {
    tank
    nas zone Asia/Tokyo
    start
    check "normal: starts with its version and settings" grep -qE '^[^ ]+ zfs-sleep-pool-when-idle [^ ]+ \([^ ]+\) started: log level normal, a look every 1s, a pool sleeps once quiet for 3s and awake for 1s$' <<<"$(said ' pools: ' && logs | head -1)"
    check "normal: the pool is put to sleep" said ' put its 2 disks to sleep$'
    check "normal: every line carries the time, on the NAS's clock" test "$(logs | grep -cvE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}\+0900 ')" = 0
    check "normal: a look that changes nothing is not logged" never_said ' tank: (quiet for [0-9]+ s of|asleep for) '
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
    [ -z "$id" ] || docker rm -f "$id" >/dev/null 2>&1
    docker rm -f "$nas" >/dev/null 2>&1
}
trap cleanup EXIT

cleanup
docker run -d --name "$nas" --privileged "$nas_image" sleep infinity >/dev/null || exit 2
docker cp -q "$here/stand-in/." "$nas:/usr/local/bin/"

# made-up disks go where the kernel shows real ones, over the top of the ones this machine has
docker exec "$nas" sh -c 'mount -t tmpfs tmpfs /sys/block && mount -t tmpfs tmpfs /sys/class/block' || exit 2

echo "a quiet pool sleeps, and wakes"
test_sleeps_and_wakes

echo "a pool in use"
test_in_use

echo "what keeps a quiet pool awake"
test_left_awake

echo "which pools"
test_which_pools

echo "a disk that is not SATA"
test_not_sata

echo "watch only"
test_watch_only

echo "what a schedule gives"
test_schedule_rules

echo "a schedule in force"
test_schedule_in_force

echo "settings that cannot be read"
test_settings

echo "what is logged"
test_logging

[ "$failed" = 0 ] && echo "all passed" || echo "FAILED"
exit "$failed"
