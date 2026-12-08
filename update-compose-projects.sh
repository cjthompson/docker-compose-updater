#!/usr/bin/env bash
# Updates every Docker Compose project that has running containers on this host, in one run.
# Projects come from "docker compose ls", so a stopped stack is not started, and a running stack
# is picked up without a change here. For each project, in order:
#   1. git pull --ff-only, when the project's directory is the top of a git checkout that has an
#      upstream branch. Refused while tracked files have uncommitted changes. A directory that is
#      not a checkout is not pulled.
#   2. docker compose pull, for every image in the compose file.
#   3. docker compose build --pull, for every service with a build section. Runs every time: the
#      build is cached when nothing changed, and compose only recreates a container whose image
#      ID changed.
#   4. docker compose up -d, which recreates only containers whose image or config changed.
#   5. Remove the images this run replaced: ones a container of the project used before the run
#      that are now untagged. Other images on the host are left alone (no host-wide image prune).
#
# Pause one project: create .no-auto-update in its directory. The run skips that whole project,
# including up -d, so stopped services stay stopped. Remove the file to resume.
# One run at a time: a second run exits while the first holds .update.lock beside this script.
# A project that fails is logged and the run goes on to the others. The run exits 1 if any failed.
#
#   update-compose-projects.sh             update every running project
#   update-compose-projects.sh --dry-run   show what each project would get, changing nothing
#
# Runs from docker-compose-updater.timer (installed by install.sh) or by hand.
# Under systemd, output goes to the journal: journalctl -u docker-compose-updater.service
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
DRY_RUN=0
PROJECT_NAMES=()
PROJECT_DIRS=()

log() { echo "[update $(date '+%F %T')] $*"; }

# discover_projects: fills PROJECT_NAMES and PROJECT_DIRS with the running projects. A project's
# directory is the one holding the first of its config files that exists on disk. A project with
# no config file on disk (a deleted worktree, say) is logged and left out.
discover_projects() {
  local listing rows name files file dir
  local -a candidates
  listing=$(docker compose ls --format json) || return 1
  rows=$(jq -r '.[] | [.Name, .ConfigFiles] | @tsv' <<<"$listing") || return 1
  while IFS=$'\t' read -r name files; do
    [ -n "$name" ] || continue
    dir=""
    IFS=, read -ra candidates <<<"$files"
    for file in "${candidates[@]}"; do
      if [ -f "$file" ]; then
        dir=$(dirname "$file")
        break
      fi
    done
    if [ -z "$dir" ]; then
      log "$name: no config file on disk ($files); skipped"
      continue
    fi
    PROJECT_NAMES+=("$name")
    PROJECT_DIRS+=("$dir")
  done <<<"$rows"
}

# remove_replaced_images NAME OLD_IDS: after up -d, removes the images this run replaced. An image
# qualifies when a container of the project used it before the run and it is untagged now. Other
# dangling images on the host are not touched. docker rmi without -f refuses an image that a
# container still uses, and that refusal keeps the image rather than failing the run.
remove_replaced_images() {
  local name=$1 old_ids=$2 dangling id
  dangling=$(docker images -q --no-trunc --filter dangling=true 2>/dev/null | sed 's/^sha256://' || true)
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    grep -qxF -- "$id" <<<"$dangling" || continue
    if docker rmi "$id" >/dev/null 2>&1; then
      log "$name: removed replaced image ${id:0:12}"
    else
      log "$name: kept replaced image ${id:0:12}: docker refused to remove it"
    fi
  done <<<"$old_ids"
}

# pull_checkout NAME: git pull --ff-only in the current directory, when it is the top of a git
# checkout with an upstream branch. Returns 1 when the pull is refused or fails.
pull_checkout() {
  local name=$1 dirty_rc=0 before after
  if [ "$(git rev-parse --show-toplevel 2>/dev/null || true)" != "$(pwd -P)" ]; then
    log "$name: not a git checkout; not pulling"
    return 0
  fi
  if ! git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    log "$name: checkout has no upstream branch; not pulling"
    return 0
  fi
  # git exits 1 for a dirty tree and 128 when it can't read the repository (wrong owner, unsafe
  # directory, lock files). Only 1 means uncommitted changes.
  git diff --quiet && git diff --cached --quiet || dirty_rc=$?
  case "$dirty_rc" in
    0) ;;
    1) log "$name: tracked files have uncommitted changes; not updating"; return 1 ;;
    *) log "$name: git could not read the checkout (exit $dirty_rc); run 'git status' as $(id -un) to see why"; return 1 ;;
  esac
  if [ "$DRY_RUN" -eq 1 ]; then
    log "$name: dry run: would git pull --ff-only"
    return 0
  fi
  before=$(git rev-parse HEAD) || return 1
  log "$name: git pull --ff-only"
  git pull --ff-only || return 1
  after=$(git rev-parse HEAD) || return 1
  if [ "$before" != "$after" ]; then
    log "$name: checkout moved from ${before:0:12} to ${after:0:12}"
  fi
}

# update_project NAME DIRECTORY: the steps above for one project. The caller runs it in a
# subshell, so its cd stays with that project. The caller tests the result, which turns set -e
# off inside this function, so each step that can fail says so with "|| return 1".
update_project() {
  local name=$1 dir=$2 old_ids
  if [ -e "$dir/.no-auto-update" ]; then
    log "$name: skipped: .no-auto-update is present"
    return 0
  fi
  cd "$dir" || return 1
  pull_checkout "$name" || return 1
  if [ "$DRY_RUN" -eq 1 ]; then
    log "$name: dry run: would run docker compose pull, build --pull and up -d in $dir"
    return 0
  fi

  # Images the project's containers use now. Compose only lists images of containers it created.
  old_ids=$(docker compose images -q 2>/dev/null || true)

  log "$name: docker compose pull"
  docker compose pull || return 1
  log "$name: docker compose build --pull"
  docker compose build --pull || return 1
  log "$name: docker compose up -d"
  docker compose up -d || return 1

  remove_replaced_images "$name" "$old_ids"
  log "$name: done"
}

main() {
  local failed=0 i
  case "${1:-}" in
    "") ;;
    --dry-run) DRY_RUN=1 ;;
    *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
  esac
  command -v jq >/dev/null 2>&1 || { log "jq is missing; it lists the compose projects"; exit 1; }

  if [ "$DRY_RUN" -eq 0 ]; then
    exec 9>"$SCRIPT_DIR/.update.lock"
    if ! flock -n 9; then
      log "another update is already running; exiting"
      exit 0
    fi
  fi

  if ! discover_projects; then
    log "could not list the running compose projects; is the Docker daemon running?"
    exit 1
  fi
  if [ "${#PROJECT_NAMES[@]}" -eq 0 ]; then
    log "no running compose projects"
    exit 0
  fi

  for i in "${!PROJECT_NAMES[@]}"; do
    if ! ( update_project "${PROJECT_NAMES[$i]}" "${PROJECT_DIRS[$i]}" ); then
      log "${PROJECT_NAMES[$i]}: failed; continuing with the other projects"
      failed=$((failed + 1))
    fi
  done

  if [ "$failed" -gt 0 ]; then
    log "done: $failed of ${#PROJECT_NAMES[@]} projects failed"
    exit 1
  fi
  log "done"
}

# Everything above is defined before main runs, and this one line both runs main and stops bash
# from reading the file further. The first project may git pull this file while the run is
# still going, so bash must not read on from its old offset into the new contents.
main "$@"; exit $?
