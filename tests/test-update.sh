#!/usr/bin/env bash
# Tests update-compose-projects.sh. Three projects are listed by the stub "compose ls": app,
# a git checkout that tracks a bare repository in the scratch directory, so git pull runs for
# real; other, a plain directory; and a project whose config file is not on disk. docker is a stub
# that records each call and answers "compose ls" from a file the tests write. git is the real
# one, behind a wrapper that can make "git diff" fail. Runs as any user; needs no root and no
# network.
#
#   tests/test-update.sh
set -euo pipefail
. "$(dirname "$0")/lib.sh"

require_tools git flock jq
new_workdir

REAL_GIT=$(command -v git)
export DOCKER_LOG="$WORK/docker.log"
export STATE_DIR="$WORK/state"
mkdir -p "$WORK/bin" "$STATE_DIR"

# Stub docker. Each call is logged as "<directory>: <arguments>" to $DOCKER_LOG.
#   STUB_DOCKER_FAIL="<prefix>"  calls whose arguments start with the prefix exit 1. With
#                                STUB_DOCKER_FAIL_DIR set, only calls made from that directory.
#   $STATE_DIR/ls.json           what "compose ls --format json" prints
#   $STATE_DIR/images-<name>     what "compose images -q" prints in the directory <name>: the
#                                images that project's containers used before the run
#   $STATE_DIR/dangling          what the dangling listing prints, with sha256: prefixes as docker does
#   STUB_RMI_REFUSE="<id>..."    "rmi" of these IDs fails, as docker does for an image in use
cat > "$WORK/bin/docker" <<'EOF'
#!/usr/bin/env bash
here=$(pwd -P)
echo "$here: $*" >> "$DOCKER_LOG"
if [ -n "${STUB_DOCKER_FAIL:-}" ]; then
  case "$*" in
    "$STUB_DOCKER_FAIL"*)
      if [ -z "${STUB_DOCKER_FAIL_DIR:-}" ] || [ "$here" = "$STUB_DOCKER_FAIL_DIR" ]; then
        echo "stub docker: failing on purpose: $*" >&2
        exit 1
      fi ;;
  esac
fi
case "$*" in
  "compose ls --format json") cat "$STATE_DIR/ls.json" ;;
  "compose images -q") cat "$STATE_DIR/images-$(basename "$here")" 2>/dev/null || true ;;
  "images -q --no-trunc --filter dangling=true") cat "$STATE_DIR/dangling" 2>/dev/null || true ;;
  rmi\ *)
    id=$2
    for refused in ${STUB_RMI_REFUSE:-}; do
      if [ "$refused" = "$id" ]; then echo "stub docker: conflict: $id is in use" >&2; exit 1; fi
    done ;;
esac
EOF

# Stub git: "git diff" exits with STUB_GIT_DIFF_RC when that is set. Everything else is real git.
cat > "$WORK/bin/git" <<EOF
#!/usr/bin/env bash
if [ "\$1" = diff ] && [ -n "\${STUB_GIT_DIFF_RC:-}" ]; then
  exit "\$STUB_GIT_DIFF_RC"
fi
exec "$REAL_GIT" "\$@"
EOF
chmod 755 "$WORK/bin/docker" "$WORK/bin/git"

ORIGIN="$WORK/origin.git"
SEED="$WORK/seed"
CHECKOUT="$WORK/app"
OTHER="$WORK/other"

git init -q --bare -b main "$ORIGIN"
git init -q -b main "$SEED"
cp "$REPO/update-compose-projects.sh" "$SEED/"
printf '.update.lock\n.no-auto-update\n' > "$SEED/.gitignore"
echo "tracked" > "$SEED/tracked.txt"
echo "services: {}" > "$SEED/docker-compose.yml"
git -C "$SEED" add -A
git -C "$SEED" commit -qm "initial"
git -C "$SEED" remote add origin "$ORIGIN"
git -C "$SEED" push -q -u origin main
git clone -q "$ORIGIN" "$CHECKOUT"
# Make a plain "git pull" rebase divergent history instead of refusing it. Then a missing
# --ff-only in the script shows up as a rebase in the diverged-branch test below.
git -C "$CHECKOUT" config pull.rebase true
mkdir -p "$OTHER"
echo "services: {}" > "$OTHER/docker-compose.yml"
CHECKOUT_REAL=$(cd "$CHECKOUT" && pwd -P)
OTHER_REAL=$(cd "$OTHER" && pwd -P)

# projects_default: app is listed with a config file that is not on disk ahead of the real
# one, so the second candidate is used; then other.
projects_default() {
  printf '[{"Name":"app","Status":"running(8)","ConfigFiles":"%s,%s"},{"Name":"other","Status":"running(1)","ConfigFiles":"%s"}]\n' \
    "$WORK/nope/docker-compose.yml" "$CHECKOUT/docker-compose.yml" "$OTHER/docker-compose.yml" > "$STATE_DIR/ls.json"
}

# reset_checkout: the checkout matches origin/main, with no untracked files and no pause file.
reset_checkout() {
  git -C "$CHECKOUT" fetch -q origin
  git -C "$CHECKOUT" reset -q --hard origin/main
  git -C "$CHECKOUT" clean -qfd
  rm -f "$CHECKOUT/.no-auto-update"
}

# reset_all: the checkout and other are clean and running, with no recorded images.
reset_all() {
  reset_checkout
  rm -f "$OTHER/.no-auto-update" "$STATE_DIR"/images-* "$STATE_DIR/dangling"
  projects_default
}

# publish_upstream: adds a commit to origin that the checkout does not have yet.
publish_upstream() {
  echo "change $RANDOM" >> "$SEED/tracked.txt"
  git -C "$SEED" commit -qam "upstream change"
  git -C "$SEED" push -q origin main
}

head_of() { git -C "$CHECKOUT" rev-parse HEAD; }
moved_to_origin() { [ "$(head_of)" != "$1" ] && [ "$(head_of)" = "$(git -C "$CHECKOUT" rev-parse origin/main)" ]; }
docker_calls() { cat "$DOCKER_LOG"; }
docker_ran() { grep -qF -- "$1" "$DOCKER_LOG"; }
docker_did_not() { ! grep -qF -- "$1" "$DOCKER_LOG"; }
calls_in() { awk -v d="$1" 'index($0, d ": ") == 1' "$DOCKER_LOG"; }
no_calls_in() { [ -z "$(calls_in "$1")" ]; }

# project_calls DIR: the docker calls of a full run in DIR, in order.
project_calls() {
  printf '%s\n' \
    "$1: compose images -q" \
    "$1: compose pull" \
    "$1: compose build --pull" \
    "$1: compose up -d" \
    "$1: images -q --no-trunc --filter dangling=true"
}
ran_full_in() { [ "$(calls_in "$1")" = "$(project_calls "$1")" ]; }
ran_full_update() {
  [ "$(docker_calls)" = "$(printf '%s\n' "/: compose ls --format json"; project_calls "$CHECKOUT_REAL"; project_calls "$OTHER_REAL")" ]
}

# run_update [NAME=value...]: runs the update script from outside the checkout, with the stubs
# first on PATH. UPDATE_ARGS, when set, is passed to the script. Sets OUT and RC and empties the
# docker log first.
run_update() {
  : > "$DOCKER_LOG"
  OUT=$(cd / && env PATH="$WORK/bin:$PATH" "$@" "$CHECKOUT/update-compose-projects.sh" ${UPDATE_ARGS:-} 2>&1) \
    && RC=0 || RC=$?
}

echo "== discovery"
reset_all
run_update
ok_if "every running project is updated" rc_is 0
ok_if "each project gets every docker step, in the order compose lists them" ran_full_update

reset_all
printf '[{"Name":"app","Status":"running(8)","ConfigFiles":"%s"},{"Name":"stale","Status":"running(1)","ConfigFiles":"%s"},{"Name":"other","Status":"running(1)","ConfigFiles":"%s"}]\n' \
  "$CHECKOUT/docker-compose.yml" "$WORK/deleted/docker-compose.yml" "$OTHER/docker-compose.yml" > "$STATE_DIR/ls.json"
run_update
ok_if "a project whose config file is gone is named and skipped" out_has "stale: no config file on disk"
ok_if "a project whose config file is gone does not fail the run" rc_is 0
ok_if "the projects around a skipped one are still updated" ran_full_in "$OTHER_REAL"

reset_all
printf '[]\n' > "$STATE_DIR/ls.json"
run_update
ok_if "with no running projects the run exits 0" rc_is 0
ok_if "with no running projects it says so" out_has "no running compose projects"
ok_if "with no running projects it runs only the listing" [ "$(docker_calls)" = "/: compose ls --format json" ]

reset_all
run_update STUB_DOCKER_FAIL="compose ls"
ok_if "a failing compose ls exits 1" rc_is 1
ok_if "a failing compose ls is named as a listing problem" out_has "could not list the running compose projects"
ok_if "a failing compose ls runs no project step" docker_did_not "compose pull"

echo "== pause file"
reset_all
before=$(head_of)
touch "$CHECKOUT/.no-auto-update"
publish_upstream
run_update
ok_if "a paused project does not fail the run" rc_is 0
ok_if "a paused project says it was skipped" out_has "app: skipped: .no-auto-update is present"
ok_if "a paused project gets no docker call" no_calls_in "$CHECKOUT_REAL"
ok_if "a paused project does not pull" [ "$(head_of)" = "$before" ]
ok_if "the other project still updates while one is paused" ran_full_in "$OTHER_REAL"
rm -f "$CHECKOUT/.no-auto-update"
run_update
ok_if "removing the pause file lets the next run update the project" ran_full_update

reset_all
touch "$OTHER/.no-auto-update"
run_update
ok_if "a paused other project does not fail the run" rc_is 0
ok_if "a paused other project gets no docker call" no_calls_in "$OTHER_REAL"
ok_if "the checkout still updates while other is paused" ran_full_in "$CHECKOUT_REAL"

echo "== lock"
reset_all
exec 7>"$CHECKOUT/.update.lock"
flock -x 7
run_update
exec 7>&-
ok_if "a run while another holds the lock exits 0" rc_is 0
ok_if "a run while another holds the lock says so" out_has "another update is already running"
ok_if "a run while another holds the lock calls no docker command" [ ! -s "$DOCKER_LOG" ]
run_update
ok_if "a lock file left behind by a crash does not block the next run" ran_full_update

echo "== dirty tree"
reset_all
publish_upstream
before=$(head_of)
echo "local edit" >> "$CHECKOUT/tracked.txt"
run_update
ok_if "uncommitted changes exit 1" rc_is 1
ok_if "uncommitted changes are named for their project" out_has "app: tracked files have uncommitted changes"
ok_if "uncommitted changes do not pull" [ "$(head_of)" = "$before" ]
ok_if "uncommitted changes leave that project's docker calls out" no_calls_in "$CHECKOUT_REAL"
ok_if "uncommitted changes do not stop the other projects" ran_full_in "$OTHER_REAL"

git -C "$CHECKOUT" reset -q --hard
echo "staged edit" >> "$CHECKOUT/tracked.txt"
git -C "$CHECKOUT" add tracked.txt
run_update
ok_if "staged changes exit 1" rc_is 1
ok_if "staged changes are named as uncommitted" out_has "uncommitted changes"
ok_if "staged changes leave that project's docker calls out" no_calls_in "$CHECKOUT_REAL"

reset_all
echo "scratch" > "$CHECKOUT/untracked.txt"
run_update
ok_if "an untracked file does not block the update" rc_is 0
ok_if "the update runs with an untracked file present" ran_full_update
rm -f "$CHECKOUT/untracked.txt"

echo "== git cannot read the checkout"
reset_all
run_update STUB_GIT_DIFF_RC=128
ok_if "a git error exits 1" rc_is 1
ok_if "a git error is reported as an unreadable checkout, not as dirty" out_has "app: git could not read the checkout (exit 128)"
ok_if "a git error leaves that project's docker calls out" no_calls_in "$CHECKOUT_REAL"
ok_if "a git error does not stop the other projects" ran_full_in "$OTHER_REAL"

echo "== pull"
reset_all
publish_upstream
before=$(head_of)
run_update
ok_if "a fast-forward exits 0" rc_is 0
ok_if "a fast-forward is reported with the old and new commits" out_has "app: checkout moved from"
ok_if "a fast-forward moves the checkout to origin/main" moved_to_origin "$before"
ok_if "a fast-forward runs every docker step for every project" ran_full_update

reset_all
run_update
ok_if "an up-to-date checkout exits 0" rc_is 0
ok_if "an up-to-date checkout reports no move" out_lacks "checkout moved"
ok_if "an up-to-date checkout still runs every docker step" ran_full_update

reset_all
git -C "$CHECKOUT" commit -q --allow-empty -m "local only"
publish_upstream
before=$(head_of)
run_update
ok_if "a diverged branch exits 1" rc_is 1
ok_if "a diverged branch keeps the local commit" [ "$(head_of)" = "$before" ]
ok_if "a diverged branch leaves that project's docker calls out" no_calls_in "$CHECKOUT_REAL"
ok_if "a diverged branch does not stop the other projects" ran_full_in "$OTHER_REAL"

reset_all
git -C "$CHECKOUT" remote set-url origin "$WORK/missing.git"
run_update
git -C "$CHECKOUT" remote set-url origin "$ORIGIN"
ok_if "a failed fetch exits 1" rc_is 1
ok_if "a failed fetch leaves that project's docker calls out" no_calls_in "$CHECKOUT_REAL"

echo "== directory that is not a checkout"
reset_all
run_update
ok_if "a directory that is not a checkout is not pulled" out_has "other: not a git checkout; not pulling"
ok_if "a directory that is not a checkout still gets every docker step" ran_full_in "$OTHER_REAL"

echo "== docker steps"
reset_all
run_update STUB_DOCKER_FAIL="compose pull" STUB_DOCKER_FAIL_DIR="$OTHER_REAL"
ok_if "a failed compose pull in one project exits 1" rc_is 1
ok_if "a failed compose pull is named for its project" out_has "other: failed; continuing with the other projects"
ok_if "a failed compose pull stops that project before the build" [ "$(calls_in "$OTHER_REAL")" = "$(printf '%s\n' "$OTHER_REAL: compose images -q" "$OTHER_REAL: compose pull")" ]
ok_if "a failed compose pull in one project does not stop the others" ran_full_in "$CHECKOUT_REAL"

reset_all
run_update STUB_DOCKER_FAIL="compose build" STUB_DOCKER_FAIL_DIR="$CHECKOUT_REAL"
ok_if "a failed build exits 1" rc_is 1
ok_if "a failed build stops that project before up -d" docker_did_not "$CHECKOUT_REAL: compose up"
ok_if "a failed build removes no images" docker_did_not "rmi"
ok_if "a failed build does not stop other" ran_full_in "$OTHER_REAL"

printf '%s\n' aaaa > "$STATE_DIR/images-app"
printf '%s\n' sha256:aaaa > "$STATE_DIR/dangling"
run_update STUB_DOCKER_FAIL="compose up" STUB_DOCKER_FAIL_DIR="$CHECKOUT_REAL"
ok_if "a failed up -d exits 1" rc_is 1
ok_if "a failed up -d removes no replaced image, even one now dangling" docker_did_not "rmi aaaa"

echo "== replaced images"
reset_all
printf '%s\n' aaaa bbbb cccc > "$STATE_DIR/images-app"
printf '%s\n' sha256:aaaa sha256:cccc sha256:dddd > "$STATE_DIR/dangling"
run_update STUB_RMI_REFUSE=cccc
ok_if "replaced images do not fail the run" rc_is 0
ok_if "a replaced image that is now dangling is removed" docker_ran "rmi aaaa"
ok_if "the removal is logged for its project" out_has "app: removed replaced image aaaa"
ok_if "a replaced image docker refuses to remove is kept" docker_ran "rmi cccc"
ok_if "a kept image is reported, not treated as an error" out_has "app: kept replaced image cccc"
ok_if "an image still in use by the project is not removed" docker_did_not "rmi bbbb"
ok_if "a dangling image the project did not use is not removed" docker_did_not "rmi dddd"
ok_if "no host-wide image prune runs" docker_did_not "image prune"

reset_all
printf '%s\n' sha256:dddd > "$STATE_DIR/dangling"
run_update
ok_if "with no project images recorded, no image is removed" docker_did_not "rmi "

echo "== dry run"
reset_all
publish_upstream
before=$(head_of)
UPDATE_ARGS=--dry-run run_update
ok_if "a dry run of clean projects exits 0" rc_is 0
ok_if "a dry run says what the checkout would do" out_has "app: dry run: would git pull --ff-only"
ok_if "a dry run says what other would do" out_has "other: dry run: would run docker compose pull, build --pull and up -d in $OTHER"
ok_if "a dry run does not pull" [ "$(head_of)" = "$before" ]
ok_if "a dry run runs only the listing" [ "$(docker_calls)" = "/: compose ls --format json" ]

reset_all
echo "local edit" >> "$CHECKOUT/tracked.txt"
UPDATE_ARGS=--dry-run run_update
ok_if "a dry run reports a dirty checkout and exits 1" rc_is 1
ok_if "a dry run names the uncommitted changes" out_has "app: tracked files have uncommitted changes"
ok_if "a dry run runs no compose step" [ "$(docker_calls)" = "/: compose ls --format json" ]

echo "== arguments"
reset_all
UPDATE_ARGS=--bogus run_update
ok_if "an unknown argument exits 2" rc_is 2
ok_if "an unknown argument prints the usage line" out_has "usage:"
ok_if "an unknown argument runs no docker command" [ ! -s "$DOCKER_LOG" ]

finish
