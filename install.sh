#!/usr/bin/env bash
# Installs a systemd service and timer that run update-compose-projects.sh on a schedule. The
# script updates every Docker Compose project with running containers on this host.
#
#   sudo ./install.sh                                  asks for confirmation, then installs
#   sudo ./install.sh --yes                            installs without asking
#   sudo ./install.sh --on-calendar '*-*-* 03:30:00'   changes the schedule (default: daily 04:17)
#
# The service runs as the account that owns this directory, so docker access matches the owner's.
# Units are generated and verified in a temp directory before anything is installed, so a rejected
# schedule leaves the installed units untouched.
set -euo pipefail

REPO_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}          # overridable for tests
SYSTEMD_RUN_DIR=${SYSTEMD_RUN_DIR:-/run/systemd/system}
NAME=docker-compose-updater
ON_CALENDAR="*-*-* 04:17:00"
ASSUME_YES=0
TMP_DIR=""

say()  { echo "==> $*"; }
warn() { echo "warning: $*" >&2; }
die()  { echo "error: $*" >&2; exit 1; }
cleanup() { if [ -n "$TMP_DIR" ]; then rm -rf "$TMP_DIR"; fi; }
trap cleanup EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes)      ASSUME_YES=1; shift ;;
    --on-calendar) [ $# -ge 2 ] || die "--on-calendar needs a value"; ON_CALENDAR=$2; shift 2 ;;
    -h|--help)     sed -n '2,9p' "$0"; exit 0 ;;
    *)             die "unknown option: $1" ;;
  esac
done

# 1. The schedule must be valid
command -v systemd-analyze >/dev/null 2>&1 || die "systemd-analyze is missing; this host needs systemd."
systemd-analyze calendar "$ON_CALENDAR" >/dev/null 2>&1 \
  || die "invalid schedule: '$ON_CALENDAR' (systemd calendar syntax, see man systemd.time)"

# 2. Docker must already be installed. This script does not install it.
command -v docker >/dev/null 2>&1 \
  || die "Docker is not installed. Install Docker Engine (https://docs.docker.com/engine/install/), then run this again."
docker compose version >/dev/null 2>&1 \
  || die "the 'docker compose' plugin is missing. Install docker-compose-plugin, then run this again."
say "Docker found: $(docker --version)"
docker info >/dev/null 2>&1 || warn "the Docker daemon is not responding; the timer will fail until it is running."

# 3. jq reads the project list, so the timer cannot work without it
command -v jq >/dev/null 2>&1 \
  || die "jq is missing. Install it (apt install jq), then run this again."

# 4. systemd
command -v systemctl >/dev/null 2>&1 && [ -d "$SYSTEMD_RUN_DIR" ] \
  || die "systemd is not running on this host, so no timer can be installed."

# 5. Root, because units go in /etc/systemd/system
[ "$(id -u)" -eq 0 ] || die "installing system units needs root. Run: sudo $0"

# 6. The service runs as the directory's owner. SUDO_USER is ignored: whoever ran sudo may not
#    own the files, and docker needs the owner's access.
RUN_AS=$(stat -c %U "$REPO_DIR")
getent passwd "$RUN_AS" >/dev/null \
  || die "$REPO_DIR is owned by '$RUN_AS', which has no account on this host. Chown the directory to the user who should run updates."
case " $(id -nG "$RUN_AS") " in
  *" docker "*) ;;
  *) warn "$RUN_AS is not in the docker group; the service will fail until you run: sudo usermod -aG docker $RUN_AS" ;;
esac

# 7. Generate the units in a temp directory and let systemd check them before anything is installed.
#    The directory path and PATH go into the units unescaped. Spaces, %, $, quotes and backslashes
#    would need escaping that this script does not do, so refuse them rather than write a unit
#    that means something else.
check_unit_value() {
  case "$2" in
    *[[:space:]]*|*%*|*\$*|*\"*|*\\*)
      die "$1 contains a space, %, \$, quote or backslash, which the systemd units can't take: $2" ;;
  esac
}
check_unit_value "the project directory" "$REPO_DIR"
check_unit_value "PATH" "$PATH"

TMP_DIR=$(mktemp -d)
# Environment=PATH carries the PATH this script runs with (sudo's secure_path). systemd gives
# services a default PATH without /snap/bin, so snap-installed Docker or jq would fail on the timer.
cat > "$TMP_DIR/$NAME.service" <<EOF
[Unit]
Description=Update running Docker Compose projects (compose pull, build, up -d)
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
User=$RUN_AS
WorkingDirectory=$REPO_DIR
Environment=PATH=$PATH
ExecStart=$REPO_DIR/update-compose-projects.sh
TimeoutStartSec=1h
EOF

cat > "$TMP_DIR/$NAME.timer" <<EOF
[Unit]
Description=Scheduled update for running Docker Compose projects

[Timer]
OnCalendar=$ON_CALENDAR
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF

systemd-analyze verify "$TMP_DIR/$NAME.service" "$TMP_DIR/$NAME.timer" \
  || die "systemd rejected the generated units; the installed units were not changed"

# 8. Confirm before touching the system
cat <<EOF

This will install two systemd units into $UNIT_DIR:
  $NAME.service   runs $REPO_DIR/update-compose-projects.sh as $RUN_AS
  $NAME.timer     runs that service at $ON_CALENDAR, catching up after downtime

EOF
if [ "$ASSUME_YES" -ne 1 ]; then
  answer=""
  read -r -p "Install and enable the timer? [y/N] " answer || true
  case "$answer" in
    y|Y|yes|YES) ;;
    *) say "Nothing installed."; exit 0 ;;
  esac
fi

# 9. Install the verified units
say "Installing units to $UNIT_DIR"
install -m 0644 "$TMP_DIR/$NAME.service" "$UNIT_DIR/$NAME.service"
install -m 0644 "$TMP_DIR/$NAME.timer" "$UNIT_DIR/$NAME.timer"

# 10. Enable
systemctl daemon-reload
systemctl enable --now "$NAME.timer"
say "Timer enabled."
systemctl list-timers "$NAME.timer" --no-pager || true
cat <<EOF

Run now:  sudo systemctl start $NAME.service
Logs:     journalctl -u $NAME.service
Remove:   sudo systemctl disable --now $NAME.timer
          sudo rm $UNIT_DIR/$NAME.service $UNIT_DIR/$NAME.timer
          sudo systemctl daemon-reload
EOF
