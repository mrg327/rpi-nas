#!/usr/bin/env python3
"""
supernote_sync.py — pull files from a Supernote Manta's Browse & Access
HTTP server into a local sync target, with optional dated snapshots.

The Manta exposes an HTTP server (default port 8089) when Browse & Access
is open on the device. The protocol is undocumented; this script uses the
JSON-ish file-listing endpoint that the built-in web UI calls, falling
back to HTML scraping if the JSON endpoint is unavailable.

Run from systemd timer or cron. Idempotent — re-running only copies
changed files.

Config is read from environment variables (see supernote-sync.env).
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import logging
import os
import re
import shutil
import sys
import time
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Iterable
from urllib.parse import quote, urljoin
from urllib.request import Request, urlopen
from urllib.error import URLError, HTTPError


# ─── Single-run lock ────────────────────────────────────────────────────────

@contextmanager
def single_instance(lock_path: Path):
    """Prevent concurrent runs. If another process holds the lock, exit cleanly."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fh = open(lock_path, "w")
    try:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            logging.info("Another sync is already running; exiting.")
            yield False
            return
        fh.write(str(os.getpid()))
        fh.flush()
        yield True
    finally:
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
        except OSError:
            pass
        fh.close()


# ─── Config ─────────────────────────────────────────────────────────────────

@dataclass
class Config:
    host: str
    port: int
    target: Path
    snapshot_dir: Path
    retention_days: int
    log_file: Path
    nas_root: Path
    quota_gb: int

    @classmethod
    def from_env(cls) -> "Config":
        return cls(
            host=os.environ.get("MANTA_HOST", "").strip(),
            port=int(os.environ.get("MANTA_PORT", "8089")),
            target=Path(os.environ["SYNC_TARGET"]),
            snapshot_dir=Path(os.environ["SNAPSHOT_DIR"]),
            retention_days=int(os.environ.get("SNAPSHOT_RETENTION_DAYS", "30")),
            log_file=Path(os.environ.get("LOG_FILE", "/tmp/supernote-sync.log")),
            nas_root=Path(os.environ.get("NAS_ROOT", "/srv/nas")),
            quota_gb=int(os.environ.get("NAS_QUOTA_GB", "0")),
        )

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"


# ─── Logging ────────────────────────────────────────────────────────────────

def setup_logging(log_file: Path) -> None:
    log_file.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        handlers=[
            logging.FileHandler(log_file),
            logging.StreamHandler(sys.stdout),
        ],
    )


# ─── Manta HTTP client ──────────────────────────────────────────────────────

class MantaClient:
    """Talks to the Browse & Access HTTP server on the device."""

    def __init__(self, base_url: str, timeout: int = 15):
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout

    def _get(self, path: str) -> bytes:
        url = urljoin(self.base_url + "/", path.lstrip("/"))
        req = Request(url, headers={"User-Agent": "supernote-sync/1.0"})
        with urlopen(req, timeout=self.timeout) as resp:
            return resp.read()

    def reachable(self) -> bool:
        try:
            self._get("/")
            return True
        except (URLError, HTTPError, TimeoutError):
            return False

    def head_size(self, remote_path: str) -> int | None:
        """Return Content-Length for a file, or None if the server won't say."""
        url = urljoin(self.base_url + "/", remote_path.lstrip("/"))
        req = Request(url, method="HEAD", headers={"User-Agent": "supernote-sync/1.0"})
        try:
            with urlopen(req, timeout=self.timeout) as resp:
                cl = resp.headers.get("Content-Length")
                return int(cl) if cl is not None else None
        except (HTTPError, URLError, ValueError):
            return None

    def list_dir(self, remote_path: str = "/") -> list[dict]:
        """
        Return a list of {name, path, is_dir, size} for entries under remote_path.

        Tries a couple of likely JSON endpoints first; falls back to parsing
        the HTML file index. The exact endpoint has shifted across firmware
        versions, so we're tolerant.
        """
        # Try JSON endpoints used by recent firmware
        for endpoint in (
            f"/api/file/list?path={quote(remote_path)}",
            f"/file/list?path={quote(remote_path)}",
        ):
            try:
                raw = self._get(endpoint)
                data = json.loads(raw)
                return _normalize_listing(data, remote_path)
            except (HTTPError, json.JSONDecodeError):
                continue
            except URLError:
                raise

        # Fallback: scrape the HTML index
        html = self._get(remote_path).decode("utf-8", errors="replace")
        return _scrape_html_listing(html, remote_path)

    def download(self, remote_path: str, dest: Path) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        url = urljoin(self.base_url + "/", remote_path.lstrip("/"))
        req = Request(url, headers={"User-Agent": "supernote-sync/1.0"})
        tmp = dest.with_suffix(dest.suffix + ".part")
        with urlopen(req, timeout=self.timeout * 4) as resp, open(tmp, "wb") as fh:
            shutil.copyfileobj(resp, fh, length=64 * 1024)
        tmp.replace(dest)


def _normalize_listing(data, remote_path: str) -> list[dict]:
    """Coerce whatever the device returns into a uniform shape."""
    entries = data
    if isinstance(data, dict):
        # Common shapes: {"files":[...]} or {"data":{"list":[...]}}
        entries = data.get("files") or data.get("list") \
            or (data.get("data") or {}).get("list") or []
    out = []
    for e in entries:
        name = e.get("name") or e.get("fileName") or ""
        if not name:
            continue
        is_dir = bool(e.get("isDirectory") or e.get("is_dir") or e.get("directory"))
        size = int(e.get("size") or e.get("fileSize") or 0)
        full = remote_path.rstrip("/") + "/" + name
        out.append({"name": name, "path": full, "is_dir": is_dir, "size": size})
    return out


_HTML_LINK_RE = re.compile(r'href="([^"?#]+)"', re.IGNORECASE)


def _scrape_html_listing(html: str, remote_path: str) -> list[dict]:
    """Last-resort HTML scrape for older/odd firmware."""
    out = []
    for href in _HTML_LINK_RE.findall(html):
        if href in ("/", "..", "../") or href.startswith("?"):
            continue
        name = href.rstrip("/").split("/")[-1]
        is_dir = href.endswith("/")
        full = remote_path.rstrip("/") + "/" + name
        out.append({"name": name, "path": full, "is_dir": is_dir, "size": 0})
    return out


# ─── Sync logic ─────────────────────────────────────────────────────────────

def walk_remote(client: MantaClient, start: str = "/") -> Iterable[dict]:
    """Recursively yield every file entry under `start`."""
    stack = [start]
    while stack:
        path = stack.pop()
        try:
            entries = client.list_dir(path)
        except (HTTPError, URLError) as e:
            logging.warning("Skipping %s: %s", path, e)
            continue
        for entry in entries:
            if entry["is_dir"]:
                stack.append(entry["path"])
            else:
                yield entry


def file_fingerprint(path: Path) -> tuple[int, float]:
    st = path.stat()
    return (st.st_size, st.st_mtime)


def sync(client: MantaClient, target: Path) -> tuple[int, int]:
    """Mirror remote into target. Returns (copied, skipped)."""
    target.mkdir(parents=True, exist_ok=True)
    copied = skipped = 0

    for entry in walk_remote(client, "/"):
        rel = entry["path"].lstrip("/")
        local = target / rel
        remote_size = entry["size"]

        # If the listing didn't give us a size (HTML fallback path), HEAD the
        # file. Without this, we'd re-download every file on every run.
        if remote_size == 0 and local.exists():
            head = client.head_size(entry["path"])
            if head is not None:
                remote_size = head

        # Skip when local matches remote size. Imperfect (no mtime over HTTP)
        # but the only reliable signal we have.
        if local.exists() and remote_size and local.stat().st_size == remote_size:
            skipped += 1
            continue

        logging.info("↓ %s (%d bytes)", rel, remote_size)
        try:
            client.download(entry["path"], local)
            copied += 1
        except (HTTPError, URLError) as e:
            logging.error("Failed to download %s: %s", rel, e)

    return copied, skipped


def snapshot(target: Path, snapshot_dir: Path) -> Path:
    """Hardlink-snapshot the current state. Cheap on ext4."""
    snapshot_dir.mkdir(parents=True, exist_ok=True)
    today = datetime.now().strftime("%Y-%m-%d")
    dest = snapshot_dir / today
    if dest.exists():
        return dest  # one snapshot per day is enough

    # cp -al: hardlink tree, near-instant and ~0 disk
    rc = os.system(f"cp -al {target!s} {dest!s}")
    if rc != 0:
        logging.warning("Snapshot via cp -al failed (rc=%d). Falling back to copytree.", rc)
        shutil.copytree(target, dest)
    return dest


def prune_snapshots(snapshot_dir: Path, retention_days: int) -> int:
    """Delete snapshots older than retention_days. Returns count removed."""
    if not snapshot_dir.exists():
        return 0
    cutoff = datetime.now() - timedelta(days=retention_days)
    removed = 0
    for entry in snapshot_dir.iterdir():
        if not entry.is_dir():
            continue
        try:
            stamp = datetime.strptime(entry.name, "%Y-%m-%d")
        except ValueError:
            continue
        if stamp < cutoff:
            shutil.rmtree(entry)
            removed += 1
            logging.info("Pruned snapshot %s", entry.name)
    return removed


def nas_usage_gb(nas_root: Path) -> float:
    """Total disk usage of nas_root in GB. Counts unique blocks only —
    hardlinked snapshots don't double-count."""
    seen_inodes: set[tuple[int, int]] = set()
    total_bytes = 0
    for dirpath, _dirnames, filenames in os.walk(nas_root):
        for name in filenames:
            p = Path(dirpath) / name
            try:
                st = p.stat()
            except OSError:
                continue
            key = (st.st_dev, st.st_ino)
            if key in seen_inodes:
                continue
            seen_inodes.add(key)
            total_bytes += st.st_size
    return total_bytes / (1024 ** 3)


def check_quota(cfg: Config) -> bool:
    """Return True if we're under quota (or quota disabled)."""
    if cfg.quota_gb <= 0:
        return True
    used = nas_usage_gb(cfg.nas_root)
    if used >= cfg.quota_gb:
        logging.error(
            "NAS over quota: %.1f GB used, cap is %d GB. Skipping sync. "
            "Free space, raise NAS_QUOTA_GB, or add a dedicated disk.",
            used, cfg.quota_gb,
        )
        return False
    if used >= cfg.quota_gb * 0.9:
        logging.warning("NAS at %.1f GB / %d GB cap (>90%%).", used, cfg.quota_gb)
    return True


# ─── Main ───────────────────────────────────────────────────────────────────

def main() -> int:
    try:
        cfg = Config.from_env()
    except KeyError as e:
        print(f"Missing required env var: {e}", file=sys.stderr)
        return 2

    setup_logging(cfg.log_file)

    if not cfg.host:
        logging.error("MANTA_HOST is empty. Edit your env file.")
        return 2

    lock_path = cfg.log_file.parent / "supernote-sync.lock"
    with single_instance(lock_path) as got_lock:
        if not got_lock:
            return 0

        logging.info("Starting sync from %s → %s", cfg.base_url, cfg.target)
        client = MantaClient(cfg.base_url)

        if not client.reachable():
            logging.warning("Manta not reachable at %s — is Browse & Access open?", cfg.base_url)
            return 0  # not an error, just nothing to do

        if not check_quota(cfg):
            return 0

        t0 = time.monotonic()
        copied, skipped = sync(client, cfg.target)
        logging.info("Sync done: %d copied, %d unchanged in %.1fs",
                     copied, skipped, time.monotonic() - t0)

        if copied > 0:
            snap = snapshot(cfg.target, cfg.snapshot_dir)
            logging.info("Snapshot at %s", snap)

        pruned = prune_snapshots(cfg.snapshot_dir, cfg.retention_days)
        if pruned:
            logging.info("Pruned %d old snapshot(s)", pruned)

    return 0


if __name__ == "__main__":
    sys.exit(main())
