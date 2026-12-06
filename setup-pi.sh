#!/usr/bin/env bash
#
# Set up a Pi to run tanktemp, so that ./deploy.sh can take over.
#
#   ./setup-pi.sh --check        read-only: say what setup would do, change nothing
#   ./setup-pi.sh                set up (says what it will do and asks before each change)
#   ./setup-pi.sh --yes          set up without asking
#   ./setup-pi.sh --config PATH  the config to install (default deploy/config.local.yaml)
#   ./setup-pi.sh --allow-unpushed  build the first install from a commit that is
#                                not pushed (or with no git remote): a warning
#   ./setup-pi.sh [opts] user@host  the Pi; without it, the one line of
#                                deploy/host (gitignored). The repo names no host.
#
# Each step runs only if it is still needed, so it is safe to re-run: on a Pi
# that is already set up it changes nothing and says so, and after a failure
# it carries on from where it stopped.
#
# sudo: the first run needs sudo with no password for anything (full sudo).
# It installs /etc/sudoers.d/tanktemp, after which ./deploy.sh, and this
# script for a config change, need no password and no full sudo. With only
# those rules, this script installs a changed config (one the Pi already has
# a version of) and restarts onto it; any other step is refused, naming it,
# before anything is done. To change the config: edit
# deploy/config.local.yaml, then ./setup-pi.sh --check, then ./setup-pi.sh.
#
# The steps, in order:
#   S. The sudo rules (with full sudo; first, so that if they are wrong
#      nothing else has changed): /etc/sudoers.d/tanktemp, root:root 0440,
#      for the deploy user, one NOPASSWD line for each command line deploy.sh
#      and a config change run with sudo, each command by its full path on
#      the Pi: systemctl restart tanktemp, systemctl daemon-reload, journalctl
#      -u tanktemp -n 30 / --since * / _SYSTEMD_INVOCATION_ID=*, the builds'
#      -check-config as tanktemp, and cat, install and cmp of the config and
#      its staged copy (~/.tanktemp-config.yaml.incoming). Checked with visudo
#      -c before it goes in, never installed if that fails. One that differs
#      is shown as a diff and replaced (asking first).
#   J. The journal, kept across reboots (with full sudo; #17; next, so that a
#      reboot for step 0 and the first start are kept): the drop-in
#      /etc/systemd/journald.conf.d/tanktemp.conf, root:root 0644, with
#      [Journal] Storage=persistent, SystemMaxUse=64M and MaxRetentionSec=1month
#      (small, to spare the SD card). Drop-ins are read in filename order
#      across /etc and /usr/lib, so it overrides a distro's numbered ones
#      (Storage=volatile, say). One that differs is shown as a diff and
#      replaced (asking first). Then /var/log/journal is made (mkdir -p, then
#      systemd-tmpfiles --create --prefix for the distro's owner, mode and
#      ACLs), systemd-journald restarted (it reads its config only when it
#      starts; services' log streams survive it) and journalctl --flush moves
#      this boot's journal from /run to disk. A drop-in that is right, with
#      nothing in /var/log/journal, has not been read yet: journald is
#      restarted, and nothing else done. A reboot would do as well as the
#      restart, but this never reboots for it.
#   0. 1-Wire (with full sudo): /boot/firmware/config.txt needs a
#      dtoverlay=w1-gpio,gpiopin=N line for each bus the config declares
#      (onewire.buses, read with tanktemp -print-w1-gpios; #10), as a set:
#      their order doesn't matter. Any that are missing are added at the end,
#      under [all] (an [all] line first if the file ends in another section),
#      the file as it was kept once as config.txt.tanktemp-backup; --check
#      shows the exact change as a diff. A line for a pin the config doesn't
#      declare is refused, named: this only ever adds to config.txt. Then, if there are fewer w1_bus_master*
#      in /sys/bus/w1/devices than overlay lines, the Pi is rebooted (asking
#      first: --yes does not ask), this waits for the buses to appear, and
#      runs itself again to carry on. If they do not appear, it stops; it
#      never reboots twice. Nothing else in config.txt is changed.
#   1. templog (a logger that reads the same probes; only one reader may run):
#      if it is active or enabled, `systemctl disable --now templog`, and the
#      command to bring it back is printed.
#   2. The tanktemp system user, if there is none: useradd --system
#      --user-group --no-create-home --home-dir /nonexistent --shell
#      /usr/sbin/nologin tanktemp. It needs no other group: the 1-Wire sysfs
#      files are world-readable.
#   3. The config: the local file is checked with this commit's tanktemp
#      -check-config (built for this machine) and, if it differs from
#      /etc/tanktemp/config.yaml on the Pi (a diff is shown), installed there
#      as root:tanktemp 0640, once the build the Pi runs has accepted it too
#      (-check-config, from stdin, as the deploy user): a build from before a
#      new key refuses the key, so setup refuses and says to deploy first.
#      Without a local file, the Pi's own is kept (and checked); with
#      neither, setup refuses. A config (or its mqtt
#      password_file) with another owner or mode is made root:tanktemp 0640.
#      If tanktemp is already running, a new config restarts it. While it
#      still runs as another user (the old layout's), this step waits for
#      the move's prompt and is done just before the restart, so the old
#      process is never left with a config it could not read again.
#   4. /opt/tanktemp, owned by the deploy user (deploy.sh uploads there
#      without sudo), mode 0755 (tanktemp runs what is there).
#   5. If no build is linked there yet:
#      - on a Pi still on the first install's layout (builds in ~/tanktemp,
#        which tanktemp cannot reach through the 0700 home), its builds and
#        .previous are copied to /opt/tanktemp, keeping their mtimes, and
#        /opt/tanktemp/tanktemp-bin linked to the build that runs now. The
#        old builds' unit files are not copied: they ran as the deploy user.
#        ~/tanktemp itself is left as it is, and the command to remove it is
#        printed.
#      - otherwise a first build: this commit (clean and pushed, as for
#        deploy.sh), built for the Pi, uploaded as
#        /opt/tanktemp/tanktemp-<timestamp>-<commit> with a sha256 check, and
#        /opt/tanktemp/tanktemp-bin pointed at it.
#      Either way the build's -check-config is run as tanktemp against the
#      Pi's config before anything else changes. An existing build is left
#      to ./deploy.sh.
#   6. /opt/tanktemp/tanktemp.service if there is none, /usr/local/bin/tanktemp
#      -> /opt/tanktemp/tanktemp-bin and /etc/systemd/system/tanktemp.service
#      -> /opt/tanktemp/tanktemp.service. Links into ~/tanktemp (the old
#      layout) are repointed; anything else already at these paths is
#      refused, not overwritten. Then systemd reloaded, the service enabled
#      and started, or restarted once if it runs as another user than
#      tanktemp (as the old layout's did), and /healthz answering for that
#      build.
#
# Exit: 0 set up (or nothing to do, or --check passed); 1 set up, but the
# service did not come up healthy; 2 a check failed or a step was declined
# (steps already agreed to stay done); 3 a step failed part way: fix it and
# re-run.
#
# Tests: ./deploy_test.sh (runs everything here against stubs).
set -euo pipefail

usage() { sed -n '3,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//p;}' "$0"; }

ORIG_ARGS=("$@") ORIG_PWD=$PWD
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
CHECK=0 YES=0 ALLOW_UNPUSHED=0 REMOTE="" CONFIG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --check) CHECK=1 ;;
        --yes | -y) YES=1 ;;
        --allow-unpushed) ALLOW_UNPUSHED=1 ;;
        --config)
            [ $# -ge 2 ] || { echo "--config needs a path" >&2; exit 2; }
            CONFIG="$2"
            shift ;;
        --config=*) CONFIG="${1#--config=}" ;;
        --w1-gpios | --w1-gpios=*)
            echo "--w1-gpios is gone: the 1-Wire bus pins are declared in the config, as onewire.buses (e.g. buses: [{gpio: 4}, {gpio: 17}]), and setup-pi.sh reads them from there (#10)" >&2
            exit 2 ;;
        -h | --help) usage; exit 0 ;;
        -*) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
        *) [ -z "$REMOTE" ] || { echo "only one host, please" >&2; exit 2; }; REMOTE="$1" ;;
    esac
    shift
done
# --config is relative to where this was run from.
CONFIG_GIVEN=0
if [ -n "$CONFIG" ]; then
    CONFIG_GIVEN=1
    case "$CONFIG" in /*) ;; *) CONFIG="$PWD/$CONFIG" ;; esac
fi

cd "$(dirname "${BASH_SOURCE[0]}")"
ACTION=setup
# shellcheck source-path=SCRIPTDIR source=deploy/lib.sh
source deploy/lib.sh
need_remote
[ -n "$CONFIG" ] || CONFIG=deploy/config.local.yaml

stopped() { printf '\nFAILED: %s\nSetup stopped part way. Fix that and re-run: it carries on from here.\n' "$*" >&2; exit 3; }
# shellcheck disable=SC2317,SC2329 # upload_build calls it by name
upload_failed() { stopped "$1 failed"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# --------------------------------------------------------------------------
# What is there already. Read-only, locally and on the Pi.

require_tools

say "checking $REMOTE"
# readlink, or MISSING, or ELSE for something there that is not a symlink.
link_or() { echo "readlink $1 || { [ -e $1 ] && echo ELSE || echo MISSING; }"; }
# state UNIT: is-enabled (not-found if there is no such unit), then is-active.
state() { echo "e=\$(systemctl is-enabled $1 2>/dev/null) || true; echo \"\${e:-not-found}\"; systemctl is-active $1 || true"; }
# perms PATH: owner:group mode, or MISSING.
perms() { echo "if [ -e $1 ]; then stat -c '%U:%G %a' $1; else echo MISSING; fi"; }
# W1_ODD: an awk program listing the 1-Wire lines in config.txt this
# script can't read (review on #11): a dtoverlay=w1-gpio under a filter
# section other than [all] (it applies only on some Pis, or none), and any
# dtparam=gpiopin= (the overlay's pin set on a line of its own). One line,
# "LINE: text (in [section]); ...", empty when there are none (after the
# w1: it is sent with).
# shellcheck disable=SC2016 # an awk program, run on the Pi
W1_ODD='/^[[:space:]]*\[/ { sec = $1 } /^[[:space:]]*dtoverlay=w1-gpio/ && sec != "" && sec != "[all]" { printf "%d: %s (in %s); ", NR, $0, sec } /^[[:space:]]*dtparam=gpiopin/ { printf "%d: %s; ", NR, $0 } END { print "" }'
facts=$(r "uname -m
echo \$HOME
id -un
id -gn
$(sudo_probe)
if [ -r $BOOT_CONFIG ]; then grep '^[[:space:]]*dtoverlay=w1-gpio' $BOOT_CONFIG | sed -e 's/.*gpiopin=\\([0-9]*\\).*/\\1/' -e t -e 's/.*/4/' | tr '\\n' ' '; echo; else echo UNREADABLE; fi
ls -d $W1_DEVICES/w1_bus_master* 2>/dev/null | wc -l
id -gn $SVC_USER 2>/dev/null || echo NONE
$(perms "$PI_DIR")
[ -f $PI_DIR/$SERVICE.service ] && echo yes || echo no
$(link_or "$PI_DIR/$LINK")
$(link_or "\$HOME/$OLD_PI_DIR/$LINK")
ls -1 \$HOME/$OLD_PI_DIR 2>/dev/null | grep -c '^$SERVICE-2' || true
$(link_or "$BIN_LINK")
$(link_or "$UNIT_LINK")
$(state "$SERVICE")
v=\$(systemctl show -p NeedDaemonReload --value $SERVICE 2>/dev/null) || true; echo \"\${v:-no}\"
pid=\$(systemctl show -p MainPID --value $SERVICE 2>/dev/null) || true
if [ \"\${pid:-0}\" -gt 0 ] 2>/dev/null; then u=\$(ps -o user:32= -p \$pid) || true; echo \${u:-NONE}; else echo NONE; fi
$(state templog)
$(perms "$CONFIG_PATH")
[ -e $SUDOERS ] && echo yes || echo no
getent group gpio >/dev/null 2>&1 && echo gpio-yes || echo gpio-no
for c in $SUDO_CMDS; do p=\$(PATH=$SUDO_PATH command -v \$c) || p=MISSING; printf '%s=%s ' \$c \"\$p\"; done; echo
[ -f $JOURNALD_CONF ] && echo yes || echo no
if [ -d $JOURNAL_DIR ]; then [ -n \"\$(ls -A $JOURNAL_DIR)\" ] && echo used || echo empty; else echo MISSING; fi
printf w1:; if [ -r $BOOT_CONFIG ]; then awk '$W1_ODD' $BOOT_CONFIG; else echo; fi") || refuse "cannot ssh to $REMOTE"
{
    read -r remote_arch
    read -r pi_home
    read -r deploy_user
    read -r deploy_group
    read -r sudo_answer
    read -r overlays
    read -r masters
    read -r user_group
    read -r dir_perms
    read -r have_unit
    read -r build
    read -r old_build
    read -r old_builds
    read -r bin_link
    read -r unit_link
    read -r enabled
    read -r active
    read -r need_reload
    read -r running_as
    read -r templog_enabled
    read -r templog_active
    read -r config_perms
    read -r have_sudoers
    read -r gpio_group
    read -r sudo_paths
    read -r have_journald
    read -r journal_dir
    read -r w1_odd
} <<<"$facts"
w1_odd="${w1_odd#w1:}" # never an empty last line, which read would take as the end
pi_has_config=no
[ "$config_perms" = MISSING ] || pi_has_config=yes

goarch_for "$remote_arch" || refuse "$REMOTE is '$remote_arch', which this script does not build for"
[ "$gpio_group" = gpio-yes ] || refuse "$REMOTE has no gpio group: the unit runs tanktemp with SupplementaryGroups=gpio (for the water meter's GPIO line), and without that group systemd cannot start it at all. Raspberry Pi OS makes it; create it (groupadd --system gpio) first"
need_sudo "$sudo_answer"
info "arch $remote_arch, $SERVICE $active$([ "$running_as" = NONE ] || echo " as $running_as")"

# The service user: made here, or there already with its own group.
case "$user_group" in
    NONE | "$SVC_USER") ;;
    *) refuse "the $SVC_USER user on $REMOTE exists but its group is $user_group, not $SVC_USER; fix that by hand first" ;;
esac

# The builds: in PI_DIR, or (the first install's layout) in ~/OLD_PI_DIR, to
# be copied over, or neither, for a first build.
old_dir="$pi_home/$OLD_PI_DIR"
[ "$build" != ELSE ] || refuse "$PI_DIR/$LINK on $REMOTE is not a symlink; move it aside first"
migrate=0
if [ "$build" = MISSING ]; then
    case "$old_build" in
        MISSING) ;;
        ELSE) refuse "$old_dir/$LINK on $REMOTE is not a symlink; move it aside first" ;;
        */*) refuse "$old_dir/$LINK on $REMOTE points at $old_build, not a build beside it; move it aside first" ;;
        *) migrate=1 ;;
    esac
fi
old_builds="${old_builds//[[:space:]]/}"
leftover=""
if [ "$old_build" != MISSING ] || [ "${old_builds:-0}" -gt 0 ]; then
    leftover="$old_dir is left as it is (${old_builds:-0} build(s), from before $PI_DIR); nothing runs from it once $SERVICE runs from $PI_DIR. To remove it: rm -rf $old_dir"
fi

want_bin="$PI_DIR/$LINK"
want_unit="$PI_DIR/$SERVICE.service"
for pair in "$BIN_LINK|$bin_link|$want_bin|$old_dir/$LINK" "$UNIT_LINK|$unit_link|$want_unit|$old_dir/$SERVICE.service"; do
    IFS='|' read -r path is want old <<<"$pair"
    case "$is" in
        MISSING | "$want" | "$old") ;;
        ELSE) refuse "$path on $REMOTE is not a symlink; move it aside first" ;;
        *) refuse "$path on $REMOTE points at $is, not $want; move it aside first" ;;
    esac
done

TEMPLOG_BACK="sudo systemctl enable --now templog"
templog_on=0
if [ "$templog_active" = active ] || [ "${templog_enabled#enabled}" != "$templog_enabled" ]; then
    templog_on=1
    info "templog is $templog_active and $templog_enabled: it reads the same probes, and only one reader may run"
fi

# The config: validated here with this commit's tanktemp, whichever is used.
config_check() { # FILE: run -check-config on FILE here; refuse if it fails.
    local out
    [ -n "${HOST_BIN:-}" ] || build_host
    out=$("$HOST_BIN" -check-config -config "$1" 2>&1) || refuse "$2 is not a valid config. tanktemp says:
$out"
    info "$out"
}
CONFIG_CHANGE=0
if [ "$pi_has_config" = yes ]; then
    r "sudo cat $CONFIG_PATH" >"$TMP/pi-config.yaml" || refuse "cannot read $CONFIG_PATH on $REMOTE"
fi
USED_CONFIG="$TMP/pi-config.yaml"
if [ -f "$CONFIG" ]; then
    USED_CONFIG="$CONFIG"
    say "checking $CONFIG"
    config_check "$CONFIG" "$CONFIG"
    if [ "$pi_has_config" = yes ] && cmp -s "$TMP/pi-config.yaml" "$CONFIG"; then
        info "$CONFIG_PATH on $REMOTE is the same"
    else
        CONFIG_CHANGE=1
        if [ "$pi_has_config" = yes ]; then
            info "it differs from $CONFIG_PATH on $REMOTE:"
            diff -u -L "$REMOTE:$CONFIG_PATH" -L "$CONFIG" "$TMP/pi-config.yaml" "$CONFIG" | sed 's/^/        /' || true
        else
            info "$REMOTE has no $CONFIG_PATH yet"
        fi
    fi
elif [ $CONFIG_GIVEN -eq 1 ]; then
    refuse "--config $CONFIG: no such file"
elif [ "$pi_has_config" = yes ]; then
    say "no $CONFIG here: keeping $CONFIG_PATH on $REMOTE"
    config_check "$TMP/pi-config.yaml" "$CONFIG_PATH on $REMOTE"
else
    refuse "no config: $REMOTE has no $CONFIG_PATH and there is no $CONFIG here (copy deploy/config.example.yaml to it, or give --config PATH)"
fi

# A new config must suit the build the Pi will restart onto, not only this
# commit's (review on #11): a build from before a new key refuses it, and
# its restart would then fail. So the installed build checks it too, read
# from stdin as the deploy user (the builds are 0755; no sudo, nothing
# staged), before anything changes. On a first install the build is this
# commit's, already checked.
if [ $CONFIG_CHANGE -eq 1 ] && [ "$build" != MISSING ] && [ $migrate -eq 0 ]; then
    # shellcheck disable=SC2029 # PI_DIR and LINK are this script's, expanded here
    pi_out=$(ssh "${SSHOPTS[@]}" "$REMOTE" "$PI_DIR/$LINK -check-config -config /dev/stdin" <"$CONFIG" 2>&1) ||
        refuse "the build $REMOTE runs ($build) rejects $CONFIG, so restarting it onto that would fail. Deploy this commit first (./deploy.sh), then run this again. It says:
$pi_out"
    info "and $build, which $REMOTE runs, accepts it"
fi

# 1-Wire: the overlay line for each bus the config declares, in config.txt,
# and a bus master for each line. overlays is the GPIOs of the lines there
# (no gpiopin= is GPIO4). The pins come from the config just checked, as
# tanktemp reads it (#10).
w1_out=$("$HOST_BIN" -print-w1-gpios -config "$USED_CONFIG" 2>&1) || {
    rc=$?
    [ $rc -eq 2 ] && refuse "$USED_CONFIG declares no 1-Wire buses, so this can't tell which dtoverlay=w1-gpio lines $BOOT_CONFIG needs: add onewire.buses to it, e.g. buses: [{gpio: 4}, {gpio: 17}]"
    refuse "tanktemp -print-w1-gpios failed ($rc): $w1_out"
}
[[ "$w1_out" =~ ^[0-9]+(,[0-9]+)*$ ]] || refuse "tanktemp -print-w1-gpios gave '$w1_out', not GPIO numbers separated by commas"
IFS=, read -r -a W1_PINS <<<"$w1_out"
masters="${masters//[[:space:]]/}"
[ "$overlays" != UNREADABLE ] || refuse "cannot read $BOOT_CONFIG on $REMOTE to check for dtoverlay=w1-gpio"
[ -z "${w1_odd// /}" ] || refuse "$BOOT_CONFIG on $REMOTE has 1-Wire line(s) this script can't read, so it can't tell which buses are set up: ${w1_odd%; }. It understands plain dtoverlay=w1-gpio[,gpiopin=N] lines, outside any section or under [all]: rewrite them that way by hand"
read -r -a have_pins <<<"$overlays"
for p in ${have_pins[@]+"${have_pins[@]}"}; do
    case " ${W1_PINS[*]} " in
        *" $p "*) ;;
        *) refuse "$BOOT_CONFIG on $REMOTE has dtoverlay=w1-gpio,gpiopin=$p, a 1-Wire bus on GPIO $p, but $USED_CONFIG declares only GPIO ${W1_PINS[*]}: declare it in onewire.buses, or remove the line by hand (this script never removes anything from $BOOT_CONFIG)" ;;
    esac
done
W1_ADD=()
for p in "${W1_PINS[@]}"; do
    case " ${have_pins[*]-} ${W1_ADD[*]-} " in *" $p "*) ;; *) W1_ADD+=("$p") ;; esac
done
want_buses=${#W1_PINS[@]}
W1_REBOOT=0
if [ ${#W1_ADD[@]} -gt 0 ] || [ "${masters:-0}" -lt "$want_buses" ]; then
    W1_REBOOT=1
    [ "${SETUP_PI_REBOOTED:-0}" != 1 ] || refuse "after the reboot $W1_DEVICES has ${masters:-0} w1_bus_master*, not $want_buses: check the dtoverlay=w1-gpio line(s) in $BOOT_CONFIG"
    info "1-Wire: overlay line(s) for GPIO ${have_pins[*]:-none}, ${masters:-0} bus master(s); the config declares GPIO ${W1_PINS[*]}"
else
    info "1-Wire: ${#have_pins[@]} dtoverlay=w1-gpio line(s), as the config declares, and $masters bus master(s)"
fi
# W1_APPEND FILE PIN...: what goes on the end of config.txt for PINs. The
# same script makes --check's diff (on a copy here) and the edit itself.
read -r -d '' W1_APPEND <<'EOS' || true
f="$1"
shift
[ -z "$(tail -c1 "$f")" ] || echo
[ "$(grep '^\[' "$f" | tail -1)" = '[all]' ] || echo '[all]'
echo '# 1-Wire buses for tanktemp (added by setup-pi.sh)'
for p in "$@"; do echo "dtoverlay=w1-gpio,gpiopin=$p"; done
EOS
if [ ${#W1_ADD[@]} -gt 0 ]; then
    r "cat $BOOT_CONFIG" >"$TMP/config.txt" || refuse "cannot read $BOOT_CONFIG on $REMOTE"
    { cat "$TMP/config.txt"; bash -c "$W1_APPEND" _ "$TMP/config.txt" "${W1_ADD[@]}"; } >"$TMP/config.txt.new"
    info "$BOOT_CONFIG would change:"
    diff -u -L "$REMOTE:$BOOT_CONFIG" -L "$REMOTE:$BOOT_CONFIG (after)" "$TMP/config.txt" "$TMP/config.txt.new" | sed 's/^/        /' || true
fi

# The deploy user's sudo rules: made here for this Pi and compared with the
# installed ones, which only full sudo can read (or replace). With only the
# rules themselves, need_sudo has seen they allow all they should.
SUDOERS_CHANGE=0 # 1: install them, 2: replace them
if [ "$SUDO_MODE" = full ]; then
    [[ "$deploy_user" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || refuse "the deploy user '$deploy_user' is not a name this script will put in $SUDOERS"
    [[ "$pi_home" =~ ^/[A-Za-z0-9_./-]+$ ]] || refuse "the deploy user's home '$pi_home' has characters sudoers would read specially; not making $SUDOERS"
    read -r -a cmd_paths <<<"$sudo_paths"
    for pair in "${cmd_paths[@]}"; do
        case "${pair#*=}" in
            /*) ;;
            *) refuse "cannot find ${pair%%=*} on $REMOTE (looked in $SUDO_PATH), for $SUDOERS" ;;
        esac
    done
    sudoers_fragment "$deploy_user" "$pi_home" "${cmd_paths[@]}" >"$TMP/sudoers" || refuse "cannot make $SUDOERS: a command's path is missing"
    if [ "$have_sudoers" = yes ]; then
        r "sudo cat $SUDOERS" >"$TMP/pi-sudoers" || refuse "cannot read $SUDOERS on $REMOTE"
        if cmp -s "$TMP/pi-sudoers" "$TMP/sudoers"; then
            info "$SUDOERS on $REMOTE is as it should be"
        else
            SUDOERS_CHANGE=2
            info "$SUDOERS on $REMOTE differs from what setup makes:"
            diff -u -L "$REMOTE:$SUDOERS" -L "setup-pi.sh's" "$TMP/pi-sudoers" "$TMP/sudoers" | sed 's/^/        /' || true
        fi
    else
        SUDOERS_CHANGE=1
    fi
fi

# The journal, kept across reboots (#17): the drop-in made here, compared with
# the Pi's (0644, readable without sudo), and journald writing to JOURNAL_DIR,
# which it does once it has read a drop-in with Storage=persistent. A drop-in
# that is right with nothing in JOURNAL_DIR is one journald has not read
# yet (a run stopped before the restart): it needs only the restart.
journald_drop_in() {
    cat <<EOF
# Managed by $SERVICE's setup-pi.sh: do not edit, the next run replaces it.
# Keep the journal across reboots, capped to spare the SD card.
[Journal]
Storage=persistent
SystemMaxUse=64M
MaxRetentionSec=1month
EOF
}
journald_drop_in >"$TMP/journald.conf"
JOURNALD_CHANGE=0 JOURNALD_RESTART=0 # change: 1 install, 2 replace
if [ "$have_journald" = yes ]; then
    r "cat $JOURNALD_CONF" >"$TMP/pi-journald.conf" || refuse "cannot read $JOURNALD_CONF on $REMOTE"
    if cmp -s "$TMP/pi-journald.conf" "$TMP/journald.conf"; then
        info "$JOURNALD_CONF on $REMOTE is as it should be"
    else
        JOURNALD_CHANGE=2
        info "$JOURNALD_CONF on $REMOTE differs from what setup makes:"
        diff -u -L "$REMOTE:$JOURNALD_CONF" -L "setup-pi.sh's" "$TMP/pi-journald.conf" "$TMP/journald.conf" | sed 's/^/        /' || true
    fi
else
    JOURNALD_CHANGE=1
    info "the journal on $REMOTE is not kept across reboots: there is no $JOURNALD_CONF"
fi
if [ $JOURNALD_CHANGE -ne 0 ] || [ "$journal_dir" != used ]; then
    JOURNALD_RESTART=1
    [ $JOURNALD_CHANGE -ne 0 ] || info "journald has not picked up $JOURNALD_CONF: $JOURNAL_DIR is $([ "$journal_dir" = MISSING ] && echo missing || echo empty)"
fi

# Who may read what: the config and its password_file, root:SVC_USER 0640.
SECRET_PERMS="root:$SVC_USER 640"
fix_perms=() # paths to chown root:SVC_USER and chmod 0640
[ $CONFIG_CHANGE -eq 1 ] || [ "$config_perms" = "$SECRET_PERMS" ] || fix_perms+=("$CONFIG_PATH|$config_perms")
pw_file=$(sed -n 's/^[[:space:]]*password_file:[[:space:]]*//p' "$USED_CONFIG" | head -1 | sed -e 's/[[:space:]]*#.*//' -e "s/^[\"']//" -e "s/[\"']\$//")
if [ -n "$pw_file" ]; then
    pw_perms=$(r "$(perms "$pw_file")") || refuse "cannot ssh to $REMOTE"
    if [ "$pw_perms" = MISSING ]; then
        warn "the config's password_file $pw_file is not on $REMOTE; put it there, root:$SVC_USER 0640"
    elif [ "$pw_perms" != "$SECRET_PERMS" ]; then
        fix_perms+=("$pw_file|$pw_perms")
    fi
fi

# The first build, named by its commit, as deploy.sh's are.
if [ "$build" = MISSING ] && [ $migrate -eq 0 ]; then
    say "checking the commit"
    check_commit
fi

todo=()
if [ $SUDOERS_CHANGE -ne 0 ]; then
    todo+=("$([ $SUDOERS_CHANGE -eq 1 ] && echo install || echo replace) $SUDOERS: sudo rules for $deploy_user scoped to what ./deploy.sh and config changes run, with no password (checked with visudo first)")
fi
JOURNALD_RESTART_TODO="create $JOURNAL_DIR, restart systemd-journald to read $JOURNALD_CONF, and flush this boot's journal to disk"
if [ $JOURNALD_CHANGE -ne 0 ]; then
    todo+=("$([ $JOURNALD_CHANGE -eq 1 ] && echo install || echo replace) $JOURNALD_CONF, to keep the journal across reboots (Storage=persistent, SystemMaxUse=64M, MaxRetentionSec=1month); then $JOURNALD_RESTART_TODO")
elif [ $JOURNALD_RESTART -eq 1 ]; then
    todo+=("$JOURNALD_RESTART_TODO")
fi
W1_LINES=""
for p in ${W1_ADD[@]+"${W1_ADD[@]}"}; do W1_LINES="$W1_LINES${W1_LINES:+; }dtoverlay=w1-gpio,gpiopin=$p"; done
[ ${#W1_ADD[@]} -eq 0 ] || todo+=("add to $BOOT_CONFIG, under [all]: $W1_LINES (the file as it is now kept as $BOOT_CONFIG.tanktemp-backup)")
[ $W1_REBOOT -eq 0 ] || todo+=("reboot $REMOTE to load the 1-Wire overlay, wait for $want_buses bus master(s), then carry on with the rest")
[ $templog_on -eq 0 ] || todo+=("stop and disable templog (to bring it back: $TEMPLOG_BACK)")
[ "$user_group" != NONE ] || todo+=("create the $SVC_USER system user (no home, no login shell)")
CONFIG_TODO="install $CONFIG as $CONFIG_PATH (root:$SVC_USER 0640)"
[ $CONFIG_CHANGE -eq 0 ] || todo+=("$CONFIG_TODO")
for fp in ${fix_perms[@]+"${fix_perms[@]}"}; do
    todo+=("make ${fp%%|*} root:$SVC_USER 0640 (it is ${fp#*|})")
done
install=()
want_dir="$deploy_user:$deploy_group 755"
if [ "$dir_perms" = MISSING ]; then
    install+=("create $PI_DIR ($deploy_user:$deploy_group 0755)")
elif [ "$dir_perms" != "$want_dir" ]; then
    install+=("make $PI_DIR $deploy_user:$deploy_group 0755 (it is $dir_perms)")
fi
if [ $migrate -eq 1 ]; then
    install+=("copy the ${old_builds:-0} build(s) in $old_dir to $PI_DIR (and .previous, for --rollback)")
    install+=("link $PI_DIR/$LINK to $old_build, the build running now, and check it accepts $CONFIG_PATH as $SVC_USER")
elif [ "$build" = MISSING ]; then
    install+=("build $VERSION for $remote_arch, upload it, check it accepts $CONFIG_PATH as $SVC_USER and link $PI_DIR/$LINK to it")
fi
[ "$have_unit" = yes ] || install+=("install the unit file as $PI_DIR/$SERVICE.service")
for pair in "$BIN_LINK|$bin_link|$want_bin" "$UNIT_LINK|$unit_link|$want_unit"; do
    IFS='|' read -r path is want <<<"$pair"
    case "$is" in
        "$want") ;;
        MISSING) install+=("link $path -> $want") ;;
        *) install+=("link $path -> $want (now $is)") ;;
    esac
done
reload=0
if [ "$unit_link" != "$want_unit" ] || [ "$have_unit" != yes ] || [ "$need_reload" = yes ]; then
    reload=1
    [ "$unit_link" != "$want_unit" ] || [ "$have_unit" != yes ] ||
        install+=("reload systemd (it has not loaded $SERVICE.service as it is now)")
fi
[ "$enabled" = enabled ] || install+=("enable $SERVICE")
start=0 RESTART_TODO=""
if [ "$active" != active ] || { [ "$build" = MISSING ] && [ $migrate -eq 0 ]; }; then
    start=1
    install+=("start $SERVICE and wait for /healthz to answer for it")
elif [ "$running_as" != "$SVC_USER" ]; then
    start=2
    install+=("restart $SERVICE as $SVC_USER (it runs as $running_as now) and wait for /healthz")
elif [ $CONFIG_CHANGE -eq 1 ]; then
    start=2
    RESTART_TODO="restart $SERVICE onto the new config and wait for /healthz"
    install+=("$RESTART_TODO")
fi
todo+=(${install[@]+"${install[@]}"})

# With only the scoped rules, setup can install a config that the Pi has one
# of already and restart onto it, and nothing else: anything more is refused
# here, before any of it is done.
if [ "$SUDO_MODE" = scoped ]; then
    full=()
    for t in ${todo[@]+"${todo[@]}"}; do
        if [ "$t" = "$RESTART_TODO" ] || { [ "$t" = "$CONFIG_TODO" ] && [ "$pi_has_config" = yes ]; }; then
            continue
        fi
        full+=("$t")
    done
    if [ ${#full[@]} -gt 0 ]; then
        why="sudo on $REMOTE allows only the scoped rules in $SUDOERS, and these steps need full sudo: $(printf '%s; ' "${full[@]}")so run ./setup-pi.sh once while sudo on $REMOTE needs no password"
        if [ "$CHECK" -eq 1 ]; then would_refuse "$why"; else refuse "$why"; fi
    fi
fi

if [ ${#todo[@]} -eq 0 ] && [ ${#PROBLEMS[@]} -eq 0 ]; then
    [ -z "$leftover" ] || info "$leftover"
    say "$REMOTE is already set up: nothing to do (./deploy.sh from here)"
    exit 0
fi

echo
if [ "$CHECK" -eq 1 ] && [ ${#PROBLEMS[@]} -gt 0 ]; then
    say "check failed. Setup would refuse:"
    for problem in "${PROBLEMS[@]}"; do info "$problem"; done
    info "otherwise it would:"
    for t in "${todo[@]}"; do info "  $t"; done
    exit 2
fi
say "$([ "$CHECK" -eq 1 ] && echo "check passed. Setup would" || echo "setup will"):"
for t in "${todo[@]}"; do info "$t"; done
[ -z "$leftover" ] || info "($leftover)"
[ "$CHECK" -eq 0 ] || exit 0

# Everything that can fail here before a change does: the tests and the build.
if [ "$build" = MISSING ] && [ $migrate -eq 0 ]; then
    vet_and_test
    build_for "$VERSION" "$remote_arch"
fi

# --------------------------------------------------------------------------
# Each step only if needed, each asked for. From here a failure stops with
# exit 3, and a "no" with exit 2, keeping what is done.

# The sudo rules first: if visudo rejects them, nothing else has changed.
# They go in beside the old ones under a name with a dot, which sudo does
# not read, then are checked there as root:root 0440 and moved into place.
if [ $SUDOERS_CHANGE -ne 0 ]; then
    confirm "$([ $SUDOERS_CHANGE -eq 1 ] && echo Install || echo Replace) $SUDOERS on $REMOTE, as above?"
    say "installing $SUDOERS"
    sudoers_stage=".$SERVICE-sudoers.incoming"
    sudoers_tmp="$(dirname "$SUDOERS")/.$SERVICE.incoming"
    rsync -e "ssh ${SSHOPTS[*]}" "$TMP/sudoers" "$REMOTE:$sudoers_stage" || stopped "uploading $SUDOERS failed"
    r "sudo install -m 0440 -o root -g root ~/$sudoers_stage $sudoers_tmp; rc=\$?; rm -f ~/$sudoers_stage; exit \$rc" ||
        stopped "staging $SUDOERS failed"
    if ! visudo_out=$(r "sudo visudo -c -f $sudoers_tmp 2>&1"); then
        r "sudo rm -f $sudoers_tmp" || warn "could not remove $sudoers_tmp from $REMOTE (sudo ignores it)"
        refuse "visudo rejects the $SUDOERS setup-pi.sh made, so it was not installed (a bug here). visudo says:
$visudo_out"
    fi
    r "sudo mv -f $sudoers_tmp $SUDOERS" || stopped "moving $SUDOERS into place failed"
    CHANGED=1
    info "$SUDOERS installed: ./deploy.sh and config changes need no password from here"
fi

# The journal next, so that what follows (a reboot for 1-Wire, the first
# start) is kept. journald reads its config only when it starts, so it is
# restarted; services' log streams survive that (journald keeps them in
# systemd's fd store). The restart opens a journal in JOURNAL_DIR, and
# journalctl --flush moves this boot's, so far in /run, into it.
if [ $JOURNALD_RESTART -eq 1 ]; then
    if [ $JOURNALD_CHANGE -ne 0 ]; then
        confirm "$([ $JOURNALD_CHANGE -eq 1 ] && echo Install || echo Replace) $JOURNALD_CONF on $REMOTE and restart systemd-journald, as above?"
        say "installing $JOURNALD_CONF"
        rsync -e "ssh ${SSHOPTS[*]}" "$TMP/journald.conf" "$REMOTE:$JOURNALD_STAGE" || stopped "uploading $JOURNALD_CONF failed"
        r "sudo install -d -m 0755 $(dirname "$JOURNALD_CONF") && sudo install -m 0644 -o root -g root ~/$JOURNALD_STAGE $JOURNALD_CONF; rc=\$?; rm -f ~/$JOURNALD_STAGE; exit \$rc" ||
            stopped "installing $JOURNALD_CONF failed"
        CHANGED=1
    else
        confirm "Restart systemd-journald on $REMOTE, so it reads $JOURNALD_CONF?"
    fi
    say "restarting systemd-journald"
    # systemd-tmpfiles gives JOURNAL_DIR the distro's owner, mode and ACLs.
    r "sudo mkdir -p $JOURNAL_DIR && sudo systemd-tmpfiles --create --prefix $JOURNAL_DIR" || stopped "creating $JOURNAL_DIR failed"
    CHANGED=1
    r "sudo systemctl restart systemd-journald" || stopped "restarting systemd-journald failed: sudo systemctl status systemd-journald on $REMOTE says why"
    r "sudo journalctl --flush" || stopped "journalctl --flush failed"
    info "the journal is kept in $JOURNAL_DIR from here"
fi

# 1-Wire: the overlay lines appended (the file as it was kept once), then a
# reboot to load them, then this script again, from the start.
if [ ${#W1_ADD[@]} -gt 0 ]; then
    confirm "Add $W1_LINES to $BOOT_CONFIG on $REMOTE?"
    say "adding the 1-Wire overlay line(s) to $BOOT_CONFIG"
    # shellcheck disable=SC2016 # expanded on the Pi, by that bash
    W1_EDIT='f="$1"; shift; [ -e "$f.tanktemp-backup" ] || sudo cp -p "$f" "$f.tanktemp-backup" || exit 1; bash -c "$W1_APPEND" _ "$f" "$@" | sudo tee -a "$f" >/dev/null && sync'
    r "W1_APPEND=$(printf %q "$W1_APPEND") bash -c $(printf %q "$W1_EDIT") _ $BOOT_CONFIG ${W1_ADD[*]}" || stopped "editing $BOOT_CONFIG failed (the old file is $BOOT_CONFIG.tanktemp-backup)"
fi
if [ $W1_REBOOT -eq 1 ]; then
    confirm "Reboot $REMOTE now, to load the 1-Wire overlay? (setup carries on once it is back)"
    say "rebooting $REMOTE"
    r "sudo reboot" >/dev/null 2>&1 || true # the connection drops as it goes down
    deadline=$((SECONDS + REBOOT_TIMEOUT))
    while :; do
        n=$(r "ls -d $W1_DEVICES/w1_bus_master* 2>/dev/null | wc -l" 2>/dev/null) || n=0
        n="${n//[[:space:]]/}"
        [ "${n:-0}" -lt "$want_buses" ] || break
        [ $SECONDS -lt $deadline ] || stopped "$REMOTE did not come back with $want_buses w1_bus_master* in $W1_DEVICES within ${REBOOT_TIMEOUT}s: check that it booted, and the dtoverlay=w1-gpio line(s) in $BOOT_CONFIG"
        sleep "$POLL"
    done
    say "$REMOTE is back, with $n bus master(s): carrying on"
    cd "$ORIG_PWD"
    SETUP_PI_REBOOTED=1 exec bash "$SELF" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
fi

if [ $templog_on -eq 1 ]; then
    confirm "Stop and disable templog on $REMOTE (sudo systemctl disable --now templog)?"
    say "stopping templog"
    r "sudo systemctl disable --now templog" || stopped "cannot stop templog"
    CHANGED=1
    info "templog is stopped and disabled. To bring it back: $TEMPLOG_BACK"
fi

if [ "$user_group" = NONE ]; then
    confirm "Create the $SVC_USER system user on $REMOTE?"
    say "creating the $SVC_USER user"
    r "id $SVC_USER >/dev/null 2>&1 || sudo useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin $SVC_USER" ||
        stopped "cannot create the $SVC_USER user"
    CHANGED=1
fi

# While tanktemp still runs as another user (the old layout's), a config
# made root:SVC_USER 0640 is one it could not read again if it restarted.
# So then the config is changed only once the move is agreed to, just before
# the restart, and under the same prompt.
config_work=0 defer=0
[ $CONFIG_CHANGE -eq 0 ] && [ ${#fix_perms[@]} -eq 0 ] || config_work=1
[ "$active" != active ] || [ "$running_as" = "$SVC_USER" ] || [ "$running_as" = NONE ] || defer=$config_work

# install_config: step 3, installing the config and setting its (and the
# password_file's) owner and mode.
install_config() {
    if [ $CONFIG_CHANGE -eq 1 ]; then
        say "installing $CONFIG_PATH"
        # Staged in the deploy user's home (0700): it may hold secrets.
        # The sudo rules allow exactly these install and cmp command lines.
        stage="$CONFIG_STAGE"
        rsync -e "ssh ${SSHOPTS[*]}" "$CONFIG" "$REMOTE:$stage" || stopped "uploading the config failed"
        r "{ [ -d \"\$(dirname $CONFIG_PATH)\" ] || sudo install -d -m 0755 \"\$(dirname $CONFIG_PATH)\"; } &&
            sudo install -o root -g $SVC_USER -m 0640 ~/$stage $CONFIG_PATH &&
            sudo cmp -s ~/$stage $CONFIG_PATH && rm -f ~/$stage" ||
            stopped "installing $CONFIG_PATH failed"
        CHANGED=1
    fi
    for fp in ${fix_perms[@]+"${fix_perms[@]}"}; do
        f="${fp%%|*}"
        say "making $f root:$SVC_USER 0640"
        r "sudo chown root:$SVC_USER $f && sudo chmod 0640 $f" || stopped "cannot change the owner of $f"
        CHANGED=1
    done
}

if [ $config_work -eq 1 ] && [ $defer -eq 0 ]; then
    if [ $CONFIG_CHANGE -eq 1 ]; then
        confirm "Install $CONFIG as $CONFIG_PATH on $REMOTE (root:$SVC_USER 0640)$([ ${#fix_perms[@]} -eq 0 ] || echo ", and the rest as above")?"
    else
        confirm "Make the files above root:$SVC_USER 0640 on $REMOTE, so $SVC_USER can read them?"
    fi
    install_config
fi

[ ${#install[@]} -gt 0 ] || { say "$REMOTE is set up"; exit 0; }
if [ $defer -eq 1 ]; then
    if [ $migrate -eq 1 ]; then
        confirm "Make the config readable by $SVC_USER, move $SERVICE on $REMOTE to $PI_DIR and run it as $SVC_USER, as above (one restart)?"
    else
        confirm "Make the config readable by $SVC_USER and restart $SERVICE on $REMOTE as $SVC_USER, as above?"
    fi
    install_config
elif [ $start -eq 2 ] && [ ${#install[@]} -eq 1 ] && [ $CONFIG_CHANGE -eq 1 ]; then
    confirm "Restart $SERVICE on $REMOTE onto the new config?"
elif [ $migrate -eq 1 ]; then
    confirm "Move $SERVICE on $REMOTE to $PI_DIR and run it as $SVC_USER, as above (one restart)?"
else
    confirm "Install and start $SERVICE on $REMOTE as above?"
fi

if [ "$dir_perms" != "$want_dir" ]; then
    say "$([ "$dir_perms" = MISSING ] && echo creating || echo fixing) $PI_DIR"
    r "sudo install -d -o $deploy_user -g $deploy_group -m 0755 $PI_DIR" || stopped "cannot create $PI_DIR"
    CHANGED=1
fi
if [ "$have_unit" != yes ]; then
    say "installing the unit file"
    rsync -e "ssh ${SSHOPTS[*]}" "$SERVICE.service" "$REMOTE:$PI_DIR/$SERVICE.service" || stopped "uploading the unit file failed"
    CHANGED=1
fi

if [ $migrate -eq 1 ]; then
    # Copied under a staging name, so a copy cut short is never taken for a
    # build; cp -p keeps the mtimes deploy.sh prunes by. ~/OLD_PI_DIR is only read.
    say "copying the builds in $old_dir to $PI_DIR"
    r "rm -f $PI_DIR/.incoming-$SERVICE-* && cd ~/$OLD_PI_DIR &&
        for b in \$(ls -1 | grep '^$SERVICE-2'); do
            if [ -f $PI_DIR/\$b ] && cmp -s \$b $PI_DIR/\$b; then continue; fi
            cp -p \$b $PI_DIR/.incoming-\$b && mv $PI_DIR/.incoming-\$b $PI_DIR/\$b || exit 1
            echo \"    copied \$b\"
        done &&
        { [ -e $PI_DIR/.previous ] || [ ! -f .previous ] || cp .previous $PI_DIR/.previous; } &&
        [ -f $PI_DIR/$old_build ]" || stopped "copying the builds to $PI_DIR failed"
    CHANGED=1
    build="$old_build"
    say "checking $CONFIG_PATH with $build, as $SVC_USER"
    pi_check_config "$build" || stopped "$build in $PI_DIR cannot be run by $SVC_USER against $CONFIG_PATH (nothing that runs has changed). It said:
$CHECK_OUT"
    info "$CHECK_OUT"
    r "cd $PI_DIR && ln -sfn $build $LINK" || stopped "cannot link $PI_DIR/$LINK to $build"
    info "linked $PI_DIR/$LINK -> $build"
elif [ "$build" = MISSING ]; then
    build="$SERVICE-$(date +%Y%m%d-%H%M%S)-$VERSION"
    upload_build "$build" upload_failed
    CHANGED=1
    say "checking $CONFIG_PATH with $build, as $SVC_USER"
    if ! pi_check_config "$build"; then
        r "rm -f $PI_DIR/$build" || true
        stopped "$build rejects $CONFIG_PATH on $REMOTE (it has been removed). It said:
$CHECK_OUT"
    fi
    info "$CHECK_OUT"
    r "cd $PI_DIR && ln -sn $build $LINK" || stopped "cannot link $PI_DIR/$LINK to $build"
    info "linked $PI_DIR/$LINK -> $build"
fi

if [ "$bin_link" != "$want_bin" ]; then
    say "linking $BIN_LINK"
    r "sudo ln -sfn '$want_bin' '$BIN_LINK'" || stopped "cannot link $BIN_LINK"
    CHANGED=1
fi
if [ "$unit_link" != "$want_unit" ]; then
    say "linking $UNIT_LINK"
    r "sudo ln -sfn '$want_unit' '$UNIT_LINK'" || stopped "cannot link $UNIT_LINK"
    CHANGED=1
fi
if [ $reload -eq 1 ]; then
    r "sudo systemctl daemon-reload" || stopped "systemctl daemon-reload failed"
    CHANGED=1
fi
started=0
if [ "$enabled" != enabled ] && [ $start -eq 1 ]; then
    say "enabling and starting $SERVICE"
    r "sudo systemctl enable --now $SERVICE" || stopped "$SERVICE did not start: sudo journalctl -u $SERVICE on $REMOTE says why"
    started=1
elif [ "$enabled" != enabled ]; then
    say "enabling $SERVICE"
    r "sudo systemctl enable $SERVICE" || stopped "cannot enable $SERVICE"
fi
if [ $start -ne 0 ] && [ $started -eq 0 ]; then
    say "$([ $start -eq 2 ] && echo restarting || echo starting) $SERVICE"
    r "sudo systemctl restart $SERVICE" || stopped "$SERVICE did not start: sudo journalctl -u $SERVICE on $REMOTE says why"
fi
CHANGED=1
[ $start -ne 0 ] || { say "$REMOTE is set up"; exit 0; }

if wait_healthy "$(version_of "$build")"; then
    [ "$H_STATUS" != degraded ] || warn "$SERVICE is degraded: ${H_DETAIL:-no detail}"
    say "$SERVICE $(version_of "$build") is running on $REMOTE as $SVC_USER, reading $H_SENSORS probe(s). ./deploy.sh from here"
    [ $templog_on -eq 0 ] || info "templog is off; to bring it back: $TEMPLOG_BACK"
    [ -z "$leftover" ] || info "$leftover"
    exit 0
fi
echo >&2
echo "!! $SERVICE is set up on $REMOTE but did not come up healthy within ${VERIFY_TIMEOUT}s: $LAST_REASON" >&2
echo "!! Last answer: ${LAST_BODY:-none}" >&2
r "sudo journalctl -u $SERVICE -n 30 --no-pager -o cat" >&2 || true
exit 1
