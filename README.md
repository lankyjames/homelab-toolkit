# homelab-toolkit

Scripts, Compose templates and runbooks for a self-hosted homelab: Plex Media
Server backup and recovery, media housekeeping, a local AI stack, Vaultwarden
behind Caddy, and a Proxmox VE repository fix.

## Overview

Each component is independent. Copy the folder you need; nothing here
depends on a framework or on the other components.

```
plex/
  backup/      plex-backup.sh, plex-restore.sh, systemd units, env example
  convert/     vaapi-hevc-convert.sh   (AV1 -> HEVC with Intel VAAPI)
  organize/    media_organizer.py      (loose files -> per-title folders)
  docs/        backup-and-recovery.md  (runbook)
stacks/
  local-ai/            Ollama + Open WebUI + SearXNG + Crawl4AI (compose, .env.example, runbook)
  vaultwarden-caddy/   Vaultwarden behind Caddy with DNS-01 certificates
proxmox/
  pve-no-subscription-repos.sh
tests/         container shell tests with stubbed tools, Python unit tests, lint script
```

## Problem

Homelab setups tend to accumulate one-off commands typed during a rebuild or
an outage. These tools turn those commands into repeatable, parameterized
scripts with dry-run modes and guard rails: a Plex backup that cannot fill the
root disk when the backup drive is missing, a restore that refuses to
overwrite a live server, a converter that never deletes a source before the
output has been verified, and Compose templates without hard-coded secrets.

## Audience

Homelab and self-hosting users comfortable with a Linux shell, systemd and
Docker Compose.

## Contents

| Path | Purpose | Testing status |
|---|---|---|
| `plex/backup/plex-backup.sh` | Nightly hardlinked rsync snapshots of Plex data, with label/mount guard, service stop/start, system info capture and retention | **Tested** (18 container tests; hardlinking itself not exercised, see below) |
| `plex/backup/plex-restore.sh` | Restore a snapshot or recovered data directory (full or essential), refuses while Plex runs, without `--force`, or for a target that does not look like Plex data | **Tested** (21 container tests) |
| `plex/backup/systemd/` | `plex-backup.service` / `.timer`, optional time-zone drop-in | Statically validated (reviewed) |
| `plex/docs/backup-and-recovery.md` | Backup disk preparation, restore, recovery from an old server disk (LVM name collision, read-only mount) | Documentation |
| `plex/convert/vaapi-hevc-convert.sh` | Batch-convert AV1 (or other) 8-bit SDR video to HEVC with Intel VAAPI, verify, optionally delete originals | **Tested** (15 container tests, ffmpeg stubbed) |
| `plex/organize/media_organizer.py` | Move loose media files and their companions into `Title (Year)/` folders | **Tested** (32 unit tests) |
| `stacks/local-ai/` | Compose stack for Ollama, Open WebUI, SearXNG and Crawl4AI on an NVIDIA host, plus setup runbook | Statically validated (yamllint, manual review) |
| `stacks/vaultwarden-caddy/` | Vaultwarden behind a custom Caddy build using ACME DNS-01 with a configurable DNS provider; multi-site Caddyfile | Statically validated (yamllint, manual review) |
| `proxmox/pve-no-subscription-repos.sh` | Switch Proxmox VE 9 from enterprise to no-subscription repositories (Ceph repository only where Ceph is present, by default) | **Tested** (14 container tests on a temporary root) |

"Tested" means automated tests exercise the script's logic (argument parsing,
dry-run plans, guard rails and file operations on synthetic data) with system
tools such as `rsync`, `ffmpeg`, `ffprobe` and `systemctl` replaced by stubs.
None of the scripts were run against real Plex servers, GPUs or Proxmox hosts
as part of these tests. Nothing here is production-certified.

For `plex-backup.sh` this means the tests check the rsync command line
(including `--link-dest`), snapshot naming, the `latest` link, retention and
failure handling, but the rsync stub is a plain copy: hardlinking of unchanged
files and the resulting space savings are rsync's own behaviour and are not
exercised by the tests.

## Requirements

| Component | Requirements |
|---|---|
| Plex backup/restore | Debian/Ubuntu, Bash 4.4+, rsync, systemd, util-linux (`flock`, `findmnt`, `mountpoint`), root |
| VAAPI converter | Bash 4.4+, ffmpeg and ffprobe with VAAPI, an Intel GPU with the iHD driver (`intel-media-va-driver`) |
| Media organizer | Python 3.9+ (standard library only) |
| Stacks | Docker Engine with the Compose plugin; the local AI stack also needs an NVIDIA GPU and the NVIDIA Container Toolkit |
| Proxmox script | Proxmox VE 9 (Debian 13 "trixie"), root |

## Installation

Clone the repository and copy what you need, for example:

```bash
sudo install -m 0700 plex/backup/plex-backup.sh /usr/local/sbin/plex-backup
sudo install -m 0700 plex/backup/plex-restore.sh /usr/local/sbin/plex-restore
sudo install -m 0755 plex/convert/vaapi-hevc-convert.sh /usr/local/bin/vaapi-hevc-convert
sudo install -m 0755 plex/organize/media_organizer.py /usr/local/bin/media-organizer
```

The full Plex backup installation, including the systemd timer, is in
[plex/docs/backup-and-recovery.md](plex/docs/backup-and-recovery.md).

## Configuration

- **Plex backup:** command-line options or environment variables
  (`PLEX_BACKUP_ROOT`, `PLEX_BACKUP_LABEL`, `PLEX_BACKUP_RETAIN`,
  `PLEX_DATA_DIR`, `PLEX_SERVICE`); for the systemd service put them in
  `/etc/default/plex-backup` (see `plex/backup/plex-backup.env.example`).
- **Stacks:** copy `.env.example` to `.env` in the stack folder and edit it.
  Every variable used by the compose files is listed there; `.env` is ignored
  by git.
- Everything else is configured with command-line options (`--help`).

## Usage

### Plex backup and restore

```bash
sudo plex-backup --dry-run                         # show the plan
sudo plex-backup                                   # snapshot to /mnt/backup
sudo plex-backup --backup-root /srv/plex-backups --label "" --no-mount-check --retain 7

sudo systemctl stop plexmediaserver
sudo plex-restore --from /mnt/backup/latest --force --dry-run
sudo plex-restore --from /mnt/backup/latest --force
sudo plex-restore --from /srv/plex-recovery/full --mode essential --force --disable-auto-empty-trash
sudo systemctl start plexmediaserver
```

### VAAPI converter

```bash
vaapi-hevc-convert --dir /srv/media/videos --dry-run
vaapi-hevc-convert --dir /srv/media/videos --codecs av1,vp9 --qp 24
vaapi-hevc-convert --dir /srv/media/videos --delete-original   # only after you trust the results
```

Files that are HDR, high bit depth, already HEVC, or have an existing output
are skipped. Outputs are named `<name>.hevc.mkv`.

### Media organizer

```text
$ media-organizer /srv/media/films
WOULD MOVE: Example Documentary 1999.mkv -> Example Documentary (1999)/Example Documentary 1999.mkv
WOULD MOVE: Example Film (2001).en.srt -> Example Film (2001)/Example Film (2001).en.srt
WOULD MOVE: Example Film (2001).mkv -> Example Film (2001)/Example Film (2001).mkv

Unmatched files:
  notes.txt

Summary: 3 to move, 0 groups skipped, 1 unmatched
Dry run only. Re-run with --apply to move the files.

$ media-organizer /srv/media/films --apply
```

Folder names follow Plex's movie naming convention, `Title (Year)`. Local
extras named with Plex's suffixes (`-trailer`, `-featurette`,
`-behindthescenes`, `-deleted`, `-interview`, `-scene`, `-short`, `-other`)
and companion files such as subtitles and artwork move with their film.
`--folder-name stem` uses the video filename unchanged as the folder name
instead of the parsed `Title (Year)`.

### Stacks

See [stacks/local-ai/README.md](stacks/local-ai/README.md) and
[stacks/vaultwarden-caddy/README.md](stacks/vaultwarden-caddy/README.md).

### Proxmox VE 9 no-subscription repositories

```bash
sudo ./proxmox/pve-no-subscription-repos.sh --dry-run
sudo ./proxmox/pve-no-subscription-repos.sh            # also runs apt-get update
sudo ./proxmox/pve-no-subscription-repos.sh --with-ceph  # always add the Ceph repository
sudo ./proxmox/pve-no-subscription-repos.sh --no-ceph    # never touch Ceph sources
```

Ceph handling: by default (auto) the Ceph no-subscription repository is
written only if the host already has a Ceph repository file (`ceph.sources`
or `ceph.list`, as a fresh Proxmox VE 9 install does) or a Ceph configuration
(`/etc/pve/ceph.conf`). Hosts without either get no Ceph repository. Use
`--no-ceph` to leave existing Ceph sources exactly as they are.

Changed files are backed up to `/var/backups/pve-repo-switch-<timestamp>/`.
The Proxmox VE web UI also offers this under *Node > Updates > Repositories*.

## Safety

| Script | Changes | Guard rails |
|---|---|---|
| `plex-backup.sh` | Stops and starts Plex; writes snapshots; deletes snapshots beyond the retention count | `--dry-run`; refuses unless the backup root is a mount point with the expected filesystem label; lock file; restarts Plex on failure; removes incomplete snapshots; only `COMPLETE` snapshots count for retention |
| `plex-restore.sh` | Writes into the Plex data directory; changes ownership | `--dry-run`; refuses while Plex runs (systemd state and process check); refuses to replace data without `--force`; refuses system/top-level targets and non-empty targets without `Preferences.xml` or `Plug-in Support`; existing data is moved aside, never deleted |
| `vaapi-hevc-convert.sh` | Writes new files; deletes sources only with `--delete-original` | `--dry-run`; full decode verification before finalising; no overwrite (`mv -n`); temp files cleaned on failure and Ctrl+C |
| `media_organizer.py` | Moves files | Dry run by default (`--apply` to move); skips a whole group if any destination exists |
| `pve-no-subscription-repos.sh` | Rewrites apt source files | `--dry-run`; PVE 9 check (override with `--force`); backups of every changed file; idempotent |

Scripts that change system state require root and refuse to run without it
unless `--dry-run` is used. Backup snapshots include `/etc`, which contains
secrets; protect the backup disk accordingly.

## Limitations

- Plex scripts assume the Debian/Ubuntu package layout and systemd unit name
  (`plexmediaserver`); Docker or Snap installs need `--source`/`--target`
  and `--service` adjustments, or a different approach.
- Backups are local snapshots on one disk; they do not replace an off-site copy.
- The converter targets Intel VAAPI (`hevc_vaapi`) and 8-bit SDR sources.
  HDR and 10-bit sources are skipped rather than tone-mapped. Audio is
  re-encoded to AAC. GPU decoding (`--hw-decode`) did not materially speed
  up encoding in informal use; encoding is usually the bottleneck.
- The organizer works on one folder level and parses only `Title (Year)`
  style names; it does not look anything up online.
- The Compose templates were not started as part of the tests; image tags in
  `.env.example` are examples and should be checked before use.
- The Proxmox script handles the standard repository files; custom source
  files are left alone.

## Testing

```bash
# Static checks (shellcheck, shfmt, ruff, yamllint; actionlint if installed)
bash tests/lint.sh

# Python unit tests (synthetic temp directories)
python3 -I tests/test_media_organizer.py

# Shell tests in a disposable container without network access
podman run --rm --network=none -v "$PWD:/src:ro,Z" docker.io/library/ubuntu:24.04 bash /src/tests/run.sh
```

Current results: 68 shell tests and 32 Python tests pass; shellcheck, shfmt,
ruff, yamllint and actionlint report no findings. The shell tests replace
`rsync`, `ffmpeg`, `ffprobe`, `systemctl`, `mountpoint`, `findmnt`, `lsblk`,
`pgrep`, `pveversion` and `apt-get` with stubs from `tests/stubs/`, and work
only inside temporary directories. CI (`.github/workflows/ci.yml`) runs the
same checks, including actionlint on the workflow file.

Compose files were validated with yamllint and reviewed by hand; no compose
engine was available offline to render them.

## AI-assisted development

These tools were developed with AI assistance: initial implementations were
generated iteratively with an AI assistant from the maintainer's
requirements, then consolidated, refactored, sanitized, and tested by the
maintainer. Review every script before use in your environment.

## License

[MIT](LICENSE)
