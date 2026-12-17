#!/bin/sh
# Runs zfs-sleep-pool-when-idle.sh on the NAS itself, outside this container, every CHECK_EVERY, and tells it how long a pool has to be quiet
# before it sleeps: SLEEP_AFTER, or what SLEEP_SCHEDULE says for the day and hour. LOG_LEVEL is normal (each sleep and each wake), verbose (every
# look as well), quiet (the startup lines only) or silent (nothing). Times are the NAS's own.
# shellcheck source=schedule.sh
. /usr/local/share/schedule.sh

level="${LOG_LEVEL:-normal}"

host() { nsenter -t 1 -m -u -i -n -- "$@"; }
stamp() { while IFS= read -r line; do echo "$(date +%Y-%m-%dT%H:%M:%S%z) $line"; done; }

# said at startup, at every level but silent
note() { [ "$level" = silent ] || echo "$1" | stamp; }

# said while running, at normal and verbose
tell() {
    case "$level" in
        normal | verbose) echo "$1" | stamp ;;
    esac
}

# stopping this wakes nothing, which is worth saying where someone will look
stop() {
    tell "stopping; the disks are left as they are"
    # shellcheck disable=SC2046 # one pid per word is what kill wants
    kill $(jobs -p) 2>/dev/null
    exit 0
}

trap stop TERM INT

# the NAS's time zone, so the schedule's hours and the times logged are the ones on its clock
host cat /etc/localtime > /tmp/localtime 2>/dev/null && [ -s /tmp/localtime ] && mv /tmp/localtime /etc/localtime

case "$level" in
    normal | verbose | quiet | silent) ;;
    *) echo "LOG_LEVEL $level is not normal, verbose, quiet or silent, using normal" | stamp; level=normal ;;
esac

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
if ! after=$(quiet_of "$after_as"); then
    note "SLEEP_AFTER $after_as is not never or a length of time such as 90s, 30m or 2h, so no pool is put to sleep until it is fixed"
    after=never after_as=never
fi

if ! schedule=$(read_schedule "${SLEEP_SCHEDULE:-}" 2>/tmp/rule); then
    note "SLEEP_SCHEDULE rule \"$(cat /tmp/rule)\" is not understood, so no pool is put to sleep until it is fixed"
    schedule="" after=never after_as=never
fi

case "${WATCH_ONLY:-false}" in
    true | yes | 1) watch=1 ;;
    false | no | 0) watch=0 ;;
    *) note "WATCH_ONLY $WATCH_ONLY is not true or false, so only watching"; watch=1 ;;
esac

# a name becomes a folder under /run on the NAS, so it may only be made of what a pool's name can be
pools=
for pool in $(echo "${POOLS:-}" | tr ',' ' '); do
    case "$pool" in
        *[!A-Za-z0-9_.:-]* | .*) note "POOLS: $pool is not a pool's name, leaving it out" ;;
        *) pools="$pools $pool" ;;
    esac
done
pools=${pools# }

settings="log level $level, a look every $every_as, a pool sleeps once quiet for $after_as and awake for $awake_as"
[ "$after" != never ] || settings="log level $level, a look every $every_as, a pool is not put to sleep"
[ "$watch" != 1 ] || settings="$settings, watching only: no disk is stopped"

note "zfs-sleep-pool-when-idle ${ZFS_SLEEP_VERSION:-dev} (${ZFS_SLEEP_COMMIT:-unknown}) started: $settings"

if [ -n "$schedule" ]; then
    echo "$schedule" | while read -r _ _ _ _ rule; do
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

verbose=0
[ "$level" != verbose ] || verbose=1

look() { host env POOLS="$pools" SLEEP_AFTER="$1" AWAKE_AT_LEAST="$awake" WATCH_ONLY="$watch" VERBOSE="$verbose" sh -c "$(cat /usr/local/share/zfs-sleep-pool-when-idle.sh)" 2>&1; }

# each step runs in the background and is waited for, so a stop is heard at once and not after the look or the sleep
was=
while true; do
    # shellcheck disable=SC2046 # the day and the time are two words
    now=$(wait_at "$schedule" "$after" $(date '+%u %H%M'))

    if [ -n "$schedule" ] && [ "$now" != "$was" ]; then
        was=$now

        case "$now" in
            *" "*) tell "in force now: ${now#* }" ;;
            *) tell "in force now: SLEEP_AFTER $after_as, as no rule covers this hour" ;;
        esac
    fi

    case "$level" in
        normal | verbose) look "${now%% *}" | stamp & ;;
        *) look "${now%% *}" > /dev/null & ;;
    esac
    wait $!

    sleep "$every" &
    wait $!
done
