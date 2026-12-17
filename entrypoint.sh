#!/bin/sh
# Runs zfs-sleep-pool-when-idle.sh on the machine itself every CHECK_EVERY, and tells it how long each pool has to be idle before it sleeps:
# SLEEP_AFTER, or what SLEEP_SCHEDULE says for the pool, the day and the hour. In a container it steps out to the machine for each look; run
# straight on the machine, as the systemd service does, it has no need to. LOG_LEVEL is normal (each sleep and each wake), verbose (every look
# as well), quiet (the startup lines only) or silent (nothing). Times are the machine's own.
here=$(dirname "$0")

# shellcheck source=schedule.sh
. "$here/schedule.sh"

level="${LOG_LEVEL:-normal}"
tmp=$(mktemp -d)
job=

# in a container, the machine's own files and commands are those of its first process
if [ "$(readlink /proc/1/ns/mnt)" = "$(readlink /proc/self/ns/mnt)" ]; then
    contained=0
    host() { "$@"; }
else
    contained=1
    host() { nsenter -t 1 -m -u -i -n -- "$@"; }
fi

# the machine's time zone, so the schedule's hours and the times logged are the ones on its clock. taken again at every look, so a change of
# zone on the machine is followed
clock() {
    [ "$contained" = 1 ] || return 0
    host cat /etc/localtime > "$tmp/localtime" 2>/dev/null && [ -s "$tmp/localtime" ] && mv "$tmp/localtime" /etc/localtime
}

stamp() { while IFS= read -r line; do echo "$(date +%Y-%m-%dT%H:%M:%S%z) $line"; done; }

# said at startup, at every level but silent
note() { [ "$level" = silent ] || echo "$1" | stamp; }

# said while running, at normal and verbose
tell() {
    case "$level" in
        normal | verbose) echo "$1" | stamp ;;
    esac
}

# what tracing has set up in the kernel is taken away, at the start in case an earlier run could not, and at the end
untrace() { [ "${trace:-0}" != 1 ] || host sh -c "$(cat "$here/trace.sh"); trace_end"; }

# stopping this wakes nothing, which is worth saying where someone will look
stop() {
    tell "stopping; the disks are left as they are"
    [ -z "$job" ] || kill "$job" 2>/dev/null
    untrace
    rm -rf "$tmp"
    exit 0
}

trap stop TERM INT

clock

case "$level" in
    normal | verbose | quiet | silent) ;;
    *) echo "LOG_LEVEL $level is not normal, verbose, quiet or silent, using normal" | stamp; level=normal ;;
esac

# true or false, as 1 or 0. anything else fails
yes_of() {
    case "$1" in
        true | yes | 1) echo 1 ;;
        false | no | 0) echo 0 ;;
        *) return 1 ;;
    esac
}

# a setting that cannot be read is said, and then the careful choice is made: a look every minute, the usual time awake, and no disk stopped
every_as="${CHECK_EVERY:-1m}"
if ! every=$(seconds_of "$every_as"); then
    note "CHECK_EVERY $every_as is not a length of time such as 90s, 30m or 2h, using 1m"
    every=60 every_as=1m
fi

awake_as="${AWAKE_AT_LEAST:-30m}"
if ! awake=$(seconds_of "$awake_as"); then
    note "AWAKE_AT_LEAST $awake_as is not a length of time such as 90s, 30m or 2h, using 30m"
    awake=1800 awake_as=30m
fi

after_as="${SLEEP_AFTER:-30m}"
if ! after=$(idle_of "$after_as"); then
    note "SLEEP_AFTER $after_as is not never or a length of time such as 90s, 30m or 2h, so no pool is put to sleep until it is fixed"
    after=never after_as=never
fi

most="${STOPS_A_DAY:-12}"
case "$most" in
    "" | *[!0-9]* | 0) note "STOPS_A_DAY $most is not a number of one or more, using 12"; most=12 ;;
esac

if ! schedule=$(read_schedule "${SLEEP_SCHEDULE:-}" 2>"$tmp/rule"); then
    note "SLEEP_SCHEDULE rule \"$(cat "$tmp/rule")\" is not understood, so no pool is put to sleep until it is fixed"
    schedule="" after=never after_as=never
fi

if ! watch=$(yes_of "${WATCH_ONLY:-false}"); then
    note "WATCH_ONLY $WATCH_ONLY is not true or false, so only watching"
    watch=1
fi

if ! sas=$(yes_of "${STOP_SAS:-false}"); then
    note "STOP_SAS $STOP_SAS is not true or false, so SAS disks are not stopped"
    sas=0
fi

if ! trace=$(yes_of "${TRACE_WAKES:-false}"); then
    note "TRACE_WAKES $TRACE_WAKES is not true or false, so the programs behind a wake are not looked for"
    trace=0
fi

# what a look runs on the machine itself. not every Linux has them all, and it is said once here and not at every look
has() { host sh -c "command -v $1" > /dev/null 2>&1; }

has zpool || note "found no zpool on this machine, so no pool can be watched"
has smartctl || note "found no smartctl on this machine, so a SMART self-test will not keep a pool awake"

if ! has hdparm; then
    note "found no hdparm on this machine, so no disk can be stopped: only watching"
    watch=1
fi

# a SAS disk is asked whether it is asleep through smartctl, so both are needed to stop one
if [ "$sas" = 1 ] && ! { has sg_start && has smartctl; }; then
    note "found no sg_start or no smartctl on this machine, so SAS disks are not stopped"
    sas=0
fi

# a name becomes a folder under /run on the machine, so it may only be made of what a pool's name can be
pools=
for pool in $(echo "${POOLS:-}" | tr ',' ' '); do
    case "$pool" in
        *[!A-Za-z0-9_.:-]* | .*) note "POOLS: $pool is not a pool's name, leaving it out" ;;
        *) pools="$pools $pool" ;;
    esac
done
pools=${pools# }

# a rule for a pool that is not watched is most likely a slip of the hand, and is treated as a rule that cannot be read
stray=$(echo "$schedule" | while read -r pool _ _ _ _ rule; do
    case " $pools - " in
        *" $pool "*) ;;
        *) echo "$rule"; break ;;
    esac
done)

if [ -n "$schedule" ] && [ -n "$stray" ]; then
    note "SLEEP_SCHEDULE rule \"$stray\" is for a pool that POOLS does not name, so no pool is put to sleep until it is fixed"
    schedule="" after=never after_as=never
fi

if [ "$after" != never ]; then
    settings="a pool sleeps once idle for $after_as and awake for $awake_as, at most $most times a day"
elif [ -n "$schedule" ]; then
    settings="a pool sleeps only when a rule says, once awake for $awake_as, at most $most times a day"
else
    settings="a pool is not put to sleep"
fi

[ "$sas" != 1 ] || settings="$settings, SAS disks are stopped too"
[ "$trace" != 1 ] || settings="$settings, the programs behind a wake are looked for"
[ "$watch" != 1 ] || settings="$settings, watching only: no disk is stopped"

note "zfs-sleep-pool-when-idle ${ZFS_SLEEP_VERSION:-dev} (${ZFS_SLEEP_COMMIT:-unknown}) started: log level $level, a look every $every_as, $settings"

if [ -n "$schedule" ]; then
    echo "$schedule" | while read -r _ _ _ _ _ rule; do
        note "schedule: $rule"
    done
fi

if [ -n "$pools" ]; then
    note "pools: $pools"
else
    # shellcheck disable=SC2046 # one pool per word
    note "POOLS names no pool, so there is nothing to watch. the pools here are:$(printf ' %s' $(host zpool list -H -o name 2>/dev/null))"
fi

# each start is a fresh one: what an earlier run saw is not carried over
host rm -rf /run/zfs-sleep-pool-when-idle
untrace
mkdir -p "$tmp/in-force"

verbose=0
[ "$level" != verbose ] || verbose=1

look() { host env POOLS="$1" SLEEP_AFTER="$2" AWAKE_AT_LEAST="$awake" STOPS_A_DAY="$most" WATCH_ONLY="$watch" STOP_SAS="$sas" TRACE_WAKES="$trace" VERBOSE="$verbose" ZFS_KSTATS="${ZFS_KSTATS:-}" sh -c "$(cat "$here/trace.sh" "$here/zfs-sleep-pool-when-idle.sh")" 2>&1; }

# one look at every pool, each with the idle time in force for it now. a change of rule is said when it happens
looks() {
    for pool in $pools; do
        # shellcheck disable=SC2046 # the day and the time are two words
        now=$(wait_at "$schedule" "$after" $(date '+%u %H%M') "$pool")

        if [ -n "$schedule" ] && [ "$now" != "$(cat "$tmp/in-force/$pool" 2>/dev/null)" ]; then
            echo "$now" > "$tmp/in-force/$pool"

            case "$now" in
                *" "*) echo "$pool: in force now: ${now#* }" ;;
                *) echo "$pool: in force now: SLEEP_AFTER $after_as, as no rule covers this hour" ;;
            esac
        fi

        look "$pool" "${now%% *}"
    done
}

# each step runs in the background and is waited for, so a stop is heard at once and not after the look or the sleep
while true; do
    clock

    case "$level" in
        normal | verbose) looks | stamp & ;;
        *) looks > /dev/null & ;;
    esac
    job=$!
    wait "$job"

    sleep "$every" &
    job=$!
    wait "$job"
done
