#!/usr/bin/env bash
# Minimal test helpers for the shell test files in tests/shell/.
# Each test_* function runs in its own subshell with a fresh $TMP directory.

# shellcheck disable=SC2034  # variables are used by the sourcing test files
REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
STUB_DIR="$REPO_ROOT/tests/stubs"

fail() {
  printf '    assertion failed: %s\n' "$*" >&2
  return 1
}

assert_eq() {
  [[ $1 == "$2" ]] || fail "expected '$2', got '$1'${3:+ ($3)}"
}

assert_contains() {
  [[ $1 == *"$2"* ]] || fail "output does not contain '$2'${3:+ ($3)}"$'\n'"--- output ---"$'\n'"$1"
}

assert_not_contains() {
  [[ $1 != *"$2"* ]] || fail "output unexpectedly contains '$2'${3:+ ($3)}"
}

assert_file() {
  [[ -e $1 ]] || fail "missing file: $1"
}

assert_no_file() {
  [[ ! -e $1 ]] || fail "unexpected file: $1"
}

# run CMD...: captures combined output in $OUT and exit code in $RC.
run() {
  set +e
  OUT=$("$@" 2>&1)
  RC=$?
  set -e
}

setup_env() {
  TMP=$(mktemp -d)
  export STUB_LOG="$TMP/stub.log"
  : >"$STUB_LOG"
  export PATH="$STUB_DIR:$PATH"
  export FAKE_SYSTEMCTL_STATE="$TMP/service.state"
  unset FAKE_MOUNTPOINT_RC FAKE_FS_LABEL FAKE_PGREP_RC FAKE_RSYNC_RC \
    FAKE_FFMPEG_VERIFY_RC FAKE_FFMPEG_ENCODE_RC FAKE_PVEVERSION
}

# run_tests: execute every test_* function defined by the caller.
# Prints one line per test; sets TESTS_PASSED / TESTS_FAILED.
run_tests() {
  local name
  TESTS_PASSED=0
  TESTS_FAILED=0
  local rc
  for name in $(declare -F | awk '{print $3}' | grep '^test_'); do
    # Not inside "if": errexit must stay active in the subshell so the first
    # failing assertion ends the test.
    set +e
    (
      set -euo pipefail
      setup_env
      trap 'rm -rf -- "$TMP"' EXIT
      "$name"
    )
    rc=$?
    set -e
    if [[ $rc -eq 0 ]]; then
      printf 'ok   %s\n' "$name"
      TESTS_PASSED=$((TESTS_PASSED + 1))
    else
      printf 'FAIL %s\n' "$name"
      TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
  done
}
