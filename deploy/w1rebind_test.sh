#!/usr/bin/env bash
# Tests for deploy/w1rebind.sh. ssh runs the "remote" side here, against a
# fake root (W1R_ROOT): a copy of a captured 1-Wire tree and a fake w1-gpio
# driver directory. A stub tee plays the kernel: writing a device to unbind
# or bind runs the test's hook, which changes the tree as the kernel would.
# Stubs for sudo, pinctrl, systemctl, sleep and w1watch. No Pi.
#
# Usage: ./deploy/w1rebind_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SYSFS="$HERE/../internal/onewire/testdata/sysfs"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w1rebind-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
STUBS="$WORK/stubs"
mkdir -p "$STUBS"

cat >"$STUBS/ssh" <<'EOF'
#!/usr/bin/env bash
[ -z "${FAKE_SSH_FAIL:-}" ] || { echo "ssh: connect to host pi.example port 22: No route to host" >&2; exit 255; }
nostdin=0
while [ $# -gt 0 ]; do
    case "$1" in -n) nostdin=1 ;; -t) ;; -o) shift ;; -*) ;; *) break ;; esac
    shift
done
shift # the host
export HOME="$W1R_ROOT/home/pi" W1R_ROOT
if [ "$nostdin" -eq 1 ]; then bash -c "$*" </dev/null; else bash -c "$*"; fi
EOF
cat >"$STUBS/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$FAKE_LOG"
[ "${1:-}" != -u ] || shift 2
exec "$@"
EOF
# tee FILE: FILE gets stdin; a write to the driver's bind or unbind runs
# $W1R_ROOT/.kernel OP DEVICE (the test's hook), and fails if it does.
cat >"$STUBS/tee" <<'EOF'
#!/usr/bin/env bash
dev=$(cat)
echo "tee $1 <- $dev" >>"$FAKE_LOG"
case "$1" in
    */bind|*/unbind)
        [ ! -f "$W1R_ROOT/.kernel" ] || bash "$W1R_ROOT/.kernel" "${1##*/}" "$dev" || exit 1 ;;
    *) echo "$dev" >"$1" ;;
esac
EOF
# pinctrl get PIN: "hi", or "lo" if $W1R_ROOT/.low-PIN exists.
cat >"$STUBS/pinctrl" <<'EOF'
#!/usr/bin/env bash
echo "pinctrl $*" >>"$FAKE_LOG"
lv=hi; [ ! -e "$W1R_ROOT/.low-$2" ] || lv=lo
printf '%2s: ip    pu | %s // GPIO%s = input\n' "$2" "$lv" "$2"
EOF
cat >"$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$FAKE_LOG"
EOF
cat >"$STUBS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$STUBS/w1watch" <<'EOF'
#!/usr/bin/env bash
echo "w1watch $*" >>"$FAKE_LOG"
EOF
chmod +x "$STUBS"/*

W1=sys/bus/w1/devices
DRV=sys/bus/platform/drivers/w1-gpio

# A Pi: the rig's two buses (5 probes each), onewire@4 on GPIO4 and
# onewire@11 on GPIO17, w1watch installed. Bus 1 is the one on GPIO4.
fresh() {
    export W1R_ROOT="$WORK/root-$RANDOM$RANDOM" FAKE_LOG
    FAKE_LOG="$W1R_ROOT.log"; : >"$FAKE_LOG"
    mkdir -p "$W1R_ROOT/home/pi" "$W1R_ROOT/$W1" "$W1R_ROOT/$DRV" "$W1R_ROOT/usr/local/bin" "$W1R_ROOT/saved"
    cp -R "$SYSFS/rig-steady/." "$W1R_ROOT/$W1/"; rm -f "$W1R_ROOT/$W1/expect.json"
    cp "$W1R_ROOT/$W1/w1_bus_master1/w1_master_slaves" "$W1R_ROOT/saved/m1"
    cp "$W1R_ROOT/$W1/w1_bus_master2/w1_master_slaves" "$W1R_ROOT/saved/m2"
    device onewire@4 4; device onewire@11 17
    cp "$STUBS/w1watch" "$W1R_ROOT/usr/local/bin/w1watch"
    export W1R_WAIT_S=6 W1R_POLL=3 W1R_PIN_SAMPLES=3
    unset FAKE_SSH_FAIL || true
}
device() { # NAME PIN
    mkdir -p "$W1R_ROOT/$DRV/$1/of_node"
    printf '%b' "\\x00\\x00\\x00\\x07\\x00\\x00\\x00\\x$(printf %02x "$2")\\x00\\x00\\x00\\x00" >"$W1R_ROOT/$DRV/$1/of_node/gpios"
}
# Bus 1 as it failed: no probes, two ghosts.
stick_bus1() { printf '00-400000000000\n00-c00000000000\n' >"$W1R_ROOT/$W1/w1_bus_master1/w1_master_slaves"; }
# The kernel: unbind takes the device's master away, bind brings it back as
# a new master (master3: the numbers move), with its probes if CLEARS.
kernel() { # CLEARS(1|0) [extra shell to run on unbind]
    cat >"$W1R_ROOT/.kernel" <<EOF
op=\$1 dev=\$2 R="$W1R_ROOT"
case "\$op" in
    unbind) [ -d "\$R/$DRV/\$dev" ] || exit 1
            mv "\$R/$DRV/\$dev" "\$R/saved/\$dev"
            [ "\$dev" = onewire@4 ] && rm -rf "\$R/$W1/w1_bus_master1" || rm -rf "\$R/$W1/w1_bus_master2"
            ${2:-} ;;
    bind)   [ -d "\$R/saved/\$dev" ] || exit 1
            [ -z "\${FAKE_BIND_FAIL:-}" ] || exit 1
            mv "\$R/saved/\$dev" "\$R/$DRV/\$dev"
            if [ "\$dev" = onewire@4 ]; then m=w1_bus_master3 s=m1; else m=w1_bus_master4 s=m2; fi
            mkdir -p "\$R/$W1/\$m"
            if [ "$1" = 1 ] || [ "\$dev" != onewire@4 ]; then cp "\$R/saved/\$s" "\$R/$W1/\$m/w1_master_slaves"
            else printf '00-400000000000\n' >"\$R/$W1/\$m/w1_master_slaves"; fi ;;
esac
EOF
}
go() { local input="$1"; shift; : >"$FAKE_LOG"; set +e; OUT=$(PATH="$STUBS:$PATH" "$HERE/w1rebind.sh" --host pi@pi.example "$@" 2>&1 <<<"$input"); RC=$?; set -e; cp "$FAKE_LOG" "$FAKE_LOG.run"; }
did() { grep -qE -- "$1" "$FAKE_LOG.run"; }
line_of() { grep -nE -- "$1" "$FAKE_LOG.run" | head -1 | cut -d: -f1; }
before() { local a b; a=$(line_of "$1"); b=$(line_of "$2"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }

pass=0 fail=0
check() {
    local name="$1"; shift
    if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $name"; while IFS= read -r l; do echo "  | $l"; done <<<"$OUT"; fi
}
says() { grep -qE -- "$1" <<<"$OUT"; }
rc_is() { [ "$RC" -eq "$1" ]; }
not() { ! "$@"; }
staged_gone() { [ -z "$(find "$W1R_ROOT/home/pi" -mindepth 1 -maxdepth 1)" ]; }

# Healthy: --check shows the buses and pins, and there's nothing to do.
fresh
go "" --check
check "healthy check: ok" rc_is 0
check "healthy check: the buses, with pins" says 'w1-gpio buses: onewire@11 \(GPIO17\), onewire@4 \(GPIO4\)'
check "healthy check: the masters" says 'w1_bus_master1: 5 probes$'
check "healthy check: the pins" says 'pins now: GPIO17 hi, GPIO4 hi'
check "healthy check: nothing to do" says 'no bus looks stuck: nothing to do'
check "healthy check: no sudo" not did 'sudo'
check "healthy check: cleans up" staged_gone
fresh
go "" --yes
check "healthy, no --force: nothing done" not did 'sudo|tee'

# Stuck: --check says which and what it would do, and does none of it.
fresh; stick_bus1
go "" --check
check "stuck check: ok" rc_is 0
check "stuck check: names it" says 'w1_bus_master1: 0 probes, 2 ghosts  <- stuck'
check "stuck check: the plan" says 'unbind and rebind onewire@11 onewire@4, one at a time'
check "stuck check: snapshots" says 'w1watch snapshot \(before-rebind\)'
check "stuck check: changes nothing" not did 'sudo|tee|w1watch '
check "stuck check: says so" says 'nothing changed'
check "stuck check: cleans up" staged_gone

# Declined at the prompt.
fresh; stick_bus1
go "n"
check "declined: stops" rc_is 1
check "declined: nothing done" not did 'sudo|tee'

# Stuck, and the rebind clears it.
fresh; stick_bus1; kernel 1
go "" --yes
check "clears: ok" rc_is 0
check "clears: snapshot first" before 'w1watch --snapshot before-rebind' 'tee .*/unbind'
check "clears: as w1watch" did 'sudo -u w1watch .*/usr/local/bin/w1watch --snapshot before-rebind'
check "clears: unbind then bind" before 'tee .*/unbind <- onewire@4' 'tee .*/bind <- onewire@4'
check "clears: one bus at a time" before 'tee .*/bind <- onewire@11' 'tee .*/unbind <- onewire@4'
check "clears: pins with the driver off" says 'GPIO4 with the driver off: hi hi hi'
check "clears: the new masters" says 'w1_bus_master3: 5 probes$'
check "clears: reads the probes" says 'w1_bus_master3 28-00001172de60: 16\.250 C'
check "clears: all ten probes" [ "$(grep -cE '^  w1_bus_master[34] 28-.* C$' <<<"$OUT")" -eq 10 ]
check "clears: second snapshot" before 'tee .*/bind <- onewire@4' 'w1watch --snapshot after-rebind'
check "clears: w1watch restarted" did 'sudo systemctl restart w1watch'
check "clears: verdict" says 'verdict: the rebind cleared it.*bus master'
check "clears: no held-low note" not says 'stayed low'
check "clears: cleans up" staged_gone

# Stuck, and it stays stuck: a probe or the wire. The pin held low with the
# driver off says so too.
fresh; stick_bus1; kernel 0 "touch \"\$R/.low-4\""
go "" --yes
check "stays: exit 3" rc_is 3
check "stays: still stuck" says 'w1_bus_master3: 0 probes, 1 ghosts  <- stuck'
check "stays: waited" says 'bus masters after 6s'
check "stays: the pin was held" says 'GPIO4 with the driver off: lo lo lo'
check "stays: note" says 'note: GPIO4 stayed low with the Pi.s driver off'
check "stays: verdict" says "verdict: the rebind didn't clear it.*Power-cycle now"
check "stays: second snapshot all the same" did 'w1watch --snapshot after-rebind'
check "stays: w1watch restarted" did 'sudo systemctl restart w1watch'

# --pin: only that bus.
fresh; stick_bus1; kernel 1
go "" --yes --pin 4
check "pin: ok" rc_is 0
check "pin: that bus" did 'tee .*/unbind <- onewire@4'
check "pin: not the other" not did 'onewire@11'
fresh
go "" --check --pin 22
check "pin: no such bus" rc_is 1
check "pin: says so" says 'no w1-gpio bus on GPIO22'

# --force on a healthy Pi: a rehearsal.
fresh; kernel 1
go "" --yes --force
check "force: ok" rc_is 0
check "force: rebinds" did 'tee .*/bind <- onewire@4'
check "force: verdict" says 'verdict: the rebind cleared it'

# The bind fails: that bus is off; say so, and stop.
fresh; stick_bus1; kernel 1
FAKE_BIND_FAIL=1 go "" --yes
check "bind fails: error" rc_is 1
check "bind fails: says power-cycle" says "couldn't bind onewire@11 back.*Power-cycle now"
check "bind fails: stops there" not did 'onewire@4'

# No w1watch: no snapshots, no restart, the rebind all the same.
fresh; stick_bus1; kernel 1; rm "$W1R_ROOT/usr/local/bin/w1watch"
go "" --yes
check "no w1watch: ok" rc_is 0
check "no w1watch: says so" says 'no w1watch installed: no snapshots'
check "no w1watch: no snapshot" not did 'w1watch --snapshot'
check "no w1watch: no restart" not did 'systemctl restart'

# No w1-gpio buses at all.
fresh; rm -rf "${W1R_ROOT:?}/$DRV"/onewire@*
go "" --check
check "no buses: fails" rc_is 1
check "no buses: says so" says 'no w1-gpio buses are bound'

# Can't reach the Pi; bad arguments.
fresh; export FAKE_SSH_FAIL=1
go "" --check
check "unreachable: fails" rc_is 1
check "unreachable: says so" says "can't reach pi@pi.example"
fresh
go "" --pin x
check "args: --pin needs a number" rc_is 2
go "" --bogus
check "args: unknown" rc_is 2
go "" --help
check "args: help" says 'Usage: deploy/w1rebind.sh'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
