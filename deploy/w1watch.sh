#!/usr/bin/env bash
# Watch the Pi's 1-Wire buses for a fault, and save everything about it the
# moment it happens (issue #18). It runs on the Pi as the w1watch service
# (see deploy/w1watch-setup.sh). Read-only: it reads sysfs, the pins' levels,
# the journal and /healthz, and writes only under W1WATCH_DIR.
#
# Usage: w1watch.sh [--check | --snapshot REASON]
#   (none)             watch until stopped
#   --check            show what it can see, change nothing; exit 1 if it
#                      can't do its job
#   --snapshot REASON  save a snapshot now (say, during a fault, before
#                      anything is tried to clear it); REASON is a plain word
#
# What it watches:
#   - each bus's data pin (pinctrl get, which doesn't take the pin from the
#     kernel), once a second. A working bus is low only for microseconds at
#     a time, so a pin low for W1WATCH_LOW_SAMPLES samples in a row is "held
#     low". Single low samples are counted for the heartbeat. (Once a second
#     costs about 2 % of a Pi Zero's CPU; a stuck bus stays stuck for hours,
#     and the kernel log has the exact second.)
#   - each bus master's list of devices, every W1WATCH_POLL_EVERY samples.
#     A probe leaving, or a ghost (non-28-) device appearing, is an event.
#   - the kernel log, for 1-Wire and under-voltage messages. If the follower
#     (journalctl -f) stops, that's an event with journalctl's reason; it's
#     retried every W1WATCH_FOLLOW_RETRY_S, and "running again" is logged
#     once a retry has held for W1WATCH_FOLLOW_OK_S.
# Each event goes to stdout (the journal) and W1WATCH_DIR/events.log. A held
# pin, a bus losing probes or a kernel message also saves a snapshot,
# snap-<time>-<reason>/: the 1-Wire tree in the layout of
# internal/onewire/testdata/sysfs, pin samples, the supply, the kernel and
# tanktemp logs, /healthz, and the system and Wi-Fi state. At most one
# snapshot per reason every W1WATCH_COOLDOWN_S; the newest W1WATCH_KEEP are
# kept. A heartbeat line every W1WATCH_HEARTBEAT_EVERY samples shows it was
# running, and whether the kernel log is followed.
#
# Settings (environment; the defaults are for the Pi):
#   W1WATCH_DIR=/var/lib/w1watch  W1WATCH_W1=/sys/bus/w1/devices
#   W1WATCH_PINS="4 17"           W1WATCH_VOLT=/sys/class/hwmon
#   W1WATCH_SAMPLE_S=1            W1WATCH_LOW_SAMPLES=3 (3 s)
#   W1WATCH_POLL_EVERY=5 (5 s)    W1WATCH_HEARTBEAT_EVERY=3600 (about 1 h)
#   W1WATCH_COOLDOWN_S=600        W1WATCH_KEEP=50
#   W1WATCH_SNAP_PIN_SAMPLES=20   W1WATCH_SNAP_PIN_GAP_S=0.1
#   W1WATCH_KERNEL_WAIT_S=2 (let the kernel's lines land before a snapshot)
#   W1WATCH_FOLLOW_RETRY_S=60     W1WATCH_FOLLOW_OK_S=30
#   W1WATCH_HEALTHZ=http://127.0.0.1/healthz
#   W1WATCH_MAX_SAMPLES=0 (tests: stop after this many; 0 = never)
set -euo pipefail

DIR="${W1WATCH_DIR:-/var/lib/w1watch}"
W1="${W1WATCH_W1:-/sys/bus/w1/devices}"
read -r -a PINS <<<"${W1WATCH_PINS:-4 17}"
VOLT="${W1WATCH_VOLT:-/sys/class/hwmon}"
SAMPLE_S="${W1WATCH_SAMPLE_S:-1}"
LOW_SAMPLES="${W1WATCH_LOW_SAMPLES:-3}"
POLL_EVERY="${W1WATCH_POLL_EVERY:-5}"
HEARTBEAT_EVERY="${W1WATCH_HEARTBEAT_EVERY:-3600}"
COOLDOWN_S="${W1WATCH_COOLDOWN_S:-600}"
KEEP="${W1WATCH_KEEP:-50}"
SNAP_PIN_SAMPLES="${W1WATCH_SNAP_PIN_SAMPLES:-20}"
SNAP_PIN_GAP_S="${W1WATCH_SNAP_PIN_GAP_S:-0.1}"
KERNEL_WAIT_S="${W1WATCH_KERNEL_WAIT_S:-2}"
FOLLOW_RETRY_S="${W1WATCH_FOLLOW_RETRY_S:-60}"
FOLLOW_OK_S="${W1WATCH_FOLLOW_OK_S:-30}"
HEALTHZ="${W1WATCH_HEALTHZ:-http://127.0.0.1/healthz}"
MAX_SAMPLES="${W1WATCH_MAX_SAMPLES:-0}"
# Kernel lines worth an event: the 1-Wire core and drivers, and the supply.
KPAT='w1_|w1-gpio|1-wire|one wire|[Uu]ndervoltage|[Vv]oltage normalised'

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "w1watch.sh: $*" >&2; exit 2; }

MODE=watch REASON=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) MODE=check ;;
        --snapshot)
            [ $# -ge 2 ] || die "--snapshot needs a reason"
            [[ "$2" =~ ^[A-Za-z0-9_-]+$ ]] || die "the reason must be a plain word (letters, digits, - and _)"
            MODE=snapshot REASON=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option $1 (try --help)" ;;
    esac
    shift
done

now() { local t; t=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ); [[ "$t" == *N* ]] && t=$(date -u +%Y-%m-%dT%H:%M:%SZ); echo "$t"; }
event() { local l; l="$(now) $*"; echo "$l"; echo "$l" >>"$DIR/events.log"; }
with_timeout() { if command -v timeout >/dev/null; then timeout "$@"; else shift; "$@"; fi; }

# The watch loop runs every second, and on a Pi Zero each process it starts
# costs about 20 ms of CPU, so the per-sample work below uses bash built-ins
# and sets variables instead of printing into $(...). pinctrl is the only
# process a sample starts.

masters() { local m; for m in "$W1"/w1_bus_master*; do [ -d "$m" ] && echo "${m##*/}"; done; return 0; }
# A bus's device list: BUS_PROBES (its 28- ROMs, one per line, in the
# kernel's order), BUS_GHOSTS (anything else, such as family 00) and
# BUS_STATE ("5 probes", "0 probes, 2 ghosts").
scan_bus() {
    local l n=0
    BUS_PROBES="" BUS_GHOSTS=0
    if [ -r "$W1/$1/w1_master_slaves" ]; then
        while IFS= read -r l; do
            case "$l" in
                28-*) BUS_PROBES+="${BUS_PROBES:+$'\n'}$l"; n=$((n + 1)) ;;
                "" | "not found"*) ;;
                *) BUS_GHOSTS=$((BUS_GHOSTS + 1)) ;;
            esac
        done <"$W1/$1/w1_master_slaves"
    fi
    BUS_STATE="$n probes"
    [ "$BUS_GHOSTS" -eq 0 ] || BUS_STATE+=", $BUS_GHOSTS ghosts"
}
bus_state() { scan_bus "$1"; echo "$BUS_STATE"; }
buses_summary() { local m s=""; for m in $(masters); do scan_bus "$m"; s+="${s:+, }$m $BUS_STATE"; done; echo "${s:-no buses}"; }

# PINS_NOW="4=hi 17=lo" for the watched pins; on failure, PIN_ERR and
# non-zero.
sample_pins() {
    local out pin level _
    PINS_NOW=""
    out=$(IFS=,; exec pinctrl get "${PINS[*]}" 2>&1) || { PIN_ERR=$out; return 1; }
    while read -r pin _ _ _ level _; do PINS_NOW+="${PINS_NOW:+ }${pin%:}=$level"; done <<<"$out"
}
read_pins() { if sample_pins; then echo "$PINS_NOW"; else echo "$PIN_ERR"; return 1; fi; }
pins_text() { local kv s=""; for kv in $1; do s+="${s:+, }GPIO${kv%=*} ${kv#*=}"; done; echo "$s"; }

volt_alarm() {
    local h
    for h in "$VOLT"/hwmon*; do
        if [ "$(cat "$h/name" 2>/dev/null)" = rpi_volt ]; then cat "$h/in0_lcrit_alarm" 2>/dev/null || echo "unreadable"; return; fi
    done
    echo "none"
}

snapshot() { # REASON
    local s
    local base n=1
    base="$DIR/snap-$(now | tr -d ':-')-$1" s=$base
    while [ -e "$s" ]; do n=$((n + 1)); s="$base-$n"; done # two in the same instant
    mkdir -p "$s/sysfs"
    {
        echo "reason: $1"
        echo "time: $(now)"
    } >"$s/README.txt"
    # The pins first: they're the quickest to change.
    local i
    for ((i = 0; i < SNAP_PIN_SAMPLES; i++)); do
        echo "$(now) $(read_pins 2>&1 || true)" | sed 's/\([0-9]*\)=/GPIO\1=/g' >>"$s/pins.txt"
        sleep "$SNAP_PIN_GAP_S"
    done
    # The 1-Wire tree, shaped like a test fixture. Reading w1_slave starts a
    # conversion, as tanktemp's reads do; nothing is written.
    local m d f
    for m in $(masters); do
        mkdir -p "$s/sysfs/$m"
        for f in w1_master_slaves w1_master_slave_count w1_master_search w1_master_pullup w1_master_timeout_us; do
            [ ! -r "$W1/$m/$f" ] || cat "$W1/$m/$f" >"$s/sysfs/$m/$f" 2>&1 || true
        done
    done
    ls -la "$W1"/ >"$s/sysfs-ls.txt" 2>&1 || true
    for d in "$W1"/28-*; do
        [ -d "$d" ] || continue
        mkdir -p "$s/sysfs/${d##*/}"
        for f in w1_slave ext_power resolution; do
            [ ! -r "$d/$f" ] || with_timeout 3 cat "$d/$f" >"$s/sysfs/${d##*/}/$f" 2>&1 || true
        done
    done
    {
        echo "under-voltage alarm: $(volt_alarm)"
        vcgencmd get_throttled 2>&1 || true
    } >"$s/supply.txt"
    journalctl -k --since "-15min" -o short-iso-precise --no-pager >"$s/kernel.txt" 2>&1 || true
    journalctl -u tanktemp --since "-15min" -o short-iso-precise --no-pager >"$s/tanktemp.txt" 2>&1 || true
    curl -s -m 3 "$HEALTHZ" >"$s/healthz.json" 2>&1 || true
    {
        echo "== uptime"; cat /proc/uptime 2>/dev/null || uptime
        echo "== load"; cat /proc/loadavg 2>/dev/null || true
        echo "== cpu temp"; cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || true
        echo "== wlan0"; nmcli -t dev show wlan0 2>&1 || true
    } >"$s/system.txt"
    # Keep the newest KEEP.
    local old
    old=$(find "$DIR" -maxdepth 1 -name 'snap-*' -type d | sort | awk -v k="$KEEP" '{ a[NR] = $0 } END { for (i = 1; i <= NR - k; i++) print a[i] }')
    [ -z "$old" ] || while IFS= read -r d; do rm -rf -- "$d"; done <<<"$old"
    event "snapshot $1: $s"
}

declare -A LAST_SNAP=()
maybe_snapshot() { # REASON: at most one per reason per COOLDOWN_S
    local r=$1 last=${LAST_SNAP[$1]:-}
    if [ -n "$last" ] && [ $((SECONDS - last)) -lt "$COOLDOWN_S" ]; then
        event "no snapshot for $r: one was taken $((SECONDS - last)) s ago"
        return
    fi
    LAST_SNAP[$r]=$SECONDS
    snapshot "$r"
}

check() {
    local ok=0 m p
    if [ -z "$(masters)" ]; then echo "no 1-Wire bus masters in $W1"; ok=1; fi
    for m in $(masters); do echo "$m: $(bus_state "$m")"; done
    if p=$(read_pins); then echo "pins: $(pins_text "$p")"; else echo "pinctrl failed: $p"; ok=1; fi
    echo "under-voltage alarm: $(volt_alarm)"
    if journalctl -k -n 1 --no-pager >/dev/null 2>&1; then echo "kernel log: readable"; else echo "kernel log: not readable"; ok=1; fi
    if [ -d "$DIR" ] && [ -w "$DIR" ]; then echo "writes to $DIR"; else echo "can't write to $DIR"; ok=1; fi
    return "$ok"
}

case "$MODE" in
    check) check; exit $? ;;
    snapshot) [ -w "$DIR" ] || { echo "w1watch.sh: can't write to $DIR" >&2; exit 1; }; snapshot "$REASON"; exit 0 ;;
esac

[ -w "$DIR" ] || { echo "w1watch.sh: can't write to $DIR" >&2; exit 1; }
TRIGGER="$DIR/.kernel-trigger" FOLLOW_ERR="$DIR/.kernel-follower-err"
rm -f "$TRIGGER"

# The kernel follower, in the background: each matching line is an event
# and asks the main loop for a snapshot. journalctl's complaints go to
# FOLLOW_ERR, for the event if it stops.
start_follower() {
    (
        journalctl -k -f -n 0 -o short-iso-precise --no-pager 2>"$FOLLOW_ERR" | while IFS= read -r l; do
            if [[ "$l" =~ $KPAT ]]; then event "kernel: ${l#* }"; echo "$l" >"$TRIGGER"; fi
        done
    ) &
    FOLLOWER=$! FOLLOWER_AT=$SECONDS
}
# FOLLOW_DOWN: when the follower was found stopped ("" while it's running).
check_follower() {
    local rc=0 why
    if kill -0 "$FOLLOWER" 2>/dev/null; then
        if [ -n "$FOLLOW_DOWN" ] && [ "$(awk -v a="$SECONDS" -v b="$FOLLOWER_AT" -v k="$FOLLOW_OK_S" 'BEGIN { print (a - b >= k) }')" -eq 1 ]; then
            event "kernel follower running again (stopped since $FOLLOW_DOWN)"
            FOLLOW_DOWN=""
        fi
        return 0
    fi
    wait "$FOLLOWER" 2>/dev/null || rc=$?
    if [ -z "$FOLLOW_DOWN" ]; then
        FOLLOW_DOWN=$(now)
        why=$(grep . "$FOLLOW_ERR" 2>/dev/null | tail -n 1 || true)
        event "kernel follower stopped (exit $rc)${why:+: $why}; kernel messages are not being watched"
    fi
    if [ "$((SECONDS - FOLLOWER_AT))" -ge "$FOLLOW_RETRY_S" ]; then start_follower; fi
}
followed() { if [ -z "$FOLLOW_DOWN" ]; then echo "kernel log followed"; else echo "kernel log NOT followed"; fi; }
FOLLOW_DOWN=""
start_follower
stop() { pkill -P "$FOLLOWER" 2>/dev/null || true; kill "$FOLLOWER" 2>/dev/null || true; wait "$FOLLOWER" 2>/dev/null || true; }
trap stop EXIT
trap 'exit 0' TERM INT

# Sleep without starting a process: wait on a pipe nothing writes to.
if { exec {SLEEP_FD}<> <(:); } 2>/dev/null; then
    snooze() { read -r -t "$1" -u "$SLEEP_FD" _ || true; }
else
    snooze() { sleep "$1"; }
fi

declare -A RUN=() SINCE=() SHORT=() BUS=() ROMS=()
for p in "${PINS[@]}"; do RUN[$p]=0 SHORT[$p]=0; done
mapfile -t MASTERS < <(masters)
for m in "${MASTERS[@]}"; do scan_bus "$m"; BUS[$m]=$BUS_STATE ROMS[$m]=$BUS_PROBES; done
event "w1watch started: pins ${PINS[*]}; $(buses_summary); under-voltage alarm $(volt_alarm)"

n=0 PIN_FAILED=0 LAST_PINS=""
while :; do
    n=$((n + 1))
    if sample_pins; then
        LAST_PINS=$PINS_NOW PIN_FAILED=0
        for kv in $PINS_NOW; do
            p=${kv%=*} level=${kv#*=}
            [ -n "${RUN[$p]+x}" ] || continue
            if [ "$level" = lo ]; then
                RUN[$p]=$((RUN[$p] + 1))
                [ "${RUN[$p]}" -ne 1 ] || SINCE[$p]=$(now)
                if [ "${RUN[$p]}" -eq "$LOW_SAMPLES" ]; then
                    event "GPIO$p held low for $LOW_SAMPLES samples (since ${SINCE[$p]})"
                    maybe_snapshot "gpio$p-low"
                fi
            else
                if [ "${RUN[$p]}" -ge "$LOW_SAMPLES" ]; then
                    event "GPIO$p high again after ${RUN[$p]} samples low (since ${SINCE[$p]})"
                elif [ "${RUN[$p]}" -gt 0 ]; then
                    SHORT[$p]=$((SHORT[$p] + 1))
                fi
                RUN[$p]=0
            fi
        done
    elif [ "$PIN_FAILED" -eq 0 ]; then
        PIN_FAILED=1
        event "pinctrl failed: $PIN_ERR"
    fi

    if [ $((n % POLL_EVERY)) -eq 0 ]; then
        for m in "${MASTERS[@]}"; do
            scan_bus "$m"
            st=$BUS_STATE
            [ "$st" != "${BUS[$m]:-}" ] || continue
            roms=$BUS_PROBES
            missing=$(comm -23 <(sort <<<"${ROMS[$m]:-}") <(sort <<<"$roms") | grep . || true)
            # In the order the bus listed them before.
            [ -z "$missing" ] || missing=$(grep -xF -f <(printf '%s\n' "$missing") <<<"${ROMS[$m]:-}" | tr '\n' ' ' | sed 's/ $//')
            event "$m: ${BUS[$m]:-nothing} -> $st${missing:+; missing $missing}"
            if [ -n "$missing" ] || [ "$BUS_GHOSTS" -gt 0 ]; then
                maybe_snapshot "bus-$m"
            fi
            BUS[$m]=$st
            [ -z "$roms" ] || ROMS[$m]=$roms
        done
    fi

    [ $((n % POLL_EVERY)) -ne 0 ] || check_follower

    if [ -f "$TRIGGER" ]; then
        rm -f "$TRIGGER"
        snooze "$KERNEL_WAIT_S"
        maybe_snapshot kernel
    fi

    if [ $((n % HEARTBEAT_EVERY)) -eq 0 ]; then
        shorts=""
        for p in "${PINS[@]}"; do shorts+="${shorts:+, }GPIO$p ${SHORT[$p]}"; done
        event "ok: $(pins_text "$LAST_PINS"); $(buses_summary); short lows $shorts; under-voltage alarm $(volt_alarm); $(followed)"
    fi

    [ "$MAX_SAMPLES" -eq 0 ] || [ "$n" -lt "$MAX_SAMPLES" ] || break
    snooze "$SAMPLE_S"
done
