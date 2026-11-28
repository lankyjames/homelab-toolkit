#!/usr/bin/env bash
# Tests for plex/backup/plex-backup.sh (run via tests/run.sh).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"

SCRIPT="$REPO_ROOT/plex/backup/plex-backup.sh"

# Synthetic Plex data directory and backup root.
make_fixture() {
  SRC="$TMP/plexdata"
  ROOT="$TMP/backup"
  mkdir -p "$SRC/Plug-in Support/Databases" "$SRC/Metadata/Movies" "$SRC/Cache/Transcode" "$ROOT"
  echo '<Preferences FriendlyName="test"/>' >"$SRC/Preferences.xml"
  echo db >"$SRC/Plug-in Support/Databases/library.db"
  echo art >"$SRC/Metadata/Movies/poster.jpg"
  echo junk >"$SRC/Cache/Transcode/tmp.bin"
  echo active >"$FAKE_SYSTEMCTL_STATE"
}

# Pre-create complete snapshots with old timestamps.
make_old_snapshots() {
  local name
  mkdir -p "$ROOT/snapshots"
  for name in "$@"; do
    mkdir -p "$ROOT/snapshots/$name/plex"
    echo old >"$ROOT/snapshots/$name/plex/Preferences.xml"
    touch "$ROOT/snapshots/$name/COMPLETE"
  done
  ln -sfn "snapshots/${!#}" "$ROOT/latest"
}

backup() {
  run bash "$SCRIPT" --backup-root "$ROOT" --source "$SRC" --lock-file "$TMP/lock" "$@"
}

test_help() {
  run bash "$SCRIPT" --help
  assert_eq "$RC" 0
  assert_contains "$OUT" "Usage:"
  assert_contains "$OUT" "--dry-run"
}

test_unknown_option_fails() {
  run bash "$SCRIPT" --bogus
  assert_eq "$RC" 1
  assert_contains "$OUT" "unknown option: --bogus"
}

test_missing_option_argument_fails() {
  run bash "$SCRIPT" --backup-root
  assert_eq "$RC" 1
  assert_contains "$OUT" "requires an argument"
}

test_invalid_retain_fails() {
  make_fixture
  backup --retain 0 --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "--retain must be a positive integer"
}

test_dry_run_first_snapshot_plan() {
  make_fixture
  backup --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: no previous snapshot; full copy"
  assert_contains "$OUT" "PLAN: stop service: plexmediaserver"
  assert_contains "$OUT" "PLAN: run: rsync -aH --numeric-ids --exclude=/Cache/ --exclude=/plexmediaserver.pid"
  assert_contains "$OUT" "PLAN: start service: plexmediaserver"
  assert_contains "$OUT" "PLAN: capture system info"
  assert_contains "$OUT" "dry run: no changes made"
  # Nothing written, service untouched.
  assert_eq "$(find "$ROOT" -mindepth 1 | wc -l)" 0
  assert_not_contains "$(cat "$STUB_LOG")" "systemctl stop"
  assert_not_contains "$(cat "$STUB_LOG")" "rsync "
  assert_eq "$(cat "$FAKE_SYSTEMCTL_STATE")" active
}

test_dry_run_with_history_plans_link_dest_and_pruning() {
  make_fixture
  make_old_snapshots 20200101-000000 20200102-000000 20200103-000000
  backup --dry-run --retain 2
  assert_eq "$RC" 0
  assert_contains "$OUT" "hardlink unchanged files against: $ROOT/snapshots/20200103-000000/plex"
  assert_contains "$OUT" "--link-dest=$ROOT/snapshots/20200103-000000/plex"
  assert_contains "$OUT" "PLAN: prune snapshot: $ROOT/snapshots/20200102-000000"
  assert_contains "$OUT" "PLAN: prune snapshot: $ROOT/snapshots/20200101-000000"
  assert_not_contains "$OUT" "prune snapshot: $ROOT/snapshots/20200103-000000"
  assert_file "$ROOT/snapshots/20200101-000000/COMPLETE"
}

test_dry_run_inactive_service_not_stopped() {
  make_fixture
  echo inactive >"$FAKE_SYSTEMCTL_STATE"
  backup --dry-run
  assert_eq "$RC" 0
  assert_not_contains "$OUT" "stop service"
}

test_refuses_unmounted_backup_root() {
  make_fixture
  FAKE_MOUNTPOINT_RC=1 backup --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "is not mounted"
}

test_refuses_wrong_label() {
  make_fixture
  FAKE_FS_LABEL=other-disk backup --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "expected 'plex-backup'"
}

test_empty_label_disables_label_check() {
  make_fixture
  FAKE_FS_LABEL=other-disk backup --dry-run --label ""
  assert_eq "$RC" 0
}

test_no_mount_check_accepts_plain_directory() {
  make_fixture
  FAKE_MOUNTPOINT_RC=1 backup --dry-run --no-mount-check
  assert_eq "$RC" 0
}

test_refuses_missing_source() {
  make_fixture
  run bash "$SCRIPT" --backup-root "$ROOT" --source "$TMP/nope" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "Plex data directory missing"
}

test_backup_creates_complete_snapshot() {
  make_fixture
  backup --no-system-info
  assert_eq "$RC" 0
  assert_contains "$OUT" "backup completed"
  local snap
  snap=$(readlink "$ROOT/latest")
  [[ $snap == snapshots/* ]] || fail "latest should be a relative link, got $snap"
  assert_file "$ROOT/$snap/COMPLETE"
  assert_file "$ROOT/$snap/plex/Preferences.xml"
  assert_file "$ROOT/$snap/plex/Plug-in Support/Databases/library.db"
  assert_no_file "$ROOT/$snap/plex/Cache"
  assert_no_file "$ROOT/$snap/etc.tar.gz"
  # Service stopped for the copy and started again, in that order.
  local calls
  calls=$(grep -E '^(systemctl (stop|start)|rsync )' "$STUB_LOG" | cut -d' ' -f1-2 | tr '\n' ',')
  assert_eq "$calls" "systemctl stop,rsync -aH,systemctl start,"
  assert_eq "$(cat "$FAKE_SYSTEMCTL_STATE")" active
}

test_backup_with_system_info() {
  make_fixture
  backup
  assert_eq "$RC" 0
  local snap
  snap="$ROOT/$(readlink "$ROOT/latest")"
  assert_file "$snap/etc.tar.gz"
  assert_file "$snap/packages.tsv"
  assert_file "$snap/manual-packages.txt"
  assert_contains "$(cat "$snap/storage.txt")" "plex-backup"
}

test_backup_uses_previous_snapshot_and_prunes() {
  make_fixture
  make_old_snapshots 20200101-000000 20200102-000000 20200103-000000
  mkdir -p "$ROOT/snapshots/20200104-000000/plex" # incomplete: ignored
  backup --no-system-info --retain 2
  assert_eq "$RC" 0
  assert_contains "$(cat "$STUB_LOG")" "--link-dest=$ROOT/snapshots/20200103-000000/plex"
  assert_no_file "$ROOT/snapshots/20200101-000000"
  assert_no_file "$ROOT/snapshots/20200102-000000"
  assert_file "$ROOT/snapshots/20200103-000000/COMPLETE"
  assert_eq "$(find "$ROOT/snapshots" -mindepth 2 -maxdepth 2 -name COMPLETE | wc -l)" 2
}

test_failed_copy_restarts_service_and_discards_snapshot() {
  make_fixture
  make_old_snapshots 20200101-000000
  FAKE_RSYNC_RC=23 backup --no-system-info
  [[ $RC -ne 0 ]] || fail "expected failure"
  assert_eq "$(cat "$FAKE_SYSTEMCTL_STATE")" active
  assert_contains "$OUT" "removing incomplete snapshot"
  assert_eq "$(readlink "$ROOT/latest")" snapshots/20200101-000000
  assert_eq "$(find "$ROOT/snapshots" -mindepth 1 -maxdepth 1 | wc -l)" 1
}

test_inactive_service_is_left_alone() {
  make_fixture
  echo inactive >"$FAKE_SYSTEMCTL_STATE"
  backup --no-system-info
  assert_eq "$RC" 0
  assert_not_contains "$(cat "$STUB_LOG")" "systemctl stop"
  assert_not_contains "$(cat "$STUB_LOG")" "systemctl start"
  assert_eq "$(cat "$FAKE_SYSTEMCTL_STATE")" inactive
}

test_requires_root_without_dry_run() {
  command -v setpriv >/dev/null || return 0
  make_fixture
  chmod 755 "$TMP"
  run setpriv --reuid=65534 --regid=65534 --clear-groups env PATH="$PATH" \
    bash "$SCRIPT" --backup-root "$ROOT" --source "$SRC"
  assert_eq "$RC" 1
  assert_contains "$OUT" "must run as root"
}

run_tests
[[ $TESTS_FAILED -eq 0 ]]
