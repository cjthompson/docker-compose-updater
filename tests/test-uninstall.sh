#!/usr/bin/env bash
# Tests uninstall.sh. It runs as root, like the installer. UNIT_DIR points into a scratch
# directory, and systemctl is a stub that records each call, so /etc/systemd is never touched.
#
#   sudo tests/test-uninstall.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"

[ "$(id -u)" -eq 0 ] || { echo "test-uninstall.sh must run as root: sudo $0" >&2; exit 1; }
require_tools runuser

NAME=docker-compose-updater
BASH_BIN=$(command -v bash)
ENV_BIN=$(command -v env)

new_workdir
chmod 755 "$WORK"   # nobody has to be able to reach the scratch directory
mkdir -p "$WORK/bin" "$WORK/home"

# The stub systemctl records each call. STUB_DISABLE_FAILS makes "disable" fail.
cat > "$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$SYSTEMCTL_LOG"
if [ -n "${STUB_DISABLE_FAILS:-}" ] && [ "$1" = disable ]; then exit 1; fi
exit 0
EOF
chmod 755 "$WORK/bin/systemctl"

# The uninstaller is copied into the scratch directory, so nobody can run it without reading
# anything under the repository.
cp "$REPO/uninstall.sh" "$WORK/uninstall.sh"
chmod 755 "$WORK/uninstall.sh"
UNINSTALL="$WORK/uninstall.sh"

UNITS="$WORK/units"

# fresh_units: an empty unit directory, with the installed units and an unrelated unit in it.
fresh_units() {
  rm -rf "$UNITS"
  mkdir -p "$UNITS"
  echo "[Service]" > "$UNITS/$NAME.service"
  echo "[Timer]" > "$UNITS/$NAME.timer"
  echo "[Timer]" > "$UNITS/other.timer"
  rm -f "$WORK/systemctl.log"
}

# run_uninstall COMMAND...: runs COMMAND with a clean environment and the stub systemctl first.
# Callers can put NAME=value words in front.
run_uninstall() {
  OUT=$("$ENV_BIN" -i PATH="$WORK/bin:/usr/sbin:/usr/bin:/sbin:/bin" HOME="$WORK/home" \
    SYSTEMCTL_LOG="$WORK/systemctl.log" UNIT_DIR="$UNITS" "$@" 2>&1) \
    && RC=0 || RC=$?
}

timer_stopped_then_reloaded() {
  [ "$(sed -n 1p "$WORK/systemctl.log")" = "disable --now $NAME.timer" ] &&
    [ "$(sed -n 2p "$WORK/systemctl.log")" = "daemon-reload" ]
}

echo "== arguments"
fresh_units args
run_uninstall "$BASH_BIN" "$UNINSTALL" --help
ok_if "--help exits 0" rc_is 0
ok_if "--help shows the usage line" out_has "sudo ./uninstall.sh"
run_uninstall "$BASH_BIN" "$UNINSTALL" --bogus
ok_if "an unknown option exits 1" rc_is 1
ok_if "an unknown option is named" out_has "unknown option: --bogus"
ok_if "an unknown option removes nothing" is_file "$UNITS/$NAME.timer"

echo "== root"
fresh_units not-root
OUT=$(runuser -u nobody -- "$ENV_BIN" -i PATH="$WORK/bin:/usr/bin:/bin" HOME="$WORK/home" \
  SYSTEMCTL_LOG="$WORK/systemctl.log" UNIT_DIR="$UNITS" \
  "$BASH_BIN" "$UNINSTALL" --yes 2>&1) && RC=0 || RC=$?
ok_if "run without root exits 1" rc_is 1
ok_if "run without root asks for root" out_has "needs root"
ok_if "run without root removes nothing" is_file "$UNITS/$NAME.timer"

echo "== nothing installed"
rm -rf "$UNITS" "$WORK/systemctl.log"
mkdir -p "$UNITS"
echo "[Timer]" > "$UNITS/other.timer"
run_uninstall "$BASH_BIN" "$UNINSTALL" --yes
ok_if "with nothing installed the run exits 0" rc_is 0
ok_if "with nothing installed it says so" out_has "Nothing to remove"
ok_if "with nothing installed systemd is not called" [ ! -s "$WORK/systemctl.log" ]
ok_if "with nothing installed an unrelated unit is left alone" is_file "$UNITS/other.timer"

echo "== removal"
fresh_units removal
run_uninstall "$BASH_BIN" "$UNINSTALL" --yes
ok_if "--yes removes the units" rc_is 0
ok_if "the service file is gone" [ ! -e "$UNITS/$NAME.service" ]
ok_if "the timer file is gone" [ ! -e "$UNITS/$NAME.timer" ]
ok_if "an unrelated unit is left alone" is_file "$UNITS/other.timer"
ok_if "the timer is stopped and disabled, then systemd is reloaded" timer_stopped_then_reloaded
ok_if "each removed unit is named" out_has "removed $UNITS/$NAME.timer"

echo "== partial install"
fresh_units partial
rm -f "$UNITS/$NAME.service"
run_uninstall "$BASH_BIN" "$UNINSTALL" --yes
ok_if "a timer with no service is still removed" [ ! -e "$UNITS/$NAME.timer" ]
ok_if "a timer with no service exits 0" rc_is 0

echo "== prompt"
fresh_units prompt-eof
run_uninstall "$BASH_BIN" "$UNINSTALL" </dev/null
ok_if "a prompt that gets no input exits 0" rc_is 0
ok_if "a prompt that gets no input says nothing was removed" out_has "Nothing removed."
ok_if "a prompt that gets no input removes nothing" is_file "$UNITS/$NAME.timer"
ok_if "a prompt that gets no input calls systemd for nothing" [ ! -s "$WORK/systemctl.log" ]

fresh_units prompt-no
run_uninstall "$BASH_BIN" "$UNINSTALL" <<<"n"
ok_if "answering n exits 0" rc_is 0
ok_if "answering n removes nothing" is_file "$UNITS/$NAME.timer"

fresh_units prompt-yes
run_uninstall "$BASH_BIN" "$UNINSTALL" <<<"y"
ok_if "answering y removes the timer" [ ! -e "$UNITS/$NAME.timer" ]
ok_if "answering y removes the service" [ ! -e "$UNITS/$NAME.service" ]

echo "== disable failure"
fresh_units disable-fails
run_uninstall STUB_DISABLE_FAILS=1 "$BASH_BIN" "$UNINSTALL" --yes
ok_if "a failed stop still exits 0" rc_is 0
ok_if "a failed stop is reported" out_has "could not stop $NAME.timer"
ok_if "a failed stop still removes the units" [ ! -e "$UNITS/$NAME.timer" ]
ok_if "a failed stop still reloads systemd" [ "$(tail -n 1 "$WORK/systemctl.log")" = "daemon-reload" ]

finish
