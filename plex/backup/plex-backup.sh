#!/usr/bin/env bash
#
# plex-backup.sh - hardlinked rsync snapshots of Plex Media Server data.
#
# Each run creates <backup-root>/snapshots/<YYYYmmdd-HHMMSS>/ containing:
#   plex/                  copy of the Plex data directory (unchanged files are
#                          hardlinked against the previous snapshot)
#   etc.tar.gz             /etc archive               (unless --no-system-info)
#   packages.tsv           dpkg package list          (unless --no-system-info)
#   manual-packages.txt    apt-mark showmanual        (unless --no-system-info)
#   storage.txt            lsblk -f                   (unless --no-system-info)
#   COMPLETE               marker written last
#
# <backup-root>/latest is a relative symlink to the newest complete snapshot.
# Plex is stopped during the copy so the SQLite databases are consistent, and
# is restarted afterwards (also on failure) if it was running before.

set -euo pipefail
umask 077

readonly SCRIPT_NAME=${0##*/}

BACKUP_ROOT=${PLEX_BACKUP_ROOT:-/mnt/backup}
EXPECTED_LABEL=${PLEX_BACKUP_LABEL-plex-backup}
PLEX_DATA_DIR=${PLEX_DATA_DIR:-/var/lib/plexmediaserver/Library/Application Support/Plex Media Server}
PLEX_SERVICE=${PLEX_SERVICE:-plexmediaserver}
RETAIN=${PLEX_BACKUP_RETAIN:-14}
LOCK_FILE=${PLEX_BACKUP_LOCK:-/run/lock/plex-backup.lock}
SYSTEM_INFO=1
STOP_SERVICE=1
REQUIRE_MOUNT=1
DRY_RUN=0

# Runtime state used by the EXIT trap.
RESTART_SERVICE=0
IN_PROGRESS_DIR=""

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Create a hardlinked rsync snapshot of Plex Media Server data.

Options:
  -r, --backup-root DIR   Backup filesystem mount point (default: $BACKUP_ROOT)
  -s, --source DIR        Plex data directory
                          (default: $PLEX_DATA_DIR)
  -l, --label LABEL       Required filesystem label of the backup root;
                          empty string disables the check (default: ${EXPECTED_LABEL:-<none>})
      --service NAME      systemd unit of Plex (default: $PLEX_SERVICE)
      --retain N          Number of complete snapshots to keep (default: $RETAIN)
      --lock-file PATH    Lock file (default: $LOCK_FILE)
      --no-system-info    Skip /etc archive, package lists and storage layout
      --no-stop           Do not stop Plex during the copy (not recommended:
                          the databases may be copied mid-write)
      --no-mount-check    Allow a backup root that is not a mount point
  -n, --dry-run           Print the plan without changing anything
  -h, --help              Show this help

Environment overrides: PLEX_BACKUP_ROOT, PLEX_BACKUP_LABEL, PLEX_DATA_DIR,
PLEX_SERVICE, PLEX_BACKUP_RETAIN, PLEX_BACKUP_LOCK.
EOF
}

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
plan() { printf 'PLAN: %s\n' "$*"; }
die() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit 1
}

need_arg() {
  # $1 option name, $2 number of remaining args
  [[ $2 -ge 2 ]] || die "option $1 requires an argument"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -r | --backup-root)
        need_arg "$1" $#
        BACKUP_ROOT=$2
        shift 2
        ;;
      -s | --source)
        need_arg "$1" $#
        PLEX_DATA_DIR=$2
        shift 2
        ;;
      -l | --label)
        need_arg "$1" $#
        EXPECTED_LABEL=$2
        shift 2
        ;;
      --service)
        need_arg "$1" $#
        PLEX_SERVICE=$2
        shift 2
        ;;
      --retain)
        need_arg "$1" $#
        RETAIN=$2
        shift 2
        ;;
      --lock-file)
        need_arg "$1" $#
        LOCK_FILE=$2
        shift 2
        ;;
      --no-system-info)
        SYSTEM_INFO=0
        shift
        ;;
      --no-stop)
        STOP_SERVICE=0
        shift
        ;;
      --no-mount-check)
        REQUIRE_MOUNT=0
        shift
        ;;
      -n | --dry-run)
        DRY_RUN=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        die "unknown option: $1"
        ;;
    esac
  done

  [[ $RETAIN =~ ^[0-9]+$ && $RETAIN -ge 1 ]] || die "--retain must be a positive integer"
  [[ -n $BACKUP_ROOT ]] || die "--backup-root must not be empty"
  BACKUP_ROOT=${BACKUP_ROOT%/}
  [[ -n $BACKUP_ROOT ]] || die "--backup-root must not be /"
}

# List complete snapshot directories, newest first.
list_complete_snapshots() {
  local root=$1
  [[ -d $root/snapshots ]] || return 0
  find "$root/snapshots" -mindepth 2 -maxdepth 2 -name COMPLETE -printf '%h\n' | sort -r
}

# Print snapshots that exceed the retention count. Optional third argument is
# a snapshot that will exist (counted first) but is not on disk yet (dry-run).
snapshots_to_prune() {
  local root=$1 retain=$2 pending=${3:-}
  local -a completed=()
  local i
  if [[ -n $pending ]]; then
    completed+=("$pending")
  fi
  mapfile -t -O "${#completed[@]}" completed < <(list_complete_snapshots "$root")
  for ((i = retain; i < ${#completed[@]}; i++)); do
    printf '%s\n' "${completed[i]}"
  done
}

service_is_active() {
  systemctl is-active --quiet "$PLEX_SERVICE"
}

cleanup() {
  local rc=$?
  if [[ $RESTART_SERVICE -eq 1 ]]; then
    log "restarting $PLEX_SERVICE after interruption"
    systemctl start "$PLEX_SERVICE" || log "warning: could not restart $PLEX_SERVICE"
  fi
  if [[ -n $IN_PROGRESS_DIR && -d $IN_PROGRESS_DIR && ! -e $IN_PROGRESS_DIR/COMPLETE ]]; then
    log "removing incomplete snapshot $IN_PROGRESS_DIR"
    rm -rf -- "$IN_PROGRESS_DIR"
  fi
  exit "$rc"
}

preflight() {
  if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
    die "must run as root (stops $PLEX_SERVICE and reads Plex data); use --dry-run to preview"
  fi
  if [[ $REQUIRE_MOUNT -eq 1 ]]; then
    mountpoint -q "$BACKUP_ROOT" || die "backup root $BACKUP_ROOT is not mounted; aborting"
  else
    [[ -d $BACKUP_ROOT ]] || die "backup root $BACKUP_ROOT does not exist"
  fi
  if [[ -n $EXPECTED_LABEL ]]; then
    local label
    label=$(findmnt -n -o LABEL --target "$BACKUP_ROOT" 2>/dev/null || true)
    [[ $label == "$EXPECTED_LABEL" ]] ||
      die "filesystem at $BACKUP_ROOT has label '${label}', expected '$EXPECTED_LABEL'; aborting"
  fi
  [[ -d $PLEX_DATA_DIR ]] || die "Plex data directory missing: $PLEX_DATA_DIR"
}

rsync_args() {
  # $1 destination plex dir, $2 optional link-dest
  local dest=$1 link=${2:-}
  RSYNC_CMD=(rsync -aH --numeric-ids)
  if [[ -n $link ]]; then
    RSYNC_CMD+=("--link-dest=$link")
  fi
  RSYNC_CMD+=(--exclude=/Cache/ --exclude=/plexmediaserver.pid "$PLEX_DATA_DIR/" "$dest/")
}

main() {
  parse_args "$@"
  preflight

  local stamp name dest link=""
  stamp=$(date +%Y%m%d-%H%M%S)
  name="snapshots/$stamp"
  dest="$BACKUP_ROOT/$name"
  [[ ! -e $dest ]] || die "snapshot $dest already exists"
  if [[ -d $BACKUP_ROOT/latest/plex ]]; then
    link=$(readlink -f "$BACKUP_ROOT/latest/plex")
  fi
  rsync_args "$dest/plex" "$link"

  local was_active=0
  if service_is_active; then
    was_active=1
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    plan "source: $PLEX_DATA_DIR"
    plan "create snapshot: $dest"
    if [[ -n $link ]]; then
      plan "hardlink unchanged files against: $link"
    else
      plan "no previous snapshot; full copy"
    fi
    if [[ $was_active -eq 1 && $STOP_SERVICE -eq 1 ]]; then
      plan "stop service: $PLEX_SERVICE"
    fi
    plan "run: ${RSYNC_CMD[*]}"
    if [[ $was_active -eq 1 && $STOP_SERVICE -eq 1 ]]; then
      plan "start service: $PLEX_SERVICE"
    fi
    if [[ $SYSTEM_INFO -eq 1 ]]; then
      plan "capture system info: etc.tar.gz packages.tsv manual-packages.txt storage.txt"
    fi
    plan "mark complete and point $BACKUP_ROOT/latest -> $name"
    local old
    while IFS= read -r old; do
      if [[ -n $old ]]; then
        plan "prune snapshot: $old"
      fi
    done < <(snapshots_to_prune "$BACKUP_ROOT" "$RETAIN" "$dest")
    log "dry run: no changes made"
    return 0
  fi

  mkdir -p -- "$(dirname -- "$LOCK_FILE")"
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "another backup is running; exiting"
    return 0
  fi

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  mkdir -p -- "$dest/plex"
  IN_PROGRESS_DIR=$dest

  if [[ $was_active -eq 1 && $STOP_SERVICE -eq 1 ]]; then
    log "stopping $PLEX_SERVICE"
    RESTART_SERVICE=1
    systemctl stop "$PLEX_SERVICE"
  fi

  log "copying Plex data to $dest/plex"
  "${RSYNC_CMD[@]}"

  if [[ $RESTART_SERVICE -eq 1 ]]; then
    log "starting $PLEX_SERVICE"
    systemctl start "$PLEX_SERVICE"
    RESTART_SERVICE=0
  fi

  if [[ $SYSTEM_INFO -eq 1 ]]; then
    log "capturing system information"
    tar --acls --xattrs -czf "$dest/etc.tar.gz" -C / etc
    dpkg-query -W >"$dest/packages.tsv"
    apt-mark showmanual >"$dest/manual-packages.txt"
    lsblk -f >"$dest/storage.txt"
  fi

  touch -- "$dest/COMPLETE"
  IN_PROGRESS_DIR=""
  ln -sfn -- "$name" "$BACKUP_ROOT/latest"

  local old
  while IFS= read -r old; do
    [[ -n $old ]] || continue
    log "pruning old snapshot $old"
    rm -rf -- "$old"
  done < <(snapshots_to_prune "$BACKUP_ROOT" "$RETAIN")

  log "backup completed: $dest"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
