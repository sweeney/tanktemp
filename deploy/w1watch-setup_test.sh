#!/usr/bin/env bash
# Tests for deploy/w1watch-setup.sh. ssh runs the "remote" side locally,
# against a fake root (W1S_ROOT) with stubs for sudo, systemctl, useradd,
# getent, chown and journalctl that keep their state under it. No Pi.
#
# Usage: ./deploy/w1watch-setup_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/w1watch-setup-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
STUBS="$WORK/stubs"
mkdir -p "$STUBS"

# ssh [-n] [-t] [-o X]... HOST CMD: CMD runs here, in the fake root.
cat >"$STUBS/ssh" <<'EOF'
#!/usr/bin/env bash
[ -z "${FAKE_SSH_FAIL:-}" ] || { echo "ssh: connect to host pi.example port 22: No route to host" >&2; exit 255; }
nostdin=0
while [ $# -gt 0 ]; do
    case "$1" in -n) nostdin=1 ;; -t) ;; -o) shift ;; -*) ;; *) break ;; esac
    shift
done
shift # the host
echo "ssh: $*" >>"$FAKE_LOG"
export HOME="$W1S_ROOT/home/pi" W1S_ROOT
if [ "$nostdin" -eq 1 ]; then bash -c "$*" </dev/null; else bash -c "$*"; fi
EOF
# sudo [-u USER] CMD...: logged, then run (as us).
cat >"$STUBS/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$FAKE_LOG"
[ "${1:-}" != -u ] || shift 2
exec "$@"
EOF
cat >"$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >>"$FAKE_LOG"
S="$W1S_ROOT/.systemd"; mkdir -p "$S"
case "$1" in
    is-enabled) [ -f "$S/enabled" ] && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
    is-active) [ -f "$S/active" ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
    daemon-reload) exit 0 ;;
    enable) touch "$S/enabled"; [ "${2:-}" != --now ] || touch "$S/active" ;;
    disable) rm -f "$S/enabled"; [ "${2:-}" != --now ] || rm -f "$S/active" ;;
    restart|start) [ -n "${FAKE_START_FAIL:-}" ] && exit 1; [ -f "$W1S_ROOT/etc/systemd/system/w1watch.service" ] || exit 5; touch "$S/active" ;;
    stop) rm -f "$S/active" ;;
esac
EOF
cat >"$STUBS/useradd" <<'EOF'
#!/usr/bin/env bash
echo "useradd $*" >>"$FAKE_LOG"
echo "${*: -1}:x:990:990::/var/lib/w1watch:/usr/sbin/nologin" >>"$W1S_ROOT/etc/passwd"
EOF
cat >"$STUBS/getent" <<'EOF'
#!/usr/bin/env bash
[ "$1" = passwd ] && grep "^$2:" "$W1S_ROOT/etc/passwd" 2>/dev/null
EOF
cat >"$STUBS/chown" <<'EOF'
#!/usr/bin/env bash
echo "chown $*" >>"$FAKE_LOG"
EOF
# journalctl -u w1watch: the start line, once it's running.
cat >"$STUBS/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "journalctl $*" >>"$FAKE_LOG"
[ -f "$W1S_ROOT/.systemd/active" ] && [ -z "${FAKE_NO_START_LINE:-}" ] && \
    echo "Dec 14 16:30:00 pi w1watch[123]: 2026-12-14T16:30:00.000Z w1watch started: pins 4 17; w1_bus_master1 5 probes, w1_bus_master2 5 probes; under-voltage alarm 0"
exit 0
EOF
chmod +x "$STUBS"/*

BIN=usr/local/bin/w1watch
UNIT=etc/systemd/system/w1watch.service

fresh() {
    export W1S_ROOT="$WORK/root-$RANDOM$RANDOM" FAKE_LOG
    FAKE_LOG="$W1S_ROOT.log"; : >"$FAKE_LOG"
    mkdir -p "$W1S_ROOT/home/pi" "$W1S_ROOT/etc/systemd/system" "$W1S_ROOT/usr/local/bin"
    : >"$W1S_ROOT/etc/passwd"
    export W1S_VERIFY_TIMEOUT=2 W1S_POLL=0.1
    unset FAKE_SSH_FAIL FAKE_START_FAIL FAKE_NO_START_LINE || true
}
installed() { # as if a run had already put everything in place
    cp "$HERE/w1watch.sh" "$W1S_ROOT/$BIN"; cp "$HERE/w1watch.service" "$W1S_ROOT/$UNIT"
    echo "w1watch:x:990:990::/var/lib/w1watch:/usr/sbin/nologin" >>"$W1S_ROOT/etc/passwd"
    mkdir -p "$W1S_ROOT/.systemd"; touch "$W1S_ROOT/.systemd/enabled" "$W1S_ROOT/.systemd/active"
}
# Run it with STDIN, keeping this run's stub log apart.
go() { local input="$1"; shift; : >"$FAKE_LOG"; set +e; OUT=$(PATH="$STUBS:$PATH" "$HERE/w1watch-setup.sh" --host pi@pi.example "$@" 2>&1 <<<"$input"); RC=$?; set -e; cp "$FAKE_LOG" "$FAKE_LOG.run"; }
did() { grep -qE -- "$1" "$FAKE_LOG.run"; }
times() { grep -cE -- "$1" "$FAKE_LOG.run" || true; }

pass=0 fail=0
check() {
    local name="$1"; shift
    if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $name"; while IFS= read -r l; do echo "  | $l"; done <<<"$OUT"; fi
}
says() { grep -qE -- "$1" <<<"$OUT"; }
rc_is() { [ "$RC" -eq "$1" ]; }
not() { ! "$@"; }
same() { cmp -s "$1" "$2"; }
gone() { local f; for f; do [ ! -e "$f" ] || return 1; done; }
staged_gone() { [ -z "$(find "$W1S_ROOT/home/pi" -mindepth 1 -maxdepth 1)" ]; }
# A Pi without it: --check says what it would do, and does none of it.
fresh
go "" --check
check "check, new: ok" rc_is 0
check "check, new: the user" says 'would create the system user w1watch'
check "check, new: the script" says "would install /$BIN \(new\)"
check "check, new: the unit" says "would install /$UNIT \(new\)"
check "check, new: enable and start" says 'would enable and start w1watch'
check "check, new: changes nothing" not did 'sudo|useradd|systemctl (enable|restart|start|daemon-reload)'
check "check, new: nothing installed" [ ! -e "$W1S_ROOT/$BIN" ]
check "check, new: says it changed nothing" says 'nothing changed'
check "check, new: cleans up" staged_gone

# Declined at the prompt: nothing changes.
fresh
go "n"
check "declined: stops" rc_is 1
check "declined: says so" says 'nothing changed'
check "declined: no sudo" not did 'sudo'
check "declined: cleans up" staged_gone

# --yes: everything, in order, then it checks the service started.
fresh
go "" --yes
check "install: ok" rc_is 0
check "install: the user" did "sudo useradd --system --user-group --no-create-home --home-dir /var/lib/w1watch --shell /usr/sbin/nologin w1watch"
check "install: the script" same "$W1S_ROOT/$BIN" "$HERE/w1watch.sh"
check "install: the script is executable" test -x "$W1S_ROOT/$BIN"
check "install: the unit" same "$W1S_ROOT/$UNIT" "$HERE/w1watch.service"
check "install: owned by root" did "sudo chown root:root .*/$BIN .*/$UNIT"
check "install: daemon-reload" did 'sudo systemctl daemon-reload'
check "install: enabled" did 'sudo systemctl enable w1watch'
check "install: started once" [ "$(times 'sudo systemctl (re)?start w1watch')" -eq 1 ]
check "install: reload before start" [ "$(grep -nE 'daemon-reload' "$FAKE_LOG.run" | head -1 | cut -d: -f1)" -lt "$(grep -nE 'systemctl (re)?start w1watch' "$FAKE_LOG.run" | head -1 | cut -d: -f1)" ]
check "install: shows the start line" says 'w1watch started: pins 4 17'
check "install: done" says 'w1watch is running'
check "install: cleans up" staged_gone

# The prompt, answered yes, does the same.
fresh
go "y"
check "prompt yes: ok" rc_is 0
check "prompt yes: asked" says 'Install w1watch on pi@pi.example\? \[y/N\]'
check "prompt yes: installed" same "$W1S_ROOT/$BIN" "$HERE/w1watch.sh"

# Already in place: nothing to do, nothing touched.
fresh; installed
go "" --check
check "check, current: ok" rc_is 0
check "check, current: nothing to do" says 'nothing to do: w1watch is installed, enabled and running'
go "" --yes
check "current: ok" rc_is 0
check "current: no sudo" not did 'sudo'

# A newer script: replaced, and the service restarted once; no new user.
fresh; installed; echo "# older" >>"$W1S_ROOT/$BIN"
go "" --check
check "check, changed: says so" says "would install /$BIN \(changed\)"
check "check, changed: restart" says 'would restart w1watch'
check "check, changed: not the unit" not says "would install /$UNIT"
go "" --yes
check "changed: ok" rc_is 0
check "changed: replaced" same "$W1S_ROOT/$BIN" "$HERE/w1watch.sh"
check "changed: restarted once" [ "$(times 'sudo systemctl restart w1watch')" -eq 1 ]
check "changed: no useradd" not did 'useradd'

# Installed but stopped: started, nothing reinstalled.
fresh; installed; rm "$W1S_ROOT/.systemd/active"
go "" --check
check "check, stopped: start" says 'would start w1watch'
go "" --yes
check "stopped: ok" rc_is 0
check "stopped: started" did 'sudo systemctl (re)?start w1watch'
check "stopped: nothing installed" not did 'sudo install'

# It doesn't come up: a failure, and where to look.
fresh; export FAKE_NO_START_LINE=1
go "" --yes
check "no start line: fails" rc_is 1
check "no start line: says where to look" says 'journalctl -u w1watch'
fresh; export FAKE_START_FAIL=1
go "" --yes
check "start fails: fails" not rc_is 0
check "start fails: cleans up" staged_gone

# --remove: stopped, disabled, files gone; the data and user kept.
fresh; installed; mkdir -p "$W1S_ROOT/var/lib/w1watch/snap-x"
go "" --remove --check
check "remove check: says what" says 'would stop and disable w1watch and remove /'"$BIN"' and /'"$UNIT"
check "remove check: changes nothing" test -e "$W1S_ROOT/$BIN"
go "" --remove --yes
check "remove: ok" rc_is 0
check "remove: disabled and stopped" did 'sudo systemctl disable --now w1watch'
check "remove: files gone" gone "$W1S_ROOT/$BIN" "$W1S_ROOT/$UNIT"
check "remove: data kept" test -d "$W1S_ROOT/var/lib/w1watch/snap-x"
check "remove: says the data is kept" says 'kept /var/lib/w1watch'
fresh
go "" --remove --check
check "remove, not there: nothing to do" says 'nothing to remove'

# Can't reach the Pi.
fresh; export FAKE_SSH_FAIL=1
go "" --check
check "unreachable: fails" rc_is 1
check "unreachable: says so" says "can't reach pi@pi.example"

# Bad arguments.
fresh
go "" --bogus
check "args: unknown" rc_is 2
go "" --help
check "args: help" says 'Usage: deploy/w1watch-setup.sh'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
