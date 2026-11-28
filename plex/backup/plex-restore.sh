#!/usr/bin/env bash
#
# plex-restore.sh - restore Plex Media Server data from a plex-backup.sh
# snapshot or from a directory recovered from an old server disk.
#
# Modes:
#   full       copy the whole data directory (Cache/ is skipped)
#   essential  copy only Preferences.xml and Plug-in Support/Databases/
#              (settings, libraries, watch history); metadata and artwork are
#              re-downloaded by Plex afterwards
#
# Safety:
#   * Plex must be stopped first; the script refuses to run while it is active.
#   * Existing data is never overwritten without --force. With --force the
#     existing data is moved aside to a timestamped *.before-restore-* path.
#   * The target must not be a system/top-level directory, and an existing
#     non-empty target must look like Plex data (Preferences.xml or
#     "Plug-in Support"), so a mistyped --target is refused.
#   * --dry-run prints the plan and changes nothing.

set -euo pipefail
umask 022

readonly SCRIPT_NAME=${0##*/}

SOURCE=""
TARGET=${PLEX_DATA_DIR:-/var/lib/plexmediaserver/Library/Application Support/Plex Media Server}
PLEX_SERVICE=${PLEX_SERVICE:-plexmediaserver}
OWNER=${PLEX_OWNER:-plex:plex}
MODE=full
FORCE=0
DRY_RUN=0
DISABLE_AUTO_EMPTY_TRASH=0
ALLOW_INCOMPLETE=0

readonly DB_REL="Plug-in Support/Databases"
readonly PREFS_REL="Preferences.xml"

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME --from DIR [options]

Restore Plex Media Server data. Plex must be stopped first.

Options:
  -f, --from DIR                 Snapshot directory (containing plex/), the
                                 backup root's latest/ link, or a Plex data
                                 directory recovered from another disk
  -t, --target DIR               Plex data directory to restore into
                                 (default: $TARGET)
  -m, --mode full|essential      What to restore (default: $MODE)
      --owner USER:GROUP         Owner applied after the copy (default: $OWNER)
      --service NAME             systemd unit of Plex (default: $PLEX_SERVICE)
      --disable-auto-empty-trash Set autoEmptyTrash="0" in the restored
                                 Preferences.xml so items on storage that is not
                                 mounted yet are not removed from libraries
      --allow-incomplete         Accept a snapshot without a COMPLETE marker
      --force                    Replace existing data (moved aside, not deleted)
  -n, --dry-run                  Print the plan without changing anything
  -h, --help                     Show this help
EOF
}

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }
plan() { printf 'PLAN: %s\n' "$*"; }
die() {
  printf '%s: error: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit 1
}

need_arg() {
  [[ $2 -ge 2 ]] || die "option $1 requires an argument"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -f | --from)
        need_arg "$1" $#
        SOURCE=$2
        shift 2
        ;;
      -t | --target)
        need_arg "$1" $#
        TARGET=$2
        shift 2
        ;;
      -m | --mode)
        need_arg "$1" $#
        MODE=$2
        shift 2
        ;;
      --owner)
        need_arg "$1" $#
        OWNER=$2
        shift 2
        ;;
      --service)
        need_arg "$1" $#
        PLEX_SERVICE=$2
        shift 2
        ;;
      --disable-auto-empty-trash)
        DISABLE_AUTO_EMPTY_TRASH=1
        shift
        ;;
      --allow-incomplete)
        ALLOW_INCOMPLETE=1
        shift
        ;;
      --force)
        FORCE=1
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

  [[ -n $SOURCE ]] || {
    usage >&2
    die "--from is required"
  }
  case $MODE in
    full | essential) ;;
    *) die "--mode must be 'full' or 'essential'" ;;
  esac
  [[ $OWNER =~ ^[^:]+:[^:]+$ ]] || die "--owner must be USER:GROUP"
  TARGET=${TARGET%/}
  [[ -n $TARGET ]] || die "--target / is a system directory; refusing"
  [[ $TARGET == /* ]] || die "--target must be an absolute path"
}

# Refuse targets that are obviously not a Plex data directory: well-known
# system or top-level directories, and existing non-empty directories that
# contain neither Preferences.xml nor "Plug-in Support". This protects
# against a mistyped --target being moved aside and chown'ed with --force.
check_target() {
  local t=$TARGET
  while [[ $t == *//* ]]; do t=${t//\/\//\/}; done
  case $t in
    */../* | */.. | */./* | */.)
      die "--target must not contain . or .. path segments"
      ;;
    / | /bin | /boot | /dev | /etc | /home | /lib | /lib64 | /media | /mnt | /opt | /proc | \
      /root | /run | /sbin | /srv | /sys | /tmp | /usr | /usr/* | /var | /var/lib | /var/log)
      die "--target $TARGET is a system or top-level directory; refusing"
      ;;
  esac
  if [[ $t =~ ^/home/[^/]+$ ]]; then
    die "--target $TARGET is a home directory; refusing"
  fi
  if [[ -d $TARGET && -n $(find "$TARGET" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
    [[ -e $TARGET/$PREFS_REL || -d "$TARGET/Plug-in Support" ]] ||
      die "--target $TARGET is not empty and does not look like a Plex data directory (no $PREFS_REL or Plug-in Support); refusing"
  fi
}

# Resolve the Plex data directory inside SOURCE. Prints the directory.
resolve_source() {
  local src=${1%/}
  if [[ -f $src/plex/$PREFS_REL || -d $src/plex/$DB_REL ]]; then
    if [[ ! -e $src/COMPLETE && $ALLOW_INCOMPLETE -eq 0 ]]; then
      die "snapshot $src has no COMPLETE marker (interrupted backup?); use --allow-incomplete to accept it"
    fi
    printf '%s\n' "$src/plex"
  elif [[ -f $src/$PREFS_REL || -d $src/$DB_REL ]]; then
    printf '%s\n' "$src"
  else
    die "$src does not look like a Plex snapshot or data directory (no $PREFS_REL or $DB_REL)"
  fi
}

plex_is_running() {
  if systemctl is-active --quiet "$PLEX_SERVICE" 2>/dev/null; then
    return 0
  fi
  if command -v pgrep >/dev/null 2>&1 && pgrep -x 'Plex Media Serv' >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# True when the restore would replace existing data in TARGET.
target_has_data() {
  if [[ $MODE == essential ]]; then
    [[ -e $TARGET/$PREFS_REL || -e $TARGET/$DB_REL ]]
  else
    [[ -d $TARGET ]] && [[ -n $(find "$TARGET" -mindepth 1 -maxdepth 1 -print -quit) ]]
  fi
}

# Set autoEmptyTrash="0" on the <Preferences> element (sed keeps the script
# free of a Python dependency; Preferences.xml is a single element).
set_auto_empty_trash_off() {
  local prefs=$1
  if grep -q 'autoEmptyTrash="' "$prefs"; then
    sed -i 's/autoEmptyTrash="[^"]*"/autoEmptyTrash="0"/' "$prefs"
  else
    sed -i 's/<Preferences\([[:space:]/>]\)/<Preferences autoEmptyTrash="0"\1/' "$prefs"
  fi
}

do_or_plan() {
  # Run a command, or print it in dry-run mode.
  if [[ $DRY_RUN -eq 1 ]]; then
    plan "run: $*"
  else
    "$@"
  fi
}

main() {
  parse_args "$@"

  if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
    die "must run as root; use --dry-run to preview"
  fi

  local src
  src=$(resolve_source "$SOURCE")
  check_target

  if plex_is_running; then
    die "Plex is running; stop it first (systemctl stop $PLEX_SERVICE) and re-run"
  fi

  local stamp aside=""
  stamp=$(date +%Y%m%d-%H%M%S)

  if target_has_data; then
    if [[ $FORCE -eq 0 ]]; then
      die "target $TARGET already contains Plex data; refusing to overwrite without --force"
    fi
    aside=".before-restore-$stamp"
  fi

  if [[ $DRY_RUN -eq 0 ]]; then
    local user=${OWNER%%:*}
    id -u "$user" >/dev/null 2>&1 || [[ $user =~ ^[0-9]+$ ]] ||
      die "owner user '$user' does not exist (is Plex installed?)"
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    plan "source: $src"
    plan "target: $TARGET (mode: $MODE)"
  fi

  if [[ $MODE == full ]]; then
    if [[ -n $aside ]]; then
      do_or_plan mv -- "$TARGET" "$TARGET$aside"
    fi
    do_or_plan mkdir -p -- "$TARGET"
    do_or_plan rsync -aH --exclude=/Cache/ --exclude=/plexmediaserver.pid "$src/" "$TARGET/"
  else
    if [[ -n $aside ]]; then
      if [[ -e $TARGET/$DB_REL ]]; then
        do_or_plan mv -- "$TARGET/$DB_REL" "$TARGET/$DB_REL$aside"
      fi
      if [[ -e $TARGET/$PREFS_REL ]]; then
        do_or_plan mv -- "$TARGET/$PREFS_REL" "$TARGET/$PREFS_REL$aside"
      fi
    fi
    do_or_plan mkdir -p -- "$TARGET/$DB_REL"
    if [[ -d $src/$DB_REL ]]; then
      do_or_plan rsync -a "$src/$DB_REL/" "$TARGET/$DB_REL/"
    else
      log "warning: source has no $DB_REL"
    fi
    if [[ -f $src/$PREFS_REL ]]; then
      do_or_plan cp -a -- "$src/$PREFS_REL" "$TARGET/$PREFS_REL"
    else
      log "warning: source has no $PREFS_REL"
    fi
  fi

  if [[ $DISABLE_AUTO_EMPTY_TRASH -eq 1 ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      plan "set autoEmptyTrash=\"0\" in $TARGET/$PREFS_REL"
    elif [[ -f $TARGET/$PREFS_REL ]]; then
      set_auto_empty_trash_off "$TARGET/$PREFS_REL"
    else
      log "warning: $TARGET/$PREFS_REL not found; autoEmptyTrash unchanged"
    fi
  fi

  do_or_plan chown -R -- "$OWNER" "$TARGET"

  if [[ $DRY_RUN -eq 1 ]]; then
    log "dry run: no changes made"
    return 0
  fi
  if [[ -n $aside ]]; then
    log "previous data kept with suffix $aside"
  fi
  log "restore complete; start Plex with: systemctl start $PLEX_SERVICE"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
