#!/usr/bin/env bash
# Runs the shell test suites. Intended for a disposable container without
# network access, for example:
#   podman run --rm --network=none -v "$PWD:/src:Z" docker.io/library/ubuntu:24.04 bash /src/tests/run.sh
# The suites need root (the scripts under test refuse to make changes
# otherwise); everything they touch lives in temporary directories, and
# rsync, ffmpeg, ffprobe, systemctl and other system tools are replaced by
# the stubs in tests/stubs/.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

if [[ $EUID -ne 0 ]]; then
  echo "tests/run.sh must run as root inside a disposable container" >&2
  exit 2
fi

total_pass=0
total_fail=0
for suite in "$here"/shell/test_*.sh; do
  printf '== %s\n' "${suite##*/}"
  # Each suite runs in a fresh bash so test functions do not leak between files.
  if result=$(bash "$suite"); then :; fi
  printf '%s\n' "$result"
  pass=$(grep -c '^ok ' <<<"$result" || true)
  failed=$(grep -c '^FAIL ' <<<"$result" || true)
  total_pass=$((total_pass + pass))
  total_fail=$((total_fail + failed))
done

printf '\nshell tests: %d passed, %d failed\n' "$total_pass" "$total_fail"
[[ $total_fail -eq 0 && $total_pass -gt 0 ]]
