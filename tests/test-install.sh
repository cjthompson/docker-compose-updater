#!/usr/bin/env bash
# Tests install.sh. It runs the real systemd-analyze and stubs docker and systemctl. The installer
# needs root, so this script does too. The directory it installs is owned by nobody, so the
# service must run as nobody. UNIT_DIR and SYSTEMD_RUN_DIR point into a scratch directory, so
# /etc/systemd is never touched.
#
#   sudo tests/test-install.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"

[ "$(id -u)" -eq 0 ] || { echo "test-install.sh must run as root: sudo $0" >&2; exit 1; }
require_tools systemd-analyze runuser install stat getent chown jq
id nobody >/dev/null 2>&1 || { echo "test-install.sh needs a 'nobody' account" >&2; exit 1; }

UNIT=docker-compose-updater
BASH_BIN=$(command -v bash)
ENV_BIN=$(command -v env)

new_workdir
chmod 755 "$WORK"   # nobody has to be able to reach the scratch directory
mkdir -p "$WORK/bin" "$WORK/home" "$WORK/tmp" "$WORK/run/systemd/system"

# Stubs. The stub docker answers the three calls install.sh makes. STUB_DOCKER_NO_COMPOSE removes
# the compose plugin, and STUB_DOCKER_DAEMON_DOWN stops the daemon from answering.
cat > "$WORK/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  --version)         echo "Docker version 0.0.0 (stub)" ;;
  "compose version") [ -z "${STUB_DOCKER_NO_COMPOSE:-}" ] ;;
  info)              [ -z "${STUB_DOCKER_DAEMON_DOWN:-}" ] ;;
  *)                 echo "stub docker: unexpected arguments: $*" >&2; exit 2 ;;
esac
EOF
# The stub systemctl records each call. The order test reads the log.
cat > "$WORK/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$WORK/systemctl.log"
EOF
chmod 755 "$WORK/bin/docker" "$WORK/bin/systemctl"

# The PATH every installer run uses: the stubs first, then the system directories.
TEST_PATH="$WORK/bin:/usr/sbin:/usr/bin:/sbin:/bin"
RUN_DIR="$WORK/run/systemd/system"
UNITS=""

# make_farm DIR NAME...: a directory of links to every system binary except the named ones, so
# one tool can be made to look absent.
make_farm() {
  local dir=$1 src f name excluded skip
  shift
  mkdir -p "$dir"
  for src in /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
    [ -d "$src" ] || continue
    for f in "$src"/*; do
      name=${f##*/}
      [ -f "$f" ] && [ -x "$f" ] || continue
      skip=0
      for excluded in "$@"; do
        if [ "$excluded" = "$name" ]; then skip=1; fi
      done
      if [ "$skip" -eq 0 ] && [ ! -e "$dir/$name" ]; then
        ln -s "$f" "$dir/$name"
      fi
    done
  done
}

# make_project DIR: a directory holding both scripts, owned by nobody.
make_project() {
  local dir=$1
  mkdir -p "$dir"
  cp "$REPO/install.sh" "$REPO/update-compose-projects.sh" "$dir/"
  chown -R nobody "$dir"
}

# fresh_units NAME: an empty directory for the next install to write units into.
fresh_units() {
  UNITS="$WORK/units/$1"
  rm -rf "$UNITS"
  mkdir -p "$UNITS"
}

# run_install COMMAND...: runs COMMAND with a clean environment, with the scratch unit directory
# and systemd directory. Callers can put NAME=value words, or set TEST_PATH or RUN_DIR, in front.
run_install() {
  OUT=$("$ENV_BIN" -i PATH="$TEST_PATH" HOME="$WORK/home" TMPDIR="$WORK/tmp" \
    UNIT_DIR="$UNITS" SYSTEMD_RUN_DIR="$RUN_DIR" "$@" 2>&1) \
    && RC=0 || RC=$?
}

systemctl_order_ok() {
  [ "$(sed -n 1p "$WORK/systemctl.log")" = "daemon-reload" ] &&
    [ "$(sed -n 2p "$WORK/systemctl.log")" = "enable --now $UNIT.timer" ]
}

FARM_NO_ANALYZER="$WORK/farm-no-analyzer"
FARM_NO_DOCKER="$WORK/farm-no-docker"
FARM_NO_JQ="$WORK/farm-no-jq"
make_farm "$FARM_NO_ANALYZER" systemd-analyze
make_farm "$FARM_NO_DOCKER" docker
# No jq, but the stubs for docker and systemctl are still reachable, so the check that fails is jq's.
make_farm "$FARM_NO_JQ" jq
ln -sf "$WORK/bin/docker" "$FARM_NO_JQ/docker"
ln -sf "$WORK/bin/systemctl" "$FARM_NO_JQ/systemctl"

GOOD="$WORK/good"
INSTALL="$GOOD/install.sh"
make_project "$GOOD"
SVC="$UNIT.service"
TMR="$UNIT.timer"

echo "== arguments"
fresh_units args
run_install "$BASH_BIN" "$INSTALL" --help
ok_if "--help exits 0" rc_is 0
ok_if "--help shows the usage line" out_has "sudo ./install.sh"
run_install "$BASH_BIN" "$INSTALL" --bogus
ok_if "an unknown option exits 1" rc_is 1
ok_if "an unknown option is named" out_has "unknown option: --bogus"
run_install "$BASH_BIN" "$INSTALL" --on-calendar
ok_if "--on-calendar without a value exits 1" rc_is 1

echo "== prerequisites"
fresh_units bad-schedule
run_install "$BASH_BIN" "$INSTALL" --yes --on-calendar "not a time"
ok_if "an invalid schedule exits 1" rc_is 1
ok_if "an invalid schedule is named" out_has "invalid schedule"
ok_if "an invalid schedule installs nothing" dir_empty "$UNITS"

fresh_units no-analyzer
TEST_PATH="$FARM_NO_ANALYZER" run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "without systemd-analyze the installer exits 1" rc_is 1
ok_if "without systemd-analyze it says so" out_has "systemd-analyze is missing"

fresh_units no-docker
TEST_PATH="$FARM_NO_DOCKER" run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "without docker the installer exits 1" rc_is 1
ok_if "without docker it says so" out_has "Docker is not installed"
ok_if "without docker nothing is installed" dir_empty "$UNITS"

fresh_units no-compose
run_install STUB_DOCKER_NO_COMPOSE=1 "$BASH_BIN" "$INSTALL" --yes
ok_if "without the compose plugin the installer exits 1" rc_is 1
ok_if "without the compose plugin it says so" out_has "the 'docker compose' plugin is missing"
ok_if "without the compose plugin nothing is installed" dir_empty "$UNITS"

fresh_units no-jq
TEST_PATH="$FARM_NO_JQ" run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "without jq the installer exits 1" rc_is 1
ok_if "without jq it says so" out_has "jq is missing"
ok_if "without jq nothing is installed" dir_empty "$UNITS"

fresh_units no-systemd
RUN_DIR="$WORK/no-such-dir" run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "without systemd the installer exits 1" rc_is 1
ok_if "without systemd it says so" out_has "systemd is not running"
ok_if "without systemd nothing is installed" dir_empty "$UNITS"

fresh_units daemon-down
run_install STUB_DOCKER_DAEMON_DOWN=1 "$BASH_BIN" "$INSTALL" --yes
ok_if "a stopped Docker daemon only warns and exits 0" rc_is 0
ok_if "a stopped Docker daemon is reported" out_has "Docker daemon is not responding"
ok_if "the units are installed despite the warning" is_file "$UNITS/$TMR"

fresh_units not-root
OUT=$(runuser -u nobody -- "$ENV_BIN" -i PATH="$TEST_PATH" HOME="$WORK/home" \
  UNIT_DIR="$UNITS" SYSTEMD_RUN_DIR="$RUN_DIR" \
  "$BASH_BIN" "$INSTALL" --yes 2>&1) && RC=0 || RC=$?
ok_if "run without root the installer exits 1" rc_is 1
ok_if "run without root it asks for root" out_has "needs root"
ok_if "run without root nothing is installed" dir_empty "$UNITS"

echo "== owner"
make_project "$WORK/orphan"
chown -R 4242 "$WORK/orphan"
fresh_units orphan
run_install "$BASH_BIN" "$WORK/orphan/install.sh" --yes
ok_if "an owner with no account exits 1" rc_is 1
ok_if "an owner with no account is named" out_has "has no account"
ok_if "an owner with no account installs nothing" dir_empty "$UNITS"

fresh_units owner
rm -f "$WORK/systemctl.log"
run_install SUDO_USER=someone-else "$BASH_BIN" "$INSTALL" --yes
ok_if "SUDO_USER does not change the install" rc_is 0
ok_if "the service runs as the directory owner, not SUDO_USER" line_in "$UNITS/$SVC" "User=nobody"

if id -nG nobody | tr ' ' '\n' | grep -qx docker; then
  echo "skip  nobody is in the docker group, so the missing-group warning does not apply"
else
  fresh_units no-group
  run_install "$BASH_BIN" "$INSTALL" --yes
  ok_if "an owner outside the docker group is warned" out_has "is not in the docker group"
fi

echo "== directory path and PATH"
for name in 'pc space' 'pc%x' 'pc$x' 'pc"x' 'pc\x'; do
  make_project "$WORK/unsafe/$name"
  fresh_units unsafe
  run_install "$BASH_BIN" "$WORK/unsafe/$name/install.sh" --yes
  ok_if "directory '$name' is refused" rc_is 1
  ok_if "directory '$name' is named as unusable in a unit" out_has "can't take"
  ok_if "directory '$name' installs nothing" dir_empty "$UNITS"
done

fresh_units unsafe-path
TEST_PATH="$TEST_PATH:/opt/with space" run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "a PATH with a space is refused" rc_is 1
ok_if "a PATH with a space is named" out_has "PATH contains a space"
ok_if "a PATH with a space installs nothing" dir_empty "$UNITS"

echo "== units, prompt and re-install"
fresh_units default
run_install "$BASH_BIN" "$INSTALL" --yes
ok_if "the default schedule installs" rc_is 0
ok_if "the default schedule is 04:17 every day" line_in "$UNITS/$TMR" "OnCalendar=*-*-* 04:17:00"

fresh_units install
rm -f "$WORK/systemctl.log"
run_install "$BASH_BIN" "$INSTALL" --yes --on-calendar "*-*-* 03:30:00"
ok_if "--yes installs without a prompt" rc_is 0
ok_if "the service runs the update script in the directory" line_in "$UNITS/$SVC" "ExecStart=$GOOD/update-compose-projects.sh"
ok_if "the service works from the directory" line_in "$UNITS/$SVC" "WorkingDirectory=$GOOD"
ok_if "the service carries the PATH the installer ran with" line_in "$UNITS/$SVC" "Environment=PATH=$TEST_PATH"
ok_if "the service has a one hour timeout" line_in "$UNITS/$SVC" "TimeoutStartSec=1h"
ok_if "the timer uses the requested schedule" line_in "$UNITS/$TMR" "OnCalendar=*-*-* 03:30:00"
ok_if "the timer adds a random delay of up to 5 minutes" line_in "$UNITS/$TMR" "RandomizedDelaySec=5min"
ok_if "the timer catches up after downtime" line_in "$UNITS/$TMR" "Persistent=true"
ok_if "the timer is wanted by timers.target" line_in "$UNITS/$TMR" "WantedBy=timers.target"
ok_if "systemd is reloaded, then the timer is enabled" systemctl_order_ok

fresh_units prompt-eof
run_install "$BASH_BIN" "$INSTALL" </dev/null
ok_if "a prompt that gets no input exits 0" rc_is 0
ok_if "a prompt that gets no input says nothing was installed" out_has "Nothing installed."
ok_if "a prompt that gets no input installs nothing" dir_empty "$UNITS"

fresh_units prompt-no
run_install "$BASH_BIN" "$INSTALL" <<<"n"
ok_if "answering n exits 0" rc_is 0
ok_if "answering n installs nothing" dir_empty "$UNITS"

fresh_units prompt-yes
run_install "$BASH_BIN" "$INSTALL" <<<"y"
ok_if "answering y installs the service and timer" is_file "$UNITS/$SVC"
ok_if "answering y installs the timer" is_file "$UNITS/$TMR"

fresh_units reinstall
run_install "$BASH_BIN" "$INSTALL" --yes --on-calendar "*-*-* 03:30:00"
run_install "$BASH_BIN" "$INSTALL" --yes --on-calendar "*-*-* 05:00:00"
ok_if "a second install replaces the schedule" line_in "$UNITS/$TMR" "OnCalendar=*-*-* 05:00:00"
run_install "$BASH_BIN" "$INSTALL" --yes --on-calendar "bogus"
ok_if "an invalid schedule after a good install exits 1" rc_is 1
ok_if "an invalid schedule after a good install keeps the installed schedule" line_in "$UNITS/$TMR" "OnCalendar=*-*-* 05:00:00"

make_project "$WORK/vanish"
fresh_units vanish
run_install "$BASH_BIN" "$WORK/vanish/install.sh" --yes --on-calendar "*-*-* 03:30:00"
rm -f "$WORK/vanish/update-compose-projects.sh"
run_install "$BASH_BIN" "$WORK/vanish/install.sh" --yes --on-calendar "*-*-* 05:00:00"
ok_if "units that fail verification exit 1" rc_is 1
ok_if "units that fail verification are named" out_has "systemd rejected the generated units"
ok_if "units that fail verification leave the installed timer alone" line_in "$UNITS/$TMR" "OnCalendar=*-*-* 03:30:00"
ok_if "units that fail verification leave the installed service alone" line_in "$UNITS/$SVC" "ExecStart=$WORK/vanish/update-compose-projects.sh"

ok_if "the installer leaves no temp directory behind" dir_empty "$WORK/tmp"

finish
