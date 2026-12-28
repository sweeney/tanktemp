#!/usr/bin/env bash
# During a 1-Wire fault (issue #18), before the power-cycle: find out whether
# restarting the Pi's side of the bus clears it. It unbinds and rebinds the
# w1-gpio driver, one bus at a time, which restarts the kernel's bus master
# but leaves the probes powered (a reboot doesn't cut the 3.3 V pin either;
# only a power-cycle does). So:
#   - the probes come back: the Pi's bus master was stuck, not a probe;
#   - they don't: something on the wire (a probe or the cable) is holding the
#     bus, and only a power-cycle clears it.
# While each bus's driver is off it also reads the bare pin: a line that
# stays low with nothing driving it from the Pi is being held by the wire.
#
# Usage: deploy/w1rebind.sh [--check] [--yes] [--force] [--pin N] [--host user@host]
#   --check   show the buses and what it would do, change nothing (no sudo)
#   --yes     don't ask before rebinding
#   --force   rebind even if no bus looks stuck (a rehearsal on a healthy
#             Pi: tanktemp misses a sweep or two, nothing else)
#   --pin N   only the bus on GPIO N (default: every w1-gpio bus; there's
#             no way to tell from sysfs which w1_bus_masterN is on which pin)
#   --host    ssh target (default: the contents of deploy/host)
#
# What it does, after asking: a w1watch snapshot (before-rebind); for each
# bus, unbind, sample the pin, bind; wait up to 45 s for the buses to
# settle; read every probe once; a second snapshot (after-rebind); restart
# w1watch, so it watches the masters under their new numbers. tanktemp finds
# them on its own (it looks again every sweep). Nothing is written to disk
# beyond the snapshots, and nothing survives a reboot. Then the verdict.
# Exit: 0 the buses are back (or, with --check, nothing failed), 3 the
# rebind didn't clear it (power-cycle now), 1 an error, 2 a bad argument.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CHECK=0 YES=0 FORCE=0 PIN="" HOST=""

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "w1rebind.sh: $*" >&2; exit 2; }
fail() { echo "w1rebind.sh: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1 ;;
        --yes) YES=1 ;;
        --force) FORCE=1 ;;
        --pin) [ $# -ge 2 ] || die "--pin needs a GPIO number"; PIN="$2"; shift
               [[ "$PIN" =~ ^[0-9]+$ ]] || die "--pin needs a GPIO number, not $PIN" ;;
        --host) [ $# -ge 2 ] || die "--host needs user@host"; HOST="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option $1 (try --help)" ;;
    esac
    shift
done
if [ -z "$HOST" ]; then
    [ -f "$ROOT/deploy/host" ] || die "no --host and no deploy/host file"
    HOST=$(tr -d '[:space:]' <"$ROOT/deploy/host")
fi

# The Pi's half: `bash remote.sh MODE FORCE PIN`, MODE check | apply. Exit
# 0 = nothing to do / the buses are back, 10 = it would rebind (check), 3 =
# not cleared, 1 = error. W1R_ROOT prefixes every path (the tests' fake root).
read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
MODE=$1 FORCE=$2 PIN=${3:-}
R="${W1R_ROOT:-}"
DRV="$R/sys/bus/platform/drivers/w1-gpio" W1="$R/sys/bus/w1/devices"
WATCH=/usr/local/bin/w1watch
WAIT_S="${W1R_WAIT_S:-45}" POLL="${W1R_POLL:-3}" PIN_SAMPLES="${W1R_PIN_SAMPLES:-5}"

with_timeout() { if command -v timeout >/dev/null; then timeout "$@"; else shift; "$@"; fi; }
pause() { sleep "$1"; }
# A device's pin, from its gpios property: <phandle pin flags>, big-endian.
dev_pin() { od -An -tu1 -j4 -N4 "$DRV/$1/of_node/gpios" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) { v = v * 256 + $i; n++ } } END { if (n == 4) print v }'; }
masters() { local m; for m in "$W1"/w1_bus_master*; do [ -d "$m" ] && echo "${m##*/}"; done; return 0; }
# probes and ghosts on a master, as "P G".
counts() {
    local p=0 g=0 l
    [ -r "$W1/$1/w1_master_slaves" ] || { echo "0 0"; return; }
    while IFS= read -r l; do
        case "$l" in 28-*) p=$((p + 1)) ;; "" | "not found"*) ;; *) g=$((g + 1)) ;; esac
    done <"$W1/$1/w1_master_slaves"
    echo "$p $g"
}
# Prints each master's state; returns 1 if any bus looks stuck.
buses() {
    local m p g ok=0 n=0
    for m in $(masters); do
        n=$((n + 1))
        read -r p g <<<"$(counts "$m")"
        if [ "$p" -eq 0 ] || [ "$g" -gt 0 ]; then
            if [ "$g" -gt 0 ]; then echo "  $m: $p probes, $g ghosts  <- stuck"; else echo "  $m: $p probes  <- stuck"; fi
            ok=1
        else
            echo "  $m: $p probes"
        fi
    done
    if [ "$n" -lt "${#DEVS[@]}" ]; then
        echo "  only $n bus masters for ${#DEVS[@]} w1-gpio buses  <- one is missing"; ok=1
    fi
    return "$ok"
}
pin_level() { pinctrl get "$1" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "hi" || $i == "lo") { print $i; exit } }'; }

ALL=()
for d in "$DRV"/onewire@*; do [ -e "$d" ] && ALL+=("${d##*/}"); done
[ "${#ALL[@]}" -gt 0 ] || { echo "x no w1-gpio buses are bound (is the overlay loaded?)" >&2; exit 1; }
DEVS=() desc=""
for d in "${ALL[@]}"; do
    p=$(dev_pin "$d")
    desc+="${desc:+, }$d (GPIO${p:-?})"
    [ -z "$PIN" ] || [ "$p" = "$PIN" ] || continue
    DEVS+=("$d")
done
echo "w1-gpio buses: $desc"
[ "${#DEVS[@]}" -gt 0 ] || { echo "x no w1-gpio bus on GPIO$PIN" >&2; exit 1; }

echo "bus masters now:"
stuck=0; buses || stuck=1
lv=""; for d in "${ALL[@]}"; do p=$(dev_pin "$d"); lv+="${lv:+, }GPIO$p $(pin_level "$p" || true)"; done
echo "pins now: $lv"

if [ "$stuck" -eq 0 ] && [ "$FORCE" -ne 1 ]; then
    echo "no bus looks stuck: nothing to do (--force rebinds anyway, as a rehearsal)"
    exit 0
fi
watch=0; [ -x "$R$WATCH" ] && watch=1
echo "would:"
[ "$watch" -eq 1 ] && echo "  - save a w1watch snapshot (before-rebind)" || echo "  - (no w1watch installed: no snapshots)"
echo "  - unbind and rebind ${DEVS[*]}, one at a time, reading each pin while it's unbound"
echo "  - wait up to ${WAIT_S}s for the buses to settle, then read every probe once"
[ "$watch" -eq 1 ] && echo "  - save a second snapshot (after-rebind) and restart w1watch"
[ "$MODE" = apply ] || exit 10

snap() { [ "$watch" -eq 0 ] || sudo -u w1watch "$R$WATCH" --snapshot "$1" || echo "  (the $1 snapshot failed; carrying on)"; }
snap before-rebind

held=""
for d in "${DEVS[@]}"; do
    p=$(dev_pin "$d")
    echo "==> $d (GPIO$p): unbinding"
    echo "$d" | sudo tee "$DRV/unbind" >/dev/null || { echo "x couldn't unbind $d; nothing else changed. Power-cycle." >&2; exit 1; }
    pause 1
    levels=""; for _ in $(seq "$PIN_SAMPLES"); do levels+="${levels:+ }$(pin_level "$p" || echo '?')"; pause 0.2; done
    echo "    GPIO$p with the driver off: $levels"
    case " $levels " in *" hi "*) ;; *" lo "*) held+="${held:+, }GPIO$p" ;; esac
    echo "    binding"
    if ! echo "$d" | sudo tee "$DRV/bind" >/dev/null; then
        echo "x couldn't bind $d back: that bus is off until a power-cycle. Power-cycle now." >&2
        exit 1
    fi
done

echo "==> waiting up to ${WAIT_S}s for the buses to settle"
waited=0
while :; do
    if buses >/dev/null; then ok=1; else ok=0; fi
    [ "$ok" -eq 0 ] || break
    [ "$waited" -lt "$WAIT_S" ] || break
    pause "$POLL"; waited=$((waited + POLL))
done
echo "bus masters after ${waited}s:"
buses || true

echo "==> reading each probe once"
for m in $(masters); do
    while IFS= read -r rom; do
        case "$rom" in 28-*) ;; *) continue ;; esac
        out=$(with_timeout 3 cat "$W1/$rom/w1_slave" 2>/dev/null || true)
        t=$(sed -n 's/.* t=\(-\{0,1\}[0-9]*\)$/\1/p' <<<"$out" | tail -n 1)
        if grep -q 'YES$' <<<"$out" && [ -n "$t" ]; then
            echo "  $m $rom: $(awk -v t="$t" 'BEGIN { printf "%.3f", t / 1000 }') C"
        else
            echo "  $m $rom: no good reading"
        fi
    done <"$W1/$m/w1_master_slaves"
done

snap after-rebind
if [ "$watch" -eq 1 ]; then sudo systemctl restart w1watch || echo "  (couldn't restart w1watch: run deploy/w1watch-setup.sh)"; fi

echo
if [ -n "$held" ]; then
    echo "note: $held stayed low with the Pi's driver off, so something on the wire was holding it."
fi
if [ "$ok" -eq 1 ]; then
    echo "verdict: the rebind cleared it. Every bus has its probes and no ghosts, so the Pi's bus master (the kernel's side) was stuck, not a probe. No power-cycle needed."
    exit 0
fi
echo "verdict: the rebind didn't clear it. The probes stayed powered throughout, so something on the wire (a probe or the cable) is holding the bus. Power-cycle now."
exit 3
REMOTE_EOF

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
# shellcheck disable=SC2016 # $HOME is the Pi's
STAGE=$("${SSH[@]}" -n "$HOST" 'mktemp -d "$HOME/.w1rebind.XXXXXX"' 2>/dev/null) || fail "can't reach $HOST over ssh"
# shellcheck disable=SC2029,SC2329 # STAGE is expanded here on purpose; the trap calls it
cleanup() { "${SSH[@]}" -n "$HOST" "rm -rf '$STAGE'" >/dev/null 2>&1 || true; }
trap cleanup EXIT
# shellcheck disable=SC2029
"${SSH[@]}" "$HOST" "cat >'$STAGE/remote.sh'" <<<"$REMOTE" || fail "couldn't copy the script to $HOST"

echo "==> checking $HOST"
set +e
# shellcheck disable=SC2029
"${SSH[@]}" -n "$HOST" "bash '$STAGE/remote.sh' check $FORCE '$PIN'"
rc=$?
set -e
case "$rc" in
    0) exit 0 ;;
    10) ;;
    *) fail "the check on $HOST failed (exit $rc)" ;;
esac

if [ "$CHECK" -eq 1 ]; then echo "(--check: nothing changed)"; exit 0; fi
if [ "$YES" -ne 1 ]; then
    printf 'Rebind the 1-Wire buses on %s? [y/N] ' "$HOST"
    answer=""
    read -r answer || true
    case "$answer" in y|Y|yes) ;; *) echo "aborted, nothing changed"; exit 1 ;; esac
fi

echo "==> rebinding on $HOST (sudo will ask for your password)"
set +e
# -t for sudo's password prompt.
# shellcheck disable=SC2029
ssh -t -o ConnectTimeout=10 "$HOST" "bash '$STAGE/remote.sh' apply $FORCE '$PIN'"
rc=$?
set -e
exit "$rc"
