#!/usr/bin/env bash
# Removes the systemd service and timer that install.sh installed. The timer is stopped and
# disabled first, so no new run starts. A run already in progress finishes. Project directories,
# their containers and images, and .no-auto-update files are not touched.
#
#   sudo ./uninstall.sh            asks for confirmation, then removes
#   sudo ./uninstall.sh --yes      removes without asking
set -euo pipefail

UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}          # overridable for tests
NAME=docker-compose-updater
ASSUME_YES=0

say()  { echo "==> $*"; }
warn() { echo "warning: $*" >&2; }
die()  { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1; shift ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

# 1. Root, because the units live in /etc/systemd/system
[ "$(id -u)" -eq 0 ] || die "removing system units needs root. Run: sudo $0"
command -v systemctl >/dev/null 2>&1 || die "systemctl is missing; this host needs systemd."

# 2. Only touch units that are actually there
present=()
for unit in "$NAME.service" "$NAME.timer"; do
  if [ -e "$UNIT_DIR/$unit" ]; then present+=("$UNIT_DIR/$unit"); fi
done
if [ "${#present[@]}" -eq 0 ]; then
  say "Nothing to remove: no $NAME units in $UNIT_DIR"
  exit 0
fi

# 3. Confirm before touching the system
echo "This will stop and disable $NAME.timer and remove:"
for f in "${present[@]}"; do echo "  $f"; done
echo "Project directories, their containers and images are not touched."
if [ "$ASSUME_YES" -ne 1 ]; then
  answer=""
  read -r -p "Continue? [y/N] " answer || true
  case "$answer" in
    y|Y|yes|YES) ;;
    *) say "Nothing removed."; exit 0 ;;
  esac
fi

# 4. Stop the timer first, so no new run starts. A run already in progress is left to finish.
if ! systemctl disable --now "$NAME.timer"; then
  warn "could not stop $NAME.timer; removing its unit files anyway"
fi

# 5. Remove the unit files and let systemd forget them
for f in "${present[@]}"; do
  rm -f "$f"
  say "removed $f"
done
systemctl daemon-reload
say "Removed $NAME."
