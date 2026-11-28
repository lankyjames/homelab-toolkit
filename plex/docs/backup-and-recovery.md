# Plex Media Server: backup and recovery runbook

This runbook covers a Plex Media Server installed from the official `.deb`
package on Debian or Ubuntu, with its data in the default location:

```
/var/lib/plexmediaserver/Library/Application Support/Plex Media Server
```

It has three parts:

1. [Nightly snapshot backups to a dedicated disk](#1-nightly-snapshot-backups)
2. [Restoring from a snapshot](#2-restoring-from-a-snapshot)
3. [Recovering Plex data from an old server's disk](#3-recovering-from-an-old-servers-disk)

Commands use placeholders such as `/dev/sdX`. **Check every device name with
`lsblk` before running anything destructive.**

## What Plex keeps where

| Path (relative to the data directory) | Content | Needed for a restore? |
|---|---|---|
| `Preferences.xml` | Server identity, claim token, settings | Yes |
| `Plug-in Support/Databases/` | Libraries, watch history, collections, playlists | Yes (keep `-wal`/`-shm` files) |
| `Metadata/` | Posters, artwork, metadata bundles | Recommended (otherwise re-downloaded) |
| `Media/` | Generated chapter and video preview thumbnails | Optional (regenerated, slowly) |
| `Cache/` | Disposable cache | No |

## 1. Nightly snapshot backups

`plex/backup/plex-backup.sh` creates a dated snapshot on every run. Unchanged
files are hardlinked against the previous snapshot (`rsync --link-dest`), so
each snapshot looks complete but only changed files use new space. Plex is
stopped during the copy so its SQLite databases are consistent, then started
again (also when the copy fails). By default the newest 14 complete
snapshots are kept.

### 1.1 Prepare a backup disk (destroys its contents)

Identify the disk by size, model and serial; do not rely on the `sdX` letter,
which can change between boots:

```bash
lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,LABEL,MOUNTPOINTS
sudo wipefs -n /dev/sdX          # lists signatures without erasing
```

When you are certain `/dev/sdX` is the empty backup disk:

```bash
sudo wipefs --all /dev/sdX
printf 'label: gpt\ntype=L\n' | sudo sfdisk /dev/sdX
sudo partprobe /dev/sdX && sudo udevadm settle
sudo mkfs.ext4 -L plex-backup /dev/sdX1
```

The label `plex-backup` is what the backup script checks before writing, so
it never fills the root filesystem when the disk is missing.

### 1.2 Mount it permanently

```bash
sudo mkdir -p /mnt/backup
uuid=$(sudo blkid -s UUID -o value /dev/sdX1)
sudo cp -a /etc/fstab "/etc/fstab.bak-$(date +%Y%m%d-%H%M%S)"
printf 'UUID=%s /mnt/backup ext4 defaults,nofail 0 2\n' "$uuid" | sudo tee -a /etc/fstab
sudo systemctl daemon-reload
sudo mount /mnt/backup
findmnt /mnt/backup
```

`nofail` lets the server boot if the backup disk fails.

### 1.3 Install the script and timer

From the repository root:

```bash
sudo apt-get install -y rsync
sudo install -m 0700 plex/backup/plex-backup.sh /usr/local/sbin/plex-backup
sudo install -m 0700 plex/backup/plex-restore.sh /usr/local/sbin/plex-restore
sudo install -m 0644 plex/backup/systemd/plex-backup.service /etc/systemd/system/
sudo install -m 0644 plex/backup/systemd/plex-backup.timer /etc/systemd/system/
# Optional overrides
sudo install -m 0600 plex/backup/plex-backup.env.example /etc/default/plex-backup
sudo systemctl daemon-reload
```

Preview, then run the first backup manually (the first run copies everything):

```bash
sudo plex-backup --dry-run
sudo systemctl start plex-backup.service
journalctl -u plex-backup.service -n 50
sudo ls -lah /mnt/backup/latest/
```

Enable the nightly timer (03:30 local time by default):

```bash
sudo systemctl enable --now plex-backup.timer
systemctl list-timers plex-backup.timer
```

To schedule in a specific time zone, copy
`systemd/plex-backup.timer.d/timezone.conf.example` to
`/etc/systemd/system/plex-backup.timer.d/timezone.conf`, set the zone,
then `sudo systemctl daemon-reload && sudo systemctl restart plex-backup.timer`.

### 1.4 What a snapshot contains

```
/mnt/backup/
  latest -> snapshots/20260101-033000
  snapshots/
    20260101-033000/
      plex/                  Plex data directory (without Cache/)
      etc.tar.gz             /etc, for rebuilding the host
      packages.tsv           installed packages (dpkg-query -W)
      manual-packages.txt    manually installed packages (apt-mark showmanual)
      storage.txt            lsblk -f
      COMPLETE               written last; snapshots without it are ignored
```

`etc.tar.gz` contains system secrets (for example SSH host keys). Keep the
backup disk physically and logically protected; snapshots are created with
`umask 077`.

## 2. Restoring from a snapshot

`plex/backup/plex-restore.sh` restores a snapshot (or any Plex data directory).
It refuses to run while Plex is active and refuses to replace existing data
unless `--force` is given; with `--force` the current data is **moved aside**
to `...before-restore-<timestamp>`, not deleted.

```bash
sudo systemctl stop plexmediaserver

# Preview
sudo plex-restore --from /mnt/backup/latest --force --dry-run

# Full restore of the newest snapshot
sudo plex-restore --from /mnt/backup/latest --force

# Or only settings and databases (artwork is downloaded again by Plex)
sudo plex-restore --from /mnt/backup/snapshots/20260101-033000 --mode essential --force

sudo systemctl start plexmediaserver
```

Rebuilding a whole host: install the same OS release, restore what you need
from `etc.tar.gz` selectively (do not untar it over a new system wholesale),
reinstall packages from `manual-packages.txt`, install Plex, then restore the
Plex data as above.

## 3. Recovering from an old server's disk

Use this when the old server no longer boots but its disk is readable, for
example in a USB dock attached to the new server.

### 3.1 Attach and identify the old disk

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS,MODEL
```

### 3.2 Resolve an LVM volume-group name collision

Ubuntu Server installs typically name the volume group `ubuntu-vg` on every
machine, so the old disk's group collides with the running system's:

```bash
sudo pvs -o pv_name,vg_name,vg_uuid
sudo vgs -o vg_name,vg_uuid,vg_attr
sudo lvs -a -o vg_name,lv_name,lv_size,lv_attr,devices
```

LVM warns that the VG name is used by two VGs. Rename **only the old disk's**
group, addressing it by the VG UUID shown next to the old disk's PV, and
activate it:

```bash
sudo vgrename <old-vg-uuid> oldplex-vg
sudo vgchange -ay oldplex-vg
```

This changes LVM metadata on the old disk; if you ever boot from it again,
its boot configuration has to be adjusted to the new name.

### 3.3 Mount it read-only

```bash
sudo mkdir -p /mnt/oldplex
sudo mount -t ext4 -o ro,noload /dev/oldplex-vg/ubuntu-lv /mnt/oldplex
```

`noload` skips the ext4 journal replay, which would otherwise write to the
disk even on a read-only mount. Do not run `fsck` on a disk you are
recovering from.

### 3.4 Copy the essential data first

Stop if you see I/O errors (`dmesg -T | tail`): repeated read errors or USB
resets mean the disk (or dock) is failing. In that case image it with GNU
`ddrescue` onto healthy storage and recover from the image instead.

Copy the small, critical files first, so they are safe even if the disk dies
during the larger copy:

```bash
OLD="/mnt/oldplex/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
sudo mkdir -p /srv/plex-recovery/essential/Databases
sudo cp -a "$OLD/Preferences.xml" /srv/plex-recovery/essential/
sudo rsync -a --info=progress2 "$OLD/Plug-in Support/Databases/" /srv/plex-recovery/essential/Databases/
```

### 3.5 Copy the rest, skipping Media/ and Cache/

```bash
sudo mkdir -p /srv/plex-recovery/full
sudo rsync -aH --info=progress2 --exclude='/Media/' --exclude='/Cache/' \
  "$OLD/" /srv/plex-recovery/full/
```

rsync exit code 23 with a few `read errors mapping` lines means individual
files (typically artwork) could not be read; Plex downloads those again.

Overlay the clean copies of the databases and preferences from step 3.4, in
case the full copy picked up damaged versions:

```bash
sudo mkdir -p "/srv/plex-recovery/full/Plug-in Support/Databases"
sudo rsync -a /srv/plex-recovery/essential/Databases/ "/srv/plex-recovery/full/Plug-in Support/Databases/"
sudo cp -a /srv/plex-recovery/essential/Preferences.xml /srv/plex-recovery/full/Preferences.xml
```

### 3.6 Restore into the new installation

Install Plex on the new server, stop it, then restore. `--disable-auto-empty-trash`
sets `autoEmptyTrash="0"` so items whose media storage is not mounted yet are
not removed from the libraries on the first scan:

```bash
sudo systemctl stop plexmediaserver
sudo plex-restore --from /srv/plex-recovery/full --force --disable-auto-empty-trash --dry-run
sudo plex-restore --from /srv/plex-recovery/full --force --disable-auto-empty-trash
```

Before starting Plex, mount the media storage at **the same paths** the old
server used (library paths are stored in the database) and make sure the
`plex` user can read it:

```bash
sudo -u plex ls /path/to/media
sudo systemctl start plexmediaserver
```

### 3.7 After the first start

- Check every library for items marked unavailable. **Do not empty the trash**
  until all of them are back; an unavailable item usually means a path or
  permission problem.
- Missing posters: run *Refresh All Metadata* on the affected library.
- Missing chapter or seek-preview thumbnails (they lived in the skipped
  `Media/` folder): Plex regenerates them during scheduled maintenance if the
  corresponding options are enabled; this can take a long time on large
  libraries.
- Re-enable *Empty trash automatically after every scan* in the server
  settings once everything is confirmed, if you used it before.
- Unmount the old disk: `sudo umount /mnt/oldplex && sudo vgchange -an oldplex-vg`.
