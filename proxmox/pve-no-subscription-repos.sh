#!/usr/bin/env bash
#
# pve-no-subscription-repos.sh - switch a Proxmox VE 9 (Debian 13 "trixie")
# host from the enterprise repositories to the no-subscription repositories.
#
# Without a subscription key, the enterprise repositories answer apt with
# "401 Unauthorized". This script:
#   * disables every stanza in pve-enterprise.sources (deb822) by setting
#     "Enabled: false", and comments out a legacy pve-enterprise.list;
#   * writes proxmox.sources with the pve-no-subscription component;
#   * Ceph (default "auto"): replaces ceph.sources with the Ceph
#     no-subscription repository only when the host already has a Ceph
#     repository file (ceph.sources or ceph.list) or Ceph is configured
#     (/etc/pve/ceph.conf); otherwise no Ceph repository is added.
#     --with-ceph always writes it, --no-ceph never touches Ceph sources;
#   * runs apt-get update (unless --no-update).
# Every file it changes is first copied to a timestamped backup directory.
# Running it again is safe: unchanged files are left alone.
#
# The no-subscription repository is intended for testing and non-production
# use; see the Proxmox VE package repository documentation.

set -euo pipefail

readonly SCRIPT_NAME=${0##*/}

ROOT=/
SUITE=trixie
CEPH_RELEASE=squid
CEPH_MODE=auto
RUN_UPDATE=1
FORCE=0
DRY_RUN=0
BACKUP_DIR=""

readonly MIRROR=http://download.proxmox.com/debian
readonly KEYRING=/usr/share/keyrings/proxmox-archive-keyring.gpg

usage() {
  cat <<EOF
Usage: $SCRIPT_NAME [options]

Switch Proxmox VE 9 apt sources to the no-subscription repositories.

Options:
      --suite NAME         Debian suite (default: $SUITE)
      --ceph-release NAME  Ceph release for the Ceph repository (default: $CEPH_RELEASE)
      --with-ceph          Always write the Ceph no-subscription repository
      --no-ceph            Never touch Ceph repository files
                           (default: only update Ceph sources if the host
                           already has a Ceph repository file or ceph.conf)
      --no-update          Do not run apt-get update afterwards
      --backup-dir DIR     Where to copy changed files
                           (default: /var/backups/pve-repo-switch-<timestamp>)
      --root DIR           Operate on another root filesystem (testing, chroots)
      --force              Run even if the host does not report Proxmox VE 9
  -n, --dry-run            Show what would change; change nothing
  -h, --help               Show this help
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
      --suite)
        need_arg "$1" $#
        SUITE=$2
        shift 2
        ;;
      --ceph-release)
        need_arg "$1" $#
        CEPH_RELEASE=$2
        shift 2
        ;;
      --with-ceph)
        CEPH_MODE=yes
        shift
        ;;
      --no-ceph)
        CEPH_MODE=no
        shift
        ;;
      --no-update)
        RUN_UPDATE=0
        shift
        ;;
      --backup-dir)
        need_arg "$1" $#
        BACKUP_DIR=$2
        shift 2
        ;;
      --root)
        need_arg "$1" $#
        ROOT=$2
        shift 2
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
  [[ $SUITE =~ ^[a-z]+$ ]] || die "--suite must be a lowercase codename"
  [[ $CEPH_RELEASE =~ ^[a-z]+$ ]] || die "--ceph-release must be a lowercase codename"
  ROOT=${ROOT%/}
}

pve_sources() {
  cat <<EOF
Types: deb
URIs: $MIRROR/pve
Suites: $SUITE
Components: pve-no-subscription
Signed-By: $KEYRING
EOF
}

ceph_sources() {
  cat <<EOF
Types: deb
URIs: $MIRROR/ceph-$CEPH_RELEASE
Suites: $SUITE
Components: no-subscription
Signed-By: $KEYRING
EOF
}

# Read a deb822 file on stdin; print it with every stanza disabled.
disable_deb822() {
  awk '
    function flush() { if (in_stanza) print "Enabled: false"; in_stanza = 0 }
    /^[[:space:]]*$/ { flush(); print; next }
    /^#/ { print; next }
    /^Enabled:/ { in_stanza = 1; next }
    { in_stanza = 1; print }
    END { flush() }
  '
}

# Read a one-line-style .list file; print it with deb lines commented out.
disable_list() {
  sed -E 's/^([[:space:]]*)(deb(-src)?[[:space:]])/\1# \2/'
}

backup_file() {
  local file=$1
  [[ -e $file ]] || return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    plan "back up $file to $BACKUP_DIR/"
    return 0
  fi
  mkdir -p -- "$BACKUP_DIR"
  cp -a -- "$file" "$BACKUP_DIR/"
}

# Write content from stdin to $1 if it differs from the current content.
write_if_changed() {
  local file=$1 new
  new=$(cat)
  if [[ -f $file && $(cat -- "$file") == "$new" ]]; then
    log "unchanged: $file"
    return 0
  fi
  backup_file "$file"
  if [[ $DRY_RUN -eq 1 ]]; then
    plan "write $file:"
    printf '%s\n' "$new" | sed 's/^/    /'
    return 0
  fi
  printf '%s\n' "$new" >"$file"
  chmod 0644 -- "$file"
  log "wrote: $file"
}

check_host() {
  local version=""
  if command -v pveversion >/dev/null 2>&1; then
    version=$(pveversion 2>/dev/null || true)
  fi
  if [[ $version =~ pve-manager/9\. ]]; then
    return 0
  fi
  if [[ $FORCE -eq 1 ]]; then
    log "warning: Proxmox VE 9 not detected (${version:-pveversion unavailable}); continuing because of --force"
    return 0
  fi
  die "Proxmox VE 9 not detected (${version:-pveversion unavailable}); use --force to continue anyway"
}

main() {
  parse_args "$@"

  if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
    die "must run as root; use --dry-run to preview"
  fi
  if [[ -z $ROOT ]]; then
    check_host
  fi

  local dir="$ROOT/etc/apt/sources.list.d"
  [[ -d $dir ]] || die "apt sources directory not found: $dir"
  if [[ -z $BACKUP_DIR ]]; then
    BACKUP_DIR="$ROOT/var/backups/pve-repo-switch-$(date +%Y%m%d-%H%M%S)"
  fi

  # write_if_changed reads all of stdin before it writes, so reading and
  # writing the same file in one pipeline is safe here.
  # shellcheck disable=SC2094
  if [[ -f $dir/pve-enterprise.sources ]]; then
    disable_deb822 <"$dir/pve-enterprise.sources" | write_if_changed "$dir/pve-enterprise.sources"
  fi
  # shellcheck disable=SC2094
  if [[ -f $dir/pve-enterprise.list ]]; then
    disable_list <"$dir/pve-enterprise.list" | write_if_changed "$dir/pve-enterprise.list"
  fi

  pve_sources | write_if_changed "$dir/proxmox.sources"

  local use_ceph=0
  case $CEPH_MODE in
    yes) use_ceph=1 ;;
    auto)
      if [[ -e $dir/ceph.sources || -e $dir/ceph.list || -e $ROOT/etc/pve/ceph.conf ]]; then
        use_ceph=1
      else
        log "no Ceph repository or ceph.conf found; skipping Ceph sources (use --with-ceph to add them)"
      fi
      ;;
  esac
  if [[ $use_ceph -eq 1 ]]; then
    ceph_sources | write_if_changed "$dir/ceph.sources"
    # shellcheck disable=SC2094
    if [[ -f $dir/ceph.list ]]; then
      disable_list <"$dir/ceph.list" | write_if_changed "$dir/ceph.list"
    fi
  fi

  if [[ $RUN_UPDATE -eq 1 ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      plan "run: apt-get update"
    elif [[ -n $ROOT ]]; then
      log "skipping apt-get update for alternate root $ROOT"
    else
      apt-get update
    fi
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    log "dry run: no changes made"
  fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
