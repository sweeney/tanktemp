#!/usr/bin/env bash
# Tests for deploy/w1watch.sh. It runs here against a copy of a captured
# 1-Wire tree, with stubs for pinctrl, journalctl, curl, vcgencmd and nmcli.
# The pinctrl stub can change the tree at a given call, so a bus "fails"
# part-way through a watch. No Pi, no network.
#
# Usage: ./deploy/w1watch_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SYSFS="$HERE/../internal/onewire/testdata/sysfs"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w1watch-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
STUBS="$WORK/stubs"
mkdir -p "$STUBS"

# pinctrl get 4,17. FAKE_PINS is a file of lines like "4=hi 17=lo": call N
# prints line N (the last repeats). If $FAKE_STATE/at-N exists, call N runs
# it first (to change the tree mid-watch).
cat >"$STUBS/pinctrl" <<'EOF'
#!/usr/bin/env bash
[ -z "${FAKE_PINCTRL_FAIL:-}" ] || { echo "pinctrl: cannot open /dev/gpiomem" >&2; exit 1; }
echo "pinctrl $*" >>"$FAKE_STATE/log"
n=$(( $(cat "$FAKE_STATE/pin-calls" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FAKE_STATE/pin-calls"
[ ! -f "$FAKE_STATE/at-$n" ] || bash "$FAKE_STATE/at-$n"
total=$(wc -l <"$FAKE_PINS"); i=$(( n > total ? total : n ))
for kv in $(sed -n "${i}p" "$FAKE_PINS"); do
    printf '%2s: ip    -- | %s // GPIO%s = input\n' "${kv%=*}" "${kv#*=}" "${kv%=*}"
done
EOF
# journalctl -k -f: print FAKE_KERNEL's lines after FAKE_KERNEL_DELAY s,
# then wait to be killed. Any other journalctl: a fixed line naming its args.
cat >"$STUBS/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "journalctl $*" >>"$FAKE_STATE/log"
if [[ " $* " == *" -f "* ]]; then
    n=$(( $(cat "$FAKE_STATE/follow-calls" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$FAKE_STATE/follow-calls"
    # FAKE_FOLLOW_FAIL: "always", or "once" (only the first follower fails).
    if [ "${FAKE_FOLLOW_FAIL:-}" = always ] || { [ "${FAKE_FOLLOW_FAIL:-}" = once ] && [ "$n" -eq 1 ]; }; then
        echo "No journal files were opened due to insufficient permissions." >&2; exit 1
    fi
    sleep "${FAKE_KERNEL_DELAY:-0.3}"
    [ -z "${FAKE_KERNEL:-}" ] || cat "$FAKE_KERNEL"
    echo $$ >"$FAKE_STATE/follower.pid"
    exec sleep 60
fi
[ -z "${FAKE_JOURNAL_FAIL:-}" ] || { echo "No journal files were opened due to insufficient permissions." >&2; exit 1; }
echo "fake journal for: $*"
EOF
cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE_STATE/log"
echo '{"status":"degraded","tanks":[]}'
EOF
cat >"$STUBS/vcgencmd" <<'EOF'
#!/usr/bin/env bash
echo "vcgencmd $*" >>"$FAKE_STATE/log"
echo "throttled=0x50005"
EOF
cat >"$STUBS/nmcli" <<'EOF'
#!/usr/bin/env bash
echo "nmcli $*" >>"$FAKE_STATE/log"
echo "GENERAL.STATE:100 (connected)"
EOF
chmod +x "$STUBS"/*

# A tree: the rig as captured (5 probes on each bus).
tree() { local d="$WORK/trees/$1"; mkdir -p "$d"; cp -R "$SYSFS/rig-steady/." "$d/"; rm -f "$d/expect.json"; echo "$d"; }
# Bus 1 failed as it did on the Pi: no probes, ghost family-00 devices.
fail_bus1() { printf '00-400000000000\n00-c00000000000\n' >"$1/w1_bus_master1/w1_master_slaves"; }

fresh() {
    export FAKE_STATE="$WORK/state-$RANDOM$RANDOM"
    mkdir -p "$FAKE_STATE"; : >"$FAKE_STATE/log"
    export W1WATCH_DIR="$FAKE_STATE/out" W1WATCH_W1 W1WATCH_VOLT="$FAKE_STATE/hwmon"
    W1WATCH_W1=$(tree "t$RANDOM$RANDOM")
    mkdir -p "$W1WATCH_VOLT/hwmon11" "$W1WATCH_DIR"
    echo rpi_volt >"$W1WATCH_VOLT/hwmon11/name"; echo 0 >"$W1WATCH_VOLT/hwmon11/in0_lcrit_alarm"
    export FAKE_PINS="$FAKE_STATE/pins"; echo "4=hi 17=hi" >"$FAKE_PINS"
    export W1WATCH_SAMPLE_S=0 W1WATCH_LOW_SAMPLES=4 W1WATCH_POLL_EVERY=1 W1WATCH_HEARTBEAT_EVERY=100000
    export W1WATCH_COOLDOWN_S=600 W1WATCH_KEEP=50 W1WATCH_SNAP_PIN_SAMPLES=3 W1WATCH_SNAP_PIN_GAP_S=0
    export W1WATCH_KERNEL_WAIT_S=0 W1WATCH_MAX_SAMPLES=20
    unset FAKE_PINCTRL_FAIL FAKE_KERNEL FAKE_KERNEL_DELAY FAKE_JOURNAL_FAIL FAKE_FOLLOW_FAIL || true
}
pins() { printf '%s\n' "$@" >"$FAKE_PINS"; }
at() { echo "$2" >"$FAKE_STATE/at-$1"; } # at CALL SHELL-COMMAND
run() { set +e; OUT=$(PATH="$STUBS:$PATH" "$HERE/w1watch.sh" "$@" 2>&1 </dev/null); RC=$?; set -e; }

pass=0 fail=0
check() {
    local name="$1"; shift
    if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $name"; while IFS= read -r l; do echo "  | $l"; done <<<"$OUT"; fi
}
says() { grep -qE -- "$1" <<<"$OUT"; }
rc_is() { [ "$RC" -eq "$1" ]; }
not() { ! "$@"; }
count() { grep -cE -- "$1" <<<"$OUT" || true; }
logged() { grep -qE -- "$1" "$W1WATCH_DIR/events.log"; }
snaps() { find "$W1WATCH_DIR" -maxdepth 1 -name 'snap-*' -type d | sort; }
nsnaps() { snaps | grep -c . || true; }
snap_named() { grep -qE -- "$1" <<<"$(snaps)"; }
stamped() { ! grep -vqE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{3})?Z ' "$W1WATCH_DIR/events.log"; }
tree_sum() { (cd "$W1WATCH_W1" && find . -type f -exec cksum {} + | sort); }

# --check: what it can see, read-only.
fresh
before=$(tree_sum)
run --check
check "check: ok" rc_is 0
check "check: bus 1" says 'w1_bus_master1: 5 probes'
check "check: bus 2" says 'w1_bus_master2: 5 probes'
check "check: the pins" says 'GPIO4 hi, GPIO17 hi'
check "check: the supply alarm" says 'under-voltage alarm: 0'
check "check: the kernel log" says 'kernel log: readable'
check "check: where it writes" says "writes to $W1WATCH_DIR"
check "check: writes nothing" [ -z "$(ls -A "$W1WATCH_DIR")" ]
check "check: tree untouched" [ "$(tree_sum)" = "$before" ]

fresh; export FAKE_PINCTRL_FAIL=1
run --check
check "check, no pinctrl: refuses" rc_is 1
check "check, no pinctrl: says why" says 'pinctrl'

fresh; W1WATCH_W1="$FAKE_STATE/none"
run --check
check "check, no 1-Wire: refuses" rc_is 1
check "check, no 1-Wire: says why" says 'no 1-Wire bus masters'

fresh; export FAKE_JOURNAL_FAIL=1
run --check
check "check, no journal access: refuses" rc_is 1
check "check, no journal access: says why" says 'kernel log: not readable'

fresh; chmod 0555 "$W1WATCH_DIR"
run --check
check "check, dir not writable: refuses" rc_is 1
check "check, dir not writable: says why" says "can't write to"
chmod 0755 "$W1WATCH_DIR"

# --snapshot: everything about a fault, in a fixture-shaped directory.
fresh
before=$(tree_sum)
run --snapshot manual
check "snapshot: ok" rc_is 0
check "snapshot: one" [ "$(nsnaps)" -eq 1 ]
S=$(snaps | head -1)
check "snapshot: named for the reason" snap_named 'snap-[0-9]{8}T[0-9]{6}(\.[0-9]{3})?Z-manual$'
check "snapshot: bus list as a fixture" cmp -s "$S/sysfs/w1_bus_master1/w1_master_slaves" "$W1WATCH_W1/w1_bus_master1/w1_master_slaves"
check "snapshot: a probe's w1_slave" cmp -s "$S/sysfs/28-00001172de60/w1_slave" "$W1WATCH_W1/28-00001172de60/w1_slave"
check "snapshot: ext_power and resolution" test -f "$S/sysfs/28-00001172de60/ext_power" -a -f "$S/sysfs/28-00001172de60/resolution"
check "snapshot: all ten probes" [ "$(find "$S/sysfs" -name w1_slave | grep -c .)" -eq 10 ]
check "snapshot: pin samples" [ "$(grep -c 'GPIO17' "$S/pins.txt")" -eq 3 ]
check "snapshot: supply" grep -q 'under-voltage alarm: 0' "$S/supply.txt"
check "snapshot: throttled" grep -q 'throttled=0x50005' "$S/supply.txt"
check "snapshot: kernel log" grep -q -- '-k' "$S/kernel.txt"
check "snapshot: tanktemp's log" grep -q -- '-u tanktemp' "$S/tanktemp.txt"
check "snapshot: healthz" grep -q '"status":"degraded"' "$S/healthz.json"
check "snapshot: system and Wi-Fi" grep -q 'connected' "$S/system.txt"
check "snapshot: logged" logged 'snapshot .*snap-.*-manual'
check "snapshot: tree untouched" [ "$(tree_sum)" = "$before" ]
check "snapshot: read-only" not grep -qE 'sudo|systemctl|tee ' "$FAKE_STATE/log"

fresh; export W1WATCH_KEEP=2
run --snapshot a; sleep 1.1; run --snapshot b; sleep 1.1; run --snapshot c
check "keep: only the newest" [ "$(nsnaps)" -eq 2 ]
check "keep: the oldest goes" not snap_named '-a$'

fresh; export FAKE_JOURNAL_FAIL=1
run --snapshot manual
check "snapshot, a part fails: still ok" rc_is 0
S=$(snaps | head -1)
check "snapshot, a part fails: says so" grep -q 'insufficient permissions' "$S/kernel.txt"

# The watch: a start line, then events only when something changes.
fresh
run
check "watch: ok" rc_is 0
check "watch: started" logged 'w1watch started: pins 4 17; w1_bus_master1 5 probes, w1_bus_master2 5 probes; under-voltage alarm 0'
check "watch: quiet when healthy" [ "$(grep -c . "$W1WATCH_DIR/events.log")" -eq 1 ]
check "watch: no snapshot" [ "$(nsnaps)" -eq 0 ]
check "watch: lines stamped" stamped
check "watch: to stdout too" says 'w1watch started'

# A pin held low: one event, one snapshot, then the release.
fresh
pins "4=hi 17=hi" "4=hi 17=hi" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi"
export W1WATCH_SNAP_PIN_SAMPLES=0
run
check "low: held" logged 'GPIO17 held low for 4 samples \(since [0-9T:.-]+Z\)'
check "low: once" [ "$(grep -c 'held low' "$W1WATCH_DIR/events.log")" -eq 1 ]
check "low: released" logged 'GPIO17 high again after 6 samples low'
check "low: snapshot" snap_named '-gpio17-low$'
check "low: GPIO4 quiet" not logged 'GPIO4'

# A single low sample is normal bus traffic: counted, not reported.
fresh
pins "4=hi 17=hi" "4=lo 17=hi" "4=hi 17=hi"
export W1WATCH_HEARTBEAT_EVERY=10
run
check "blip: not an event" not logged 'held low'
check "blip: no snapshot" [ "$(nsnaps)" -eq 0 ]
check "heartbeat: says it's alive" logged 'ok: GPIO4 hi, GPIO17 hi; w1_bus_master1 5 probes, w1_bus_master2 5 probes; short lows GPIO4 1, GPIO17 0; under-voltage alarm 0; kernel log followed'
check "heartbeat: every 10 samples" [ "$(grep -c ' ok: ' "$W1WATCH_DIR/events.log")" -eq 2 ]

# A bus loses its probes and grows ghosts: an event and a snapshot; then
# recovery: an event, no second snapshot.
fresh
cp "$W1WATCH_W1/w1_bus_master1/w1_master_slaves" "$FAKE_STATE/good"
at 5 "printf '00-400000000000\n00-c00000000000\n' >'$W1WATCH_W1/w1_bus_master1/w1_master_slaves'"
at 12 "cp '$FAKE_STATE/good' '$W1WATCH_W1/w1_bus_master1/w1_master_slaves'"
run
check "bus: the failure" logged 'w1_bus_master1: 5 probes -> 0 probes, 2 ghosts'
check "bus: names the missing probes" logged 'missing 28-00001172de60 28-00001171f570 28-000011721ab6 28-000011721aa5 28-00001173588d'
check "bus: snapshot" snap_named '-bus-w1_bus_master1$'
check "bus: the snapshot shows the ghosts" grep -q '00-400000000000' "$(snaps | head -1)/sysfs/w1_bus_master1/w1_master_slaves"
check "bus: recovery" logged 'w1_bus_master1: 0 probes, 2 ghosts -> 5 probes'
check "bus: one snapshot" [ "$(nsnaps)" -eq 1 ]
check "bus: bus 2 quiet" not logged 'w1_bus_master2:'

# A 1-Wire kernel message: logged and a snapshot. Others: ignored.
fresh
cat >"$FAKE_STATE/kernel" <<'EOF'
2026-12-13T19:30:19.123456+00:00 pi kernel: warning: `tail' uses wireless extensions which will stop working for Wi-Fi 7 hardware; use nl80211
2026-12-13T19:30:19.234567+00:00 pi kernel: w1_master_driver w1_bus_master1: w1_search: max_slave_count 64 reached, will continue next search.
2026-12-13T19:30:20.345678+00:00 pi kernel: w1_master_driver w1_bus_master1: Family 0 for 00.400000000000.8a is not registered.
2026-12-13T19:30:21.456789+00:00 pi kernel: hwmon hwmon11: Undervoltage detected!
EOF
export FAKE_KERNEL="$FAKE_STATE/kernel" FAKE_KERNEL_DELAY=0 W1WATCH_SAMPLE_S=0.05 W1WATCH_MAX_SAMPLES=40
run
check "kernel: the search" logged 'kernel: .*max_slave_count 64 reached'
check "kernel: not registered" logged 'kernel: .*is not registered'
check "kernel: under-voltage" logged 'kernel: .*Undervoltage detected'
check "kernel: not Wi-Fi noise" not logged 'wireless extensions'
check "kernel: one snapshot (cooldown)" [ "$(nsnaps)" -eq 1 ]
check "kernel: snapshot" snap_named '-kernel$'
check "kernel: follower gone" not kill -0 "$(cat "$FAKE_STATE/follower.pid")" 2>/dev/null

# The kernel follower stops (say, the journal can't be read): said once, with
# journalctl's reason; it's retried, the heartbeat says the kernel log isn't
# followed, and the pins and buses are still watched.
fresh
export FAKE_FOLLOW_FAIL=always W1WATCH_SAMPLE_S=0.05 W1WATCH_MAX_SAMPLES=30 W1WATCH_HEARTBEAT_EVERY=10
export W1WATCH_FOLLOW_RETRY_S=0 W1WATCH_FOLLOW_OK_S=0.3
pins "4=hi 17=hi" "4=hi 17=hi" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi"
run
check "follower dies: still runs" rc_is 0
check "follower dies: said" logged 'kernel follower stopped \(exit 1\): No journal files were opened due to insufficient permissions\.; kernel messages are not being watched'
check "follower dies: said once" [ "$(grep -c 'kernel follower stopped' "$W1WATCH_DIR/events.log")" -eq 1 ]
check "follower dies: retried" [ "$(cat "$FAKE_STATE/follow-calls")" -ge 3 ]
check "follower dies: never back" not logged 'kernel follower running again'
check "follower dies: heartbeat says so" logged 'ok: .*; kernel log NOT followed$'
check "follower dies: pins still watched" logged 'GPIO17 held low'

# It stops once, then a retry holds: back, said, and kernel lines caught.
fresh
printf '%s\n' "2026-12-13T19:30:19.234567+00:00 pi kernel: w1_master_driver w1_bus_master1: w1_search: max_slave_count 64 reached, will continue next search." >"$FAKE_STATE/kernel"
export FAKE_FOLLOW_FAIL=once FAKE_KERNEL="$FAKE_STATE/kernel" FAKE_KERNEL_DELAY=0.1 W1WATCH_SAMPLE_S=0.05 W1WATCH_MAX_SAMPLES=40
export W1WATCH_FOLLOW_RETRY_S=0 W1WATCH_FOLLOW_OK_S=0.3 W1WATCH_HEARTBEAT_EVERY=39
run
check "follower back: stopped once" [ "$(grep -c 'kernel follower stopped' "$W1WATCH_DIR/events.log")" -eq 1 ]
check "follower back: said" logged 'kernel follower running again \(stopped since [0-9T:.-]+Z\)'
check "follower back: kernel lines caught" logged 'kernel: .*max_slave_count 64 reached'
check "follower back: heartbeat" logged 'ok: .*; kernel log followed$'
check "follower back: started twice" [ "$(cat "$FAKE_STATE/follow-calls")" -eq 2 ]
check "follower back: the new one gone at exit" not kill -0 "$(cat "$FAKE_STATE/follower.pid")" 2>/dev/null

# Cooldown 0: each trigger gets its own snapshot.
fresh
pins "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi"
export W1WATCH_COOLDOWN_S=0 W1WATCH_SNAP_PIN_SAMPLES=0
run
check "cooldown 0: two lows" [ "$(grep -c 'held low' "$W1WATCH_DIR/events.log")" -eq 2 ]
check "cooldown 0: two snapshots" [ "$(nsnaps)" -eq 2 ]
fresh
pins "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=lo" "4=hi 17=hi"
export W1WATCH_SNAP_PIN_SAMPLES=0
run
check "cooldown: two lows" [ "$(grep -c 'held low' "$W1WATCH_DIR/events.log")" -eq 2 ]
check "cooldown: one snapshot" [ "$(nsnaps)" -eq 1 ]
check "cooldown: says it skipped" logged 'no snapshot for gpio17-low: one was taken [0-9]+ s ago'

# pinctrl failing mid-watch: logged once, the watch carries on.
fresh; export FAKE_PINCTRL_FAIL=1
run
check "pinctrl fails: still runs" rc_is 0
check "pinctrl fails: said once" [ "$(grep -c 'pinctrl failed' "$W1WATCH_DIR/events.log")" -eq 1 ]

# Bad arguments.
fresh
run --bogus
check "args: unknown option" rc_is 2
run --snapshot
check "args: --snapshot needs a reason" rc_is 2
run --snapshot 'a/b'
check "args: reason is a plain word" rc_is 2
run --help
check "args: help" says 'Usage: w1watch.sh'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
