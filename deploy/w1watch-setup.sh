#!/usr/bin/env bash
# Install (or remove) the 1-Wire fault watcher on the Pi: deploy/w1watch.sh
# as /usr/local/bin/w1watch, run by deploy/w1watch.service as the system user
# w1watch, writing to /var/lib/w1watch. See issue #18 and the header of
# w1watch.sh for what it watches.
#
# Usage: deploy/w1watch-setup.sh [--check] [--yes] [--remove] [--host user@host]
#   --check    say what would change, change nothing (no sudo)
#   --yes      don't ask before changing the Pi
#   --remove   stop and disable it and remove its two files; its data
#              (/var/lib/w1watch) and user stay
#   --host     ssh target (default: the contents of deploy/host)
#
# Safe to re-run: it changes only what differs, and restarts the service
# only if a file changed or it isn't running. The changes need sudo on the
# Pi, which asks for your password, so run it from a terminal. Nothing else
# on the Pi is touched: tanktemp keeps running throughout.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CHECK=0 YES=0 REMOVE=0 HOST=""

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "w1watch-setup.sh: $*" >&2; exit 2; }
fail() { echo "w1watch-setup.sh: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1 ;;
        --yes) YES=1 ;;
        --remove) REMOVE=1 ;;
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
for f in w1watch.sh w1watch.service; do [ -f "$HERE/$f" ] || fail "missing deploy/$f"; done

# The Pi's half: run as `bash remote.sh STAGE MODE`, MODE check | apply |
# remove-check | remove. Exit 0 = nothing to do or done, 10 = changes needed
# (the check modes). W1S_ROOT prefixes every path (the tests' fake root).
read -r -d '' REMOTE <<'REMOTE_EOF' || true
set -euo pipefail
STAGE=$1 MODE=$2
R="${W1S_ROOT:-}"
BIN=/usr/local/bin/w1watch UNIT=/etc/systemd/system/w1watch.service DATA=/var/lib/w1watch
TIMEOUT="${W1S_VERIFY_TIMEOUT:-20}" POLL="${W1S_POLL:-1}"

state() { [ -e "$R$2" ] || { echo new; return; }; if cmp -s "$1" "$R$2"; then echo same; else echo changed; fi; }
enabled=0 active=0
systemctl is-enabled w1watch >/dev/null 2>&1 && enabled=1
systemctl is-active w1watch >/dev/null 2>&1 && active=1

if [ "$MODE" = remove-check ] || [ "$MODE" = remove ]; then
    if [ ! -e "$R$BIN" ] && [ ! -e "$R$UNIT" ] && [ "$enabled" -eq 0 ] && [ "$active" -eq 0 ]; then
        echo "nothing to remove: w1watch isn't installed"; exit 0
    fi
    echo "would stop and disable w1watch and remove $BIN and $UNIT (keeping $DATA and the w1watch user)"
    [ "$MODE" = remove ] || exit 10
    sudo systemctl disable --now w1watch || true
    sudo rm -f "$R$BIN" "$R$UNIT"
    sudo systemctl daemon-reload
    echo "removed w1watch; kept $DATA (its events and snapshots) and the w1watch user"
    exit 0
fi

user=1; getent passwd w1watch >/dev/null || user=0
bin=$(state "$STAGE/w1watch.sh" "$BIN")
unit=$(state "$STAGE/w1watch.service" "$UNIT")
files=0; [ "$bin" = same ] && [ "$unit" = same ] || files=1

plan=()
[ "$user" -eq 1 ] || plan+=("would create the system user w1watch")
[ "$bin" = same ] || plan+=("would install $BIN ($bin)")
[ "$unit" = same ] || plan+=("would install $UNIT ($unit)")
if [ "$enabled" -eq 0 ] && [ "$active" -eq 0 ]; then plan+=("would enable and start w1watch")
else
    [ "$enabled" -eq 1 ] || plan+=("would enable w1watch")
    if [ "$active" -eq 0 ]; then plan+=("would start w1watch")
    elif [ "$files" -eq 1 ]; then plan+=("would restart w1watch"); fi
fi
if [ "${#plan[@]}" -eq 0 ]; then echo "nothing to do: w1watch is installed, enabled and running"; exit 0; fi
printf '%s\n' "${plan[@]}"
[ "$MODE" = apply ] || exit 10

since=$(date +%s)
[ "$user" -eq 1 ] || sudo useradd --system --user-group --no-create-home --home-dir "$DATA" --shell /usr/sbin/nologin w1watch
owned=()
if [ "$bin" != same ]; then sudo install -m 0755 "$STAGE/w1watch.sh" "$R$BIN"; owned+=("$R$BIN"); fi
if [ "$unit" != same ]; then sudo install -m 0644 "$STAGE/w1watch.service" "$R$UNIT"; owned+=("$R$UNIT"); fi
if [ "${#owned[@]}" -gt 0 ]; then
    sudo chown root:root "${owned[@]}"
    sudo systemctl daemon-reload
fi
[ "$enabled" -eq 1 ] || sudo systemctl enable w1watch
if [ "$active" -eq 0 ]; then sudo systemctl start w1watch
elif [ "$files" -eq 1 ]; then sudo systemctl restart w1watch; fi

# It's up when it has logged its start line since we began.
line="" waited=0
while :; do
    if systemctl is-active w1watch >/dev/null 2>&1; then
        line=$(journalctl -u w1watch --since "@$since" -o cat --no-pager 2>/dev/null | grep 'w1watch started' | tail -n 1 || true)
        [ -z "$line" ] || break
    fi
    [ "$(awk -v w="$waited" -v t="$TIMEOUT" 'BEGIN { print (w >= t) }')" -eq 0 ] || break
    sleep "$POLL"; waited=$(awk -v w="$waited" -v p="$POLL" 'BEGIN { print w + p }')
done
if [ -z "$line" ]; then
    echo "x w1watch didn't log its start within ${TIMEOUT}s; see: journalctl -u w1watch" >&2
    exit 1
fi
echo "$line"
echo "w1watch is running; its events are in $DATA/events.log and the journal (journalctl -u w1watch)"
REMOTE_EOF

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
# shellcheck disable=SC2016 # $HOME is the Pi's
STAGE=$("${SSH[@]}" -n "$HOST" 'mktemp -d "$HOME/.w1watch-setup.XXXXXX"' 2>/dev/null) || fail "can't reach $HOST over ssh"
# shellcheck disable=SC2029 # STAGE is expanded here on purpose
cleanup() { "${SSH[@]}" -n "$HOST" "rm -rf '$STAGE'" >/dev/null 2>&1 || true; }
trap cleanup EXIT
# shellcheck disable=SC2029
{
    "${SSH[@]}" "$HOST" "cat >'$STAGE/remote.sh'" <<<"$REMOTE"
    "${SSH[@]}" "$HOST" "cat >'$STAGE/w1watch.sh'" <"$HERE/w1watch.sh"
    "${SSH[@]}" "$HOST" "cat >'$STAGE/w1watch.service'" <"$HERE/w1watch.service"
} || fail "couldn't copy the files to $HOST"

if [ "$REMOVE" -eq 1 ]; then CHECK_MODE=remove-check APPLY_MODE=remove ASK="Remove w1watch from $HOST?"
else CHECK_MODE=check APPLY_MODE=apply ASK="Install w1watch on $HOST?"; fi

echo "==> checking $HOST"
set +e
# shellcheck disable=SC2029
"${SSH[@]}" -n "$HOST" "bash '$STAGE/remote.sh' '$STAGE' $CHECK_MODE"
rc=$?
set -e
case "$rc" in
    0) exit 0 ;;
    10) ;;
    *) fail "the check on $HOST failed (exit $rc)" ;;
esac

if [ "$CHECK" -eq 1 ]; then echo "(--check: nothing changed)"; exit 0; fi
if [ "$YES" -ne 1 ]; then
    printf '%s [y/N] ' "$ASK"
    answer=""
    read -r answer || true
    case "$answer" in y|Y|yes) ;; *) echo "aborted, nothing changed"; exit 1 ;; esac
fi

echo "==> changing $HOST (sudo will ask for your password)"
# -t for sudo's password prompt.
# shellcheck disable=SC2029
ssh -t -o ConnectTimeout=10 "$HOST" "bash '$STAGE/remote.sh' '$STAGE' $APPLY_MODE"
