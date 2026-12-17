#!/bin/sh
# The settings that are lengths of time, and SLEEP_SCHEDULE: which idle time is in force for a pool on a given day at a given hour.
# entrypoint.sh reads this in. Each of these is called as $(...), so what it sets is gone when it returns.

# plain 08 -> 8, so the shell does not take it for octal
plain() {
    n=${1#"${1%%[!0]*}"}
    echo "${n:-0}"
}

# seconds_of 30m -> 1800. s, m or h, and a bare number is seconds. zero and anything else fail
seconds_of() {
    case "$1" in
        *h) n=${1%h} per=3600 ;;
        *m) n=${1%m} per=60 ;;
        *s) n=${1%s} per=1 ;;
        *) n=$1 per=1 ;;
    esac

    case "$n" in "" | *[!0-9]*) return 1 ;; esac

    n=$(($(plain "$n") * per))
    [ "$n" -gt 0 ] && echo "$n"
}

# idle_of 30m -> 1800, and never -> never
idle_of() {
    if [ "$1" = never ]; then echo never; else seconds_of "$1"; fi
}

# minutes_of 18:30 -> 1110, the minutes since midnight. 18 is 18:00, and 24:00 is the end of the day
minutes_of() {
    case "$1" in
        *:*) h=${1%%:*} m=${1#*:} ;;
        *) h=$1 m=0 ;;
    esac

    case "$h" in "" | *[!0-9]*) return 1 ;; esac
    case "$m" in "" | *[!0-9]*) return 1 ;; esac

    h=$(plain "$h") m=$(plain "$m")
    [ "$m" -le 59 ] && [ $((h * 60 + m)) -le 1440 ] && echo $((h * 60 + m))
}

day_of() {
    case "$1" in
        mon) echo 1 ;;
        tue) echo 2 ;;
        wed) echo 3 ;;
        thu) echo 4 ;;
        fri) echo 5 ;;
        sat) echo 6 ;;
        sun) echo 7 ;;
        *) return 1 ;;
    esac
}

# days_of mon-wed,sat -> 1236, the days named, where 1 is monday. a run of days may go over the weekend: fri-mon
days_of() {
    case "$1" in ,* | *, | *,,*) return 1 ;; esac

    days=
    for part in $(echo "$1" | tr ',' ' '); do
        first=$(day_of "${part%-*}") && last=$(day_of "${part#*-}") || return 1

        day=$first
        while [ "$day" != "$last" ]; do
            days="$days$day"
            day=$((day % 7 + 1))
        done
        days="$days$last"
    done

    echo "$days"
}

# rule_of "tank: mon-fri 18:00-23:00 60m" -> "tank 12345 1080 1380 3600 tank: mon-fri 18:00-23:00 60m": the pool, the days, from and to in
# minutes, the idle time in seconds, then the rule as written. the pool, the days and the hours may each be left out, and then mean every pool,
# every day and all day; a rule for every pool has - for its pool
rule_of() {
    set -f
    # shellcheck disable=SC2086 # one part of the rule per word
    set -- $1

    # a pool's name keeps its capitals, and the rest may be written in either
    pool=-
    case "${1:-}" in
        *:)
            pool=${1%:}
            shift
            ;;
    esac

    # shellcheck disable=SC2046 # one part of the rule per word
    set -- $(echo "$*" | tr '[:upper:]' '[:lower:]')
    set +f

    rule="$*"
    [ "$pool" = - ] || rule="$pool: $rule"

    days="" hours=""
    while [ $# -gt 1 ]; do
        case "$1" in
            [0-9]*-[0-9]*)
                [ -z "$hours" ] || return 1
                from=$(minutes_of "${1%-*}") && to=$(minutes_of "${1#*-}") && [ "$from" != "$to" ] || return 1
                hours="$from $to"
                ;;
            *)
                [ -z "$days" ] || return 1
                days=$(days_of "$1") || return 1
                ;;
        esac
        shift
    done

    [ $# = 1 ] && [ -n "$pool" ] && idle=$(idle_of "$1") || return 1
    echo "$pool ${days:-1234567} ${hours:-0 1440} $idle $rule"
}

# read_schedule "<SLEEP_SCHEDULE>" -> a line from rule_of for each rule, in the order written. rules are set apart by ; or a new line.
# it fails at the first rule it cannot read, and says which
read_schedule() {
    echo "$1" | tr ';' '\n' | while read -r rule; do
        [ -n "$rule" ] || continue

        if ! rule_of "$rule"; then
            echo "$rule" >&2
            exit 1
        fi
    done
}

# wait_at "<lines from read_schedule>" <SLEEP_AFTER in seconds> <day, where 1 is monday> <HHMM> <pool> -> the idle time in force for that pool
# then, followed by the rule that set it when one did. the first rule that covers the pool and the moment wins. hours that run past midnight
# belong to the day they started on: fri 22:00-06:00 ends on saturday morning
wait_at() {
    minute=$(($(plain "${4%??}") * 60 + $(plain "${4#??}")))
    yesterday=$((($3 + 5) % 7 + 1))

    found=$(echo "$1" | while read -r pool days from to idle rule; do
        [ -n "$pool" ] || continue
        [ "$pool" = - ] || [ "$pool" = "$5" ] || continue

        today=no started=no
        case "$days" in *"$3"*) today=yes ;; esac
        case "$days" in *"$yesterday"*) started=yes ;; esac

        if [ "$from" -lt "$to" ]; then
            [ "$today" = yes ] && [ "$minute" -ge "$from" ] && [ "$minute" -lt "$to" ] || continue
        else
            { [ "$today" = yes ] && [ "$minute" -ge "$from" ]; } || { [ "$started" = yes ] && [ "$minute" -lt "$to" ]; } || continue
        fi

        echo "$idle $rule"
        break
    done)

    echo "${found:-$2}"
}
