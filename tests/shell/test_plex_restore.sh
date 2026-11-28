#!/usr/bin/env bash
# Tests for plex/backup/plex-restore.sh (run via tests/run.sh).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"

SCRIPT="$REPO_ROOT/plex/backup/plex-restore.sh"
DB="Plug-in Support/Databases"

# A complete snapshot in $SNAP and an empty target path in $TARGET.
make_snapshot() {
  SNAP="$TMP/backup/snapshots/20200101-000000"
  mkdir -p "$SNAP/plex/$DB" "$SNAP/plex/Metadata" "$SNAP/plex/Cache"
  echo '<?xml version="1.0" encoding="utf-8"?>' >"$SNAP/plex/Preferences.xml"
  echo '<Preferences FriendlyName="restored" />' >>"$SNAP/plex/Preferences.xml"
  echo new-db >"$SNAP/plex/$DB/library.db"
  echo new-art >"$SNAP/plex/Metadata/poster.jpg"
  echo cache >"$SNAP/plex/Cache/c.bin"
  touch "$SNAP/COMPLETE"
  TARGET="$TMP/target/Plex Media Server"
  echo inactive >"$FAKE_SYSTEMCTL_STATE"
}

make_existing_target() {
  mkdir -p "$TARGET/$DB" "$TARGET/Metadata"
  echo '<Preferences FriendlyName="current" />' >"$TARGET/Preferences.xml"
  echo old-db >"$TARGET/$DB/library.db"
  echo old-art >"$TARGET/Metadata/poster.jpg"
}

restore() {
  run bash "$SCRIPT" --target "$TARGET" --owner 0:0 "$@"
}

test_help() {
  run bash "$SCRIPT" --help
  assert_eq "$RC" 0
  assert_contains "$OUT" "--force"
}

test_from_is_required() {
  run bash "$SCRIPT"
  assert_eq "$RC" 1
  assert_contains "$OUT" "--from is required"
}

test_invalid_mode_fails() {
  make_snapshot
  restore --from "$SNAP" --mode partial --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "--mode must be"
}

test_invalid_owner_fails() {
  make_snapshot
  run bash "$SCRIPT" --from "$SNAP" --owner plex --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "USER:GROUP"
}

test_rejects_non_plex_source() {
  make_snapshot
  mkdir -p "$TMP/random"
  restore --from "$TMP/random" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "does not look like a Plex"
}

test_rejects_incomplete_snapshot() {
  make_snapshot
  rm "$SNAP/COMPLETE"
  restore --from "$SNAP" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "no COMPLETE marker"
  restore --from "$SNAP" --dry-run --allow-incomplete
  assert_eq "$RC" 0
}

test_refuses_while_plex_service_active() {
  make_snapshot
  echo active >"$FAKE_SYSTEMCTL_STATE"
  restore --from "$SNAP" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "Plex is running"
}

test_refuses_while_plex_process_running() {
  make_snapshot
  FAKE_PGREP_RC=0 restore --from "$SNAP" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "Plex is running"
}

test_refuses_overwrite_without_force() {
  make_snapshot
  make_existing_target
  restore --from "$SNAP"
  assert_eq "$RC" 1
  assert_contains "$OUT" "refusing to overwrite without --force"
  assert_eq "$(cat "$TARGET/$DB/library.db")" old-db
}

test_essential_refuses_overwrite_without_force() {
  make_snapshot
  make_existing_target
  restore --from "$SNAP" --mode essential --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "refusing to overwrite"
}

test_dry_run_full_force_plan_changes_nothing() {
  make_snapshot
  make_existing_target
  restore --from "$SNAP" --force --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: source: $SNAP/plex"
  assert_contains "$OUT" "PLAN: run: mv -- $TARGET $TARGET.before-restore-"
  assert_contains "$OUT" "PLAN: run: rsync -aH --exclude=/Cache/ --exclude=/plexmediaserver.pid $SNAP/plex/ $TARGET/"
  assert_contains "$OUT" "PLAN: run: chown -R -- 0:0 $TARGET"
  assert_eq "$(cat "$TARGET/$DB/library.db")" old-db
  assert_eq "$(find "$TMP/target" -maxdepth 1 -name '*before-restore*' | wc -l)" 0
  assert_not_contains "$(cat "$STUB_LOG")" "rsync "
}

test_accepts_latest_symlink_and_plain_data_dir() {
  make_snapshot
  ln -s snapshots/20200101-000000 "$TMP/backup/latest"
  restore --from "$TMP/backup/latest" --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: source: $TMP/backup/latest/plex"
  restore --from "$SNAP/plex" --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: source: $SNAP/plex"
}

test_full_restore_into_empty_target() {
  make_snapshot
  restore --from "$SNAP"
  assert_eq "$RC" 0
  assert_eq "$(cat "$TARGET/$DB/library.db")" new-db
  assert_file "$TARGET/Metadata/poster.jpg"
  assert_no_file "$TARGET/Cache"
  assert_contains "$OUT" "restore complete"
}

test_full_restore_force_moves_existing_aside() {
  make_snapshot
  make_existing_target
  restore --from "$SNAP" --force
  assert_eq "$RC" 0
  assert_eq "$(cat "$TARGET/$DB/library.db")" new-db
  local aside
  aside=$(find "$TMP/target" -maxdepth 1 -name 'Plex Media Server.before-restore-*')
  [[ -n $aside ]] || fail "existing data was not moved aside"
  assert_eq "$(cat "$aside/$DB/library.db")" old-db
}

test_essential_restore_force_only_touches_db_and_prefs() {
  make_snapshot
  make_existing_target
  restore --from "$SNAP" --mode essential --force
  assert_eq "$RC" 0
  assert_eq "$(cat "$TARGET/$DB/library.db")" new-db
  assert_contains "$(cat "$TARGET/Preferences.xml")" 'FriendlyName="restored"'
  # Metadata is not part of essential mode and stays as it was.
  assert_eq "$(cat "$TARGET/Metadata/poster.jpg")" old-art
  assert_eq "$(find "$TARGET/Plug-in Support" -maxdepth 1 -name 'Databases.before-restore-*' | wc -l)" 1
  assert_eq "$(find "$TARGET" -maxdepth 1 -name 'Preferences.xml.before-restore-*' | wc -l)" 1
}

test_disable_auto_empty_trash_inserts_attribute() {
  make_snapshot
  restore --from "$SNAP" --disable-auto-empty-trash
  assert_eq "$RC" 0
  assert_contains "$(cat "$TARGET/Preferences.xml")" '<Preferences autoEmptyTrash="0" FriendlyName="restored" />'
}

test_disable_auto_empty_trash_replaces_attribute() {
  make_snapshot
  echo '<Preferences autoEmptyTrash="1" FriendlyName="restored"/>' >"$SNAP/plex/Preferences.xml"
  restore --from "$SNAP" --disable-auto-empty-trash
  assert_eq "$RC" 0
  assert_contains "$(cat "$TARGET/Preferences.xml")" 'autoEmptyTrash="0"'
  assert_not_contains "$(cat "$TARGET/Preferences.xml")" 'autoEmptyTrash="1"'
}

test_unknown_owner_fails_before_changes() {
  make_snapshot
  run bash "$SCRIPT" --from "$SNAP" --target "$TARGET" --owner nosuchuser:nosuchgroup
  assert_eq "$RC" 1
  assert_contains "$OUT" "does not exist"
  assert_no_file "$TARGET"
}

test_refuses_non_plex_target_even_with_force() {
  make_snapshot
  mkdir -p "$TARGET"
  echo unrelated >"$TARGET/notes.txt"
  restore --from "$SNAP" --force
  assert_eq "$RC" 1
  assert_contains "$OUT" "does not look like a Plex data directory"
  assert_file "$TARGET/notes.txt"
  assert_eq "$(find "$TMP/target" -maxdepth 1 -name '*before-restore*' | wc -l)" 0
}

test_refuses_system_and_relative_targets() {
  make_snapshot
  local t
  for t in /var /var/lib /srv /home/user /usr/local /; do
    run bash "$SCRIPT" --from "$SNAP" --target "$t" --owner 0:0 --force --dry-run
    assert_eq "$RC" 1 "target $t"
    assert_contains "$OUT" "refusing" "target $t"
  done
  run bash "$SCRIPT" --from "$SNAP" --target "$TMP/target/../target" --force --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "path segments"
  run bash "$SCRIPT" --from "$SNAP" --target "relative/dir" --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "absolute path"
}

test_requires_root_without_dry_run() {
  command -v setpriv >/dev/null || return 0
  make_snapshot
  chmod -R a+rX "$TMP"
  run setpriv --reuid=65534 --regid=65534 --clear-groups env PATH="$PATH" \
    bash "$SCRIPT" --from "$SNAP" --target "$TARGET"
  assert_eq "$RC" 1
  assert_contains "$OUT" "must run as root"
}

run_tests
[[ $TESTS_FAILED -eq 0 ]]
