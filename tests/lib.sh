# Helpers for the test scripts in this directory. Sourced, not run.

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASSED=0
FAILED=0
OUT=""
RC=0

# The commits the tests make use a fixed identity and ignore the host's global git config (signing,
# aliases, hooks), so a result doesn't depend on who runs the tests.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid

# new_workdir: a scratch directory that is removed when the test script exits.
new_workdir() {
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/pc-test.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT
}

require_tools() {
  local tool
  for tool in "$@"; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "missing required tool: $tool" >&2
      exit 1
    fi
  done
}

# ok_if DESCRIPTION COMMAND...: counts a pass when COMMAND succeeds. On a failure it prints the
# output of the last run, which is what the checks usually look at.
ok_if() {
  local description=$1
  shift
  if "$@"; then
    PASSED=$((PASSED + 1))
    echo "ok    $description"
  else
    FAILED=$((FAILED + 1))
    echo "FAIL  $description"
    if [ -n "$OUT" ]; then
      printf '%s\n' "$OUT" | sed 's/^/        | /'
    fi
  fi
}

rc_is()        { [ "$RC" -eq "$1" ]; }
rc_not_zero()  { [ "$RC" -ne 0 ]; }
out_has()      { grep -qF -- "$1" <<<"$OUT"; }
out_lacks()    { ! grep -qF -- "$1" <<<"$OUT"; }
line_in()      { grep -qxF -- "$2" "$1"; }   # line_in FILE LINE: exact whole-line match
is_file()      { [ -f "$1" ]; }
dir_empty()    { [ -z "$(ls -A "$1")" ]; }

finish() {
  echo
  echo "$PASSED passed, $FAILED failed"
  [ "$FAILED" -eq 0 ]
}
