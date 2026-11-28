# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-11-27

### Added

- `plex/backup/plex-backup.sh`: hardlinked rsync snapshots of Plex Media Server
  data with mount and label guard, lock file, service stop/start, system
  information capture, retention and dry-run mode; systemd service and timer.
- `plex/backup/plex-restore.sh`: full or essential restore from a snapshot or a
  recovered data directory; refuses while Plex runs, without `--force`, or
  for targets that do not look like Plex data; dry-run mode; optional
  `autoEmptyTrash` disable.
- `plex/docs/backup-and-recovery.md`: backup, restore and old-disk recovery runbook.
- `plex/convert/vaapi-hevc-convert.sh`: Intel VAAPI batch converter to HEVC
  with verification, skip rules for HDR and high bit depth, dry-run mode and
  opt-in deletion of originals.
- `plex/organize/media_organizer.py`: moves loose media files and companions
  into Plex-style `Title (Year)` folders; dry run by default.
- `stacks/local-ai`: Compose stack for Ollama, Open WebUI, SearXNG and
  Crawl4AI with `.env.example` and setup runbook.
- `stacks/vaultwarden-caddy`: Vaultwarden behind a custom Caddy build using
  ACME DNS-01 with a configurable DNS provider; multi-site Caddyfile snippets;
  LAN-only access for the vault by default.
- `proxmox/pve-no-subscription-repos.sh`: Proxmox VE 9 no-subscription
  repository switch with backups, idempotency, dry-run mode and Ceph
  repository detection (`--with-ceph` / `--no-ceph`).
- Container shell tests with stubbed system tools, Python unit tests, lint
  script and GitHub Actions CI.
