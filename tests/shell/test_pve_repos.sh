#!/usr/bin/env bash
# Tests for proxmox/pve-no-subscription-repos.sh (run via tests/run.sh).
# All changes are made below a temporary --root, never in the real /etc.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib.sh"

SCRIPT="$REPO_ROOT/proxmox/pve-no-subscription-repos.sh"

make_root() {
  ROOTFS="$TMP/rootfs"
  SL="$ROOTFS/etc/apt/sources.list.d"
  mkdir -p "$SL"
  cat >"$SL/pve-enterprise.sources" <<'EOF'
Types: deb
URIs: https://enterprise.proxmox.com/debian/pve
Suites: trixie
Components: pve-enterprise
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
  cat >"$SL/ceph.sources" <<'EOF'
Types: deb
URIs: https://enterprise.proxmox.com/debian/ceph-squid
Suites: trixie
Components: enterprise
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
}

switch() {
  run bash "$SCRIPT" --root "$ROOTFS" --backup-dir "$TMP/bak" "$@"
}

test_help() {
  run bash "$SCRIPT" --help
  assert_eq "$RC" 0
  assert_contains "$OUT" "--dry-run"
}

test_unknown_option_fails() {
  run bash "$SCRIPT" --nope
  assert_eq "$RC" 1
  assert_contains "$OUT" "unknown option"
}

test_invalid_suite_fails() {
  make_root
  switch --suite 'trixie; rm' --dry-run
  assert_eq "$RC" 1
  assert_contains "$OUT" "--suite must be"
}

test_dry_run_changes_nothing() {
  make_root
  local before
  before=$(cat "$SL"/*)
  switch --dry-run
  assert_eq "$RC" 0
  assert_contains "$OUT" "PLAN: write $SL/pve-enterprise.sources:"
  assert_contains "$OUT" "Enabled: false"
  assert_contains "$OUT" "PLAN: write $SL/proxmox.sources:"
  assert_contains "$OUT" "Components: pve-no-subscription"
  assert_contains "$OUT" "URIs: http://download.proxmox.com/debian/ceph-squid"
  assert_contains "$OUT" "PLAN: run: apt-get update"
  assert_eq "$(cat "$SL"/*)" "$before"
  assert_no_file "$SL/proxmox.sources"
  assert_no_file "$TMP/bak"
}

test_switch_writes_sources_and_backups() {
  make_root
  switch
  assert_eq "$RC" 0
  assert_contains "$(cat "$SL/pve-enterprise.sources")" "Enabled: false"
  assert_contains "$(cat "$SL/pve-enterprise.sources")" "Components: pve-enterprise"
  local expected
  expected=$'Types: deb\nURIs: http://download.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-no-subscription\nSigned-By: /usr/share/keyrings/proxmox-archive-keyring.gpg'
  assert_eq "$(cat "$SL/proxmox.sources")" "$expected"
  assert_contains "$(cat "$SL/ceph.sources")" "Components: no-subscription"
  assert_not_contains "$(cat "$SL/ceph.sources")" "enterprise"
  assert_contains "$(cat "$TMP/bak/ceph.sources")" "enterprise.proxmox.com"
  assert_not_contains "$(cat "$TMP/bak/pve-enterprise.sources")" "Enabled"
  # Alternate root: apt-get update is skipped.
  assert_not_contains "$(cat "$STUB_LOG")" "apt-get"
}

test_second_run_is_idempotent() {
  make_root
  switch
  assert_eq "$RC" 0
  rm -rf "$TMP/bak"
  local before
  before=$(cat "$SL"/*)
  switch
  assert_eq "$RC" 0
  assert_contains "$OUT" "unchanged: $SL/proxmox.sources"
  assert_contains "$OUT" "unchanged: $SL/pve-enterprise.sources"
  assert_eq "$(cat "$SL"/*)" "$before"
  assert_no_file "$TMP/bak"
}

test_legacy_list_is_commented_out() {
  make_root
  echo 'deb https://enterprise.proxmox.com/debian/pve trixie pve-enterprise' >"$SL/pve-enterprise.list"
  switch
  assert_eq "$RC" 0
  assert_eq "$(cat "$SL/pve-enterprise.list")" '# deb https://enterprise.proxmox.com/debian/pve trixie pve-enterprise'
}

test_every_deb822_stanza_is_disabled() {
  make_root
  cat >"$SL/pve-enterprise.sources" <<'EOF'
# managed by installer
Types: deb
URIs: https://enterprise.proxmox.com/debian/pve
Enabled: true
Suites: trixie
Components: pve-enterprise

Types: deb-src
URIs: https://enterprise.proxmox.com/debian/pve
Suites: trixie
Components: pve-enterprise
EOF
  switch --no-ceph
  assert_eq "$RC" 0
  assert_eq "$(grep -c '^Enabled: false$' "$SL/pve-enterprise.sources")" 2
  assert_not_contains "$(cat "$SL/pve-enterprise.sources")" "Enabled: true"
  assert_eq "$(sed -n 1p "$SL/pve-enterprise.sources")" "# managed by installer"
}

test_no_ceph_leaves_ceph_untouched() {
  make_root
  switch --no-ceph
  assert_eq "$RC" 0
  assert_contains "$(cat "$SL/ceph.sources")" "enterprise.proxmox.com"
}

test_auto_mode_skips_ceph_when_not_present() {
  make_root
  rm "$SL/ceph.sources"
  switch
  assert_eq "$RC" 0
  assert_contains "$OUT" "skipping Ceph sources"
  assert_no_file "$SL/ceph.sources"
}

test_with_ceph_adds_repository() {
  make_root
  rm "$SL/ceph.sources"
  switch --with-ceph
  assert_eq "$RC" 0
  assert_contains "$(cat "$SL/ceph.sources")" "Components: no-subscription"
}

test_auto_mode_detects_ceph_conf() {
  make_root
  rm "$SL/ceph.sources"
  mkdir -p "$ROOTFS/etc/pve"
  touch "$ROOTFS/etc/pve/ceph.conf"
  switch
  assert_eq "$RC" 0
  assert_file "$SL/ceph.sources"
}

test_ceph_release_option() {
  make_root
  switch --ceph-release reef --dry-run
  assert_contains "$OUT" "URIs: http://download.proxmox.com/debian/ceph-reef"
}

test_check_host_rejects_other_versions() {
  # shellcheck source=proxmox/pve-no-subscription-repos.sh
  source "$SCRIPT"
  FORCE=0
  FAKE_PVEVERSION="pve-manager/8.4.1/0000 (running kernel: 6.8.12-1-pve)"
  export FAKE_PVEVERSION
  run check_host
  assert_eq "$RC" 1
  assert_contains "$OUT" "Proxmox VE 9 not detected"
  FORCE=1
  run check_host
  assert_eq "$RC" 0
  assert_contains "$OUT" "continuing because of --force"
  FORCE=0
  FAKE_PVEVERSION="pve-manager/9.1.0/0000 (running kernel: 6.14.0-1-pve)"
  run check_host
  assert_eq "$RC" 0
}

run_tests
[[ $TESTS_FAILED -eq 0 ]]
