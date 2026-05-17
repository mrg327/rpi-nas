# Pi 5 home NAS with Supernote integration

A small, opinionated home-NAS setup for a Raspberry Pi 5. One Pi, four
ways to get at your files, plus optional automated backup for a Supernote
Manta.

## What you get

| Access method      | URL / path                              | Best for                          |
|--------------------|------------------------------------------|------------------------------------|
| **WebDAV (HTTPS)** | `https://pi-nas.local:8443/webdav/`     | Laptop browsers, devices that handle self-signed certs |
| **WebDAV (HTTP)**  | `http://pi-nas.local:8080/webdav/`      | **Supernote NetVirtualDisk** (doesn't accept self-signed certs) |
| **SMB / CIFS**     | `smb://pi-nas.local/<share>`            | Native Finder (macOS), File Explorer (Windows), Files (Linux) — feels like a real network drive |
| **Web GUI**        | `http://pi-nas.local:8090/`             | Quick file management from a phone or any browser, no client install |

All four hit the same files at `/srv/nas/shares/`, all use the same
username/password, all run as `www-data` so permissions stay consistent.

Plus an optional **automated backup puller** that pulls files from the
Manta's Browse & Access HTTP server while you're at home.

## Quick start

Everything is designed to be run from a directory in your home folder.
On the Pi:

```bash
# 1. Get the project into your home dir
cd ~
git clone <this repo> nas-setup
# (or scp it from your laptop: scp -r nas-setup/ user@pi-nas.local:~/)

# 2. Run setup
cd ~/nas-setup
sudo ./scripts/setup-nas.sh
```

The script will prompt for a password — that password becomes the login
for WebDAV, SMB, and the File Browser web GUI. Same user across all
three. You can override the defaults with env vars (see below).

The whole setup typically takes 3–5 minutes on a Pi 5. When it finishes
you'll see a summary listing every URL and the credentials to use.

**Run from `~/nas-setup/` on the Pi.** The scripts use their own location
to find sibling files (the puller's Python source, the systemd unit
files). They install themselves into `/srv/nas/` and `/etc/systemd/`, so
the home-dir copy is just the install source — you can keep it around
for re-runs, or delete it once everything's verified.

## Project layout

```
~/nas-setup/                       # what you cloned/scp'd
├── README.md
├── scripts/
│   ├── setup-nas.sh               # main installer (idempotent)
│   └── onboard-drive.sh           # later: add a dedicated drive
└── services/
    ├── supernote_sync.py          # backup puller source
    ├── supernote-sync.service     # systemd unit
    └── supernote-sync.timer       # systemd timer
```

After `setup-nas.sh` runs, you'll also have:

```
/srv/nas/                          # the NAS root (symlink to external disk later)
├── shares/
│   ├── supernote/
│   │   ├── current/               # automated mirror from the puller
│   │   ├── snapshots/             # YYYY-MM-DD/, hardlinked, ~free
│   │   └── inbox/                 # manual drop zone
│   ├── media/
│   └── documents/
├── config/
│   ├── webdav.htpasswd
│   └── supernote-sync.env
├── services/
│   └── supernote-puller/
└── logs/
    ├── supernote-sync.log
    └── filebrowser.log
```

## Configuration

All config knobs are env vars — override before running setup.

| Variable              | Default              | Purpose                                          |
|-----------------------|----------------------|--------------------------------------------------|
| `NAS_ROOT`            | `/srv/nas`           | Where everything lives                           |
| `NAS_QUOTA_GB`        | `128`                | Soft cap on the boot SSD. `0` disables.          |
| `STORAGE_DEVICE`      | *(empty)*            | Set to a block device for external storage       |
| `STORAGE_MOUNT`       | `/mnt/storage`       | Where the external disk gets mounted             |
| `FORMAT_DEVICE`       | `no`                 | Set `yes` to mkfs.ext4 the external device       |
| `WEBDAV_USER`         | `nasuser`            | Initial user (shared across WebDAV, SMB, GUI)    |
| `WEBDAV_PASSWORD`     | *(unset)*            | If unset, you'll be prompted. Used for all three services. |
| `WEBDAV_PORT`         | `8443`               | HTTPS port                                       |
| `WEBDAV_HTTP_PORT`    | `8080`               | HTTP port (for NetVirtualDisk)                   |
| `WEBDAV_ENABLE_HTTP`  | `yes`                | Set `no` to disable HTTP virtual host            |
| `ENABLE_SMB`          | `yes`                | Set `no` to skip Samba install                   |
| `ENABLE_FILEBROWSER`  | `yes`                | Set `no` to skip File Browser install            |
| `FILEBROWSER_PORT`    | `8090`               | Web GUI port                                     |
| `SERVER_NAME`         | `$(hostname).local`  | Apache `ServerName`                              |

Example: minimal install (WebDAV only, no Samba, no GUI):

```bash
sudo ENABLE_SMB=no ENABLE_FILEBROWSER=no ./scripts/setup-nas.sh
```

## How storage works

By default the NAS lives on your boot SSD at `/srv/nas/`. There's no
partition split — instead, the puller refuses to sync once usage exceeds
`NAS_QUOTA_GB` (default 128). It checks at the start of every run and
logs a warning at 90%.

When you eventually plug in a dedicated drive, run:

```bash
cd ~/nas-setup
sudo ./scripts/onboard-drive.sh /dev/sda    # whatever path the new disk gets
```

That script handles partition, format, mount, fstab, rsync of existing
data (preserving hardlinks for snapshot space savings), symlink swap,
and quota removal. It refuses to touch the boot disk, refuses to wipe an
existing filesystem without explicit consent, and is re-runnable if it
fails partway. Full details in `scripts/onboard-drive.sh --help`.

## Using the four access methods

### WebDAV (HTTP / HTTPS)

Apache + mod_dav serves the same content on both ports. HTTPS uses
Apache's snakeoil self-signed cert — clients will warn until you replace
it. HTTP is provided for clients that won't accept self-signed certs
(notably the Supernote NetVirtualDisk app).

Per-share URLs:

- `…/webdav/supernote/`
- `…/webdav/media/`
- `…/webdav/documents/`

**macOS Finder:** ⌘K → `https://pi-nas.local:8443/webdav/` → click through
cert warning → enter credentials.

**Windows:** "Map network drive" with the same URL. Note: Windows is
fussy about self-signed certs and may refuse without a registry tweak.
WinSCP or Cyberduck work as fallbacks.

**Linux (GNOME Files):** "Other Locations" → enter the URL.

### SMB / CIFS

Three shares — `supernote`, `media`, `documents` — all browseable from
your file manager once you're logged in.

**macOS Finder:** ⌘K → `smb://pi-nas.local` → enter credentials → you'll
see all three shares listed → pick one.

**Windows:** File Explorer → address bar → `\\pi-nas\supernote` (or
`\\<pi-ip>\supernote` if hostname doesn't resolve).

**Linux (GNOME Files):** "Other Locations" → enter
`smb://pi-nas.local/supernote`.

SMB feels the most "real network drive"-like — drag, drop, double-click
to open files in their native apps, no browser intermediary.

### Web GUI (File Browser)

Open `http://pi-nas.local:8090/` in any browser, log in. You'll see all
three shares, can navigate the file tree, upload/download files,
preview common formats (images, PDFs, text). Works great from a phone
when you're not near a computer.

File Browser has its own user system (separate from WebDAV/SMB), but
the script sets up an admin user with the same credentials by default.
Add more users from the GUI under Settings → Users if you want
read-only accounts for family members, etc.

## Connecting the Supernote (NetVirtualDisk)

NetVirtualDisk is the on-device WebDAV client (formerly named ServerLink,
introduced in firmware 3.24.39 in late 2025). It surfaces a WebDAV share
as another file root alongside `Note/`, `Document/`, etc.

1. On the Manta: **Settings → App Store**. Install **NetVirtualDisk** if
   it's not already there.
2. Open NetVirtualDisk → Add connection:

   | Field    | Value                                             |
   |----------|---------------------------------------------------|
   | Protocol | **HTTP** (HTTPS won't work with the snakeoil cert) |
   | Host     | Pi's reserved IP, e.g. `192.168.1.10`             |
   | Port     | `8080`                                            |
   | Path     | `/webdav/supernote`                               |
   | Username | the value you set (`nasuser` by default)          |
   | Password | the one you entered during setup                  |

3. Save. The connection appears as a new root folder on the device.
   Tap any file to download and open; long-press a local file → Upload
   to push it to the share.

**Auto-sync caveat:** NetVirtualDisk is *interactive* — you manually tap
to upload files. It does not push your handwritten notes to the share
automatically. For automated backup, use the puller (next section), or
move up to a Supernote Private Cloud install (well outside the scope of
this project — Docker + MariaDB + Redis, see Supernote's docs).

## Optional: the sync puller (automated backup)

The puller is an off-device Python service running on the Pi. It walks
the Manta's Browse & Access HTTP server periodically and downloads any
new or changed files, with hardlinked daily snapshots for versioning.

**This is what makes "auto-sync at home" actually automatic.** The flow:

1. You enable Browse & Access on the Manta when you arrive home (one
   swipe + one tap).
2. The systemd timer fires every 15 minutes.
3. The puller checks if the Manta is reachable. If yes, it diffs the
   file list against the local copy and downloads anything new.
4. On any successful sync, it creates a hardlink snapshot at
   `shares/supernote/snapshots/<today>/` — costs ~zero disk for daily
   versioning.
5. Snapshots older than 30 days get pruned.

### Initial setup

```bash
# Edit the config — set MANTA_HOST to your reserved Manta IP
sudo nano /srv/nas/config/supernote-sync.env

# On the Manta: open Browse & Access (note the IP shown matches what's
# in the env file — give the Manta a DHCP reservation so it doesn't drift)

# Trigger a run
sudo systemctl start supernote-sync.service
sudo journalctl -u supernote-sync.service -f
```

The first run downloads everything; subsequent runs only fetch changes.

### Trade-offs

- **Manta must have Browse & Access open** during sync. There's no
  background daemon on the device. In practice: toggle it on when you
  sit down at your desk; the timer takes care of the rest while you
  work; toggle it off before you leave.
- **One-way only.** Manta → NAS. Files you create in WebDAV/SMB/GUI
  don't automatically appear on the Manta — use NetVirtualDisk for
  that direction.
- **No mtime preserved** (Browse & Access doesn't expose it). The
  puller compares file sizes, so a file edited without changing size
  won't trigger re-pull. Fine for `.note` files (they grow as you
  write); imperfect for documents.

## Verification checklist

After running `setup-nas.sh`, walk through these:

```bash
# Services up
systemctl is-active apache2 smbd filebrowser.service
# → active (three lines)

# All ports listening
sudo ss -tlnp | grep -E '8080|8443|8090|139|445'
# → apache2 on 8080 and 8443, filebrowser on 8090, smbd on 139 and 445

# Apache config valid
sudo apache2ctl configtest          # → Syntax OK
sudo testparm -s /etc/samba/smb.conf >/dev/null && echo OK

# WebDAV responds (replace nasuser/PASS)
curl -ku nasuser:PASS https://localhost:8443/webdav/ | head -5
curl  -u nasuser:PASS http://localhost:8080/webdav/  | head -5

# SMB browseable
smbclient -L //localhost/ -U nasuser%PASS | grep -E 'supernote|media|documents'

# File Browser responds
curl -s http://localhost:8090/ | grep -i filebrowser

# Re-running the setup should report 0 changes
sudo ./scripts/setup-nas.sh | tail -5
```

If something fails, the journal logs are the first stop:

```bash
sudo journalctl -u apache2 -n 50 --no-pager
sudo journalctl -u smbd -n 50 --no-pager
sudo journalctl -u filebrowser.service -n 50 --no-pager
sudo journalctl -u supernote-sync.service -n 50 --no-pager
sudo tail -50 /var/log/apache2/nas-webdav-*-error.log
sudo tail -50 /srv/nas/logs/supernote-sync.log
```

## Adding more storage later

When the boot SSD's allocation gets tight, plug in a dedicated drive
and run:

```bash
cd ~/nas-setup
sudo ./scripts/onboard-drive.sh /dev/sda
```

Stages: validate device → partition → format (only if no FS, unless
`FORCE_FORMAT=yes`) → mount + fstab → stop services → rsync with
hardlink preservation → swap `/srv/nas` symlink → cleanup old data
(with confirmation) → lift quota → start services → verify.

Every stage is idempotent. If it fails partway — say, rsync hits a
permission error — fix the cause and re-run; it'll resume from where
it left off, not redo completed steps.

Useful flags:

| Env var          | Purpose                                                          |
|------------------|------------------------------------------------------------------|
| `FORCE_FORMAT`   | `yes` to wipe a disk that already has a filesystem (DESTRUCTIVE) |
| `SKIP_MIGRATION` | `yes` for a fresh start — drive becomes empty NAS root           |
| `KEEP_OLD_DATA`  | `yes` to keep `/srv/nas.old-*` backup after success              |
| `ASSUME_YES`     | `yes` to skip interactive confirmation prompts                   |

## Security notes

This setup is designed for a trusted home LAN. The defaults:

- **Self-signed HTTPS cert** → laptops will warn; the Supernote rejects.
  Fine for "click through" use. Replace with Let's Encrypt for real
  production.
- **HTTP enabled on port 8080** → Basic Auth in clear text. Acceptable
  on a home LAN where you trust everyone on the Wi-Fi. Disable with
  `WEBDAV_ENABLE_HTTP=no` once you have a real cert and the Supernote
  can use HTTPS.
- **SMB Basic Auth** → similar story; clear-text password over the wire.
- **No firewall config** → assume your router does the perimeter work.
  Do not port-forward any of these ports to the public internet.

If you want to expose this beyond your LAN, run it behind a reverse
proxy with a real cert, restrict by IP, and add MFA at the proxy layer.
Beyond the scope of this project.

## Uninstall

```bash
sudo systemctl disable --now supernote-sync.timer supernote-sync.service \
                              filebrowser.service apache2 smbd nmbd
sudo rm /etc/systemd/system/supernote-sync.{service,timer} \
        /etc/systemd/system/filebrowser.service
sudo a2dissite nas-webdav.conf
sudo apt remove --purge -y apache2 samba samba-common-bin
sudo rm -rf /usr/local/bin/filebrowser /var/lib/filebrowser
# Data in /srv/nas is left alone — delete by hand if you want it gone.
```
