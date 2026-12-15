"""Nightly off-volume backup for a Railway-hosted Sellbird.

Takes a consistent copy of the SQLite database with SQLite's online backup
API, tars it with the rest of $SELLBIRD_HOME (config, prompts, skills, tokens,
.env; logs and the live db files left out), and uploads it to an
S3-compatible bucket (Cloudflare R2, AWS S3, ...). Retention is the bucket's
job: set a lifecycle rule there.

    python backup.py           # one backup now
    python backup.py --loop    # every day at BACKUP_HOUR_UTC (default 03)

Env: BACKUP_S3_ENDPOINT (empty for AWS), BACKUP_S3_BUCKET, BACKUP_S3_PREFIX
(default "sellbird/"), BACKUP_S3_ACCESS_KEY_ID, BACKUP_S3_SECRET_ACCESS_KEY,
BACKUP_S3_REGION (default "auto"), BACKUP_HOUR_UTC.
"""

import os
import sqlite3
import sys
import tarfile
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

HOME = Path(os.environ.get("SELLBIRD_HOME", "/data"))
DB = HOME / "data" / "sellbird.db"
SKIP_NAMES = {"sellbird.db", "sellbird.db-wal", "sellbird.db-shm", "sellbird.log",
              "sellbird.pid", "sellbird.lock", "dashboard.json", ".gate-secret"}


def log(msg: str) -> None:
    print(f"[backup] {msg}", flush=True)


def _keep(info: tarfile.TarInfo) -> tarfile.TarInfo | None:
    name = Path(info.name).name
    if name in SKIP_NAMES or name.endswith(".log") or info.issym() or info.islnk():
        return None
    return info


def make_archive(workdir: Path) -> Path:
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    snapshot = workdir / "sellbird.db"
    if DB.exists():
        src = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        dst = sqlite3.connect(snapshot)
        try:
            src.backup(dst)
        finally:
            dst.close()
            src.close()
    archive = workdir / f"sellbird-{stamp}.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        tar.add(HOME, arcname="data-root", filter=_keep)
        if snapshot.exists():
            tar.add(snapshot, arcname="data-root/data/sellbird.db")
    return archive


def upload(archive: Path) -> str:
    import boto3

    bucket = os.environ["BACKUP_S3_BUCKET"]
    key = os.environ.get("BACKUP_S3_PREFIX", "sellbird/") + archive.name
    client = boto3.client(
        "s3",
        endpoint_url=os.environ.get("BACKUP_S3_ENDPOINT") or None,
        aws_access_key_id=os.environ["BACKUP_S3_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["BACKUP_S3_SECRET_ACCESS_KEY"],
        region_name=os.environ.get("BACKUP_S3_REGION", "auto"),
    )
    client.upload_file(str(archive), bucket, key)
    return f"s3://{bucket}/{key}"


def run_once() -> bool:
    try:
        with tempfile.TemporaryDirectory(prefix="sellbird-backup-") as tmp:
            archive = make_archive(Path(tmp))
            size = archive.stat().st_size
            where = upload(archive)
        log(f"uploaded {size} bytes to {where}")
        return True
    except Exception as e:  # never print secrets: the type and message only
        log(f"FAILED: {type(e).__name__}: {e}")
        return False


def seconds_until(hour: int) -> float:
    now = datetime.now(timezone.utc)
    nxt = now.replace(hour=hour, minute=0, second=0, microsecond=0)
    if nxt <= now:
        nxt += timedelta(days=1)
    return (nxt - now).total_seconds()


def main(argv: list[str]) -> int:
    if "--loop" not in argv:
        return 0 if run_once() else 1
    hour = int(os.environ.get("BACKUP_HOUR_UTC", "3"))
    while True:
        wait = seconds_until(hour)
        log(f"next backup in {wait / 3600:.1f} h")
        time.sleep(wait)
        run_once()  # a failed night is logged; the loop (and container) keeps going


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
