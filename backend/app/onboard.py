"""Explicit, offline-verified, new-directory initialization. Not reachable via REST."""
import argparse
from pathlib import Path
import hashlib
import os
from urllib.parse import urlsplit
from .backup import restore
from .core import AnkiCore


def fingerprint(endpoint, username):
    return hashlib.sha256((endpoint + "\n" + username).encode()).hexdigest()


def download_new(root: Path, endpoint: str, username: str, secret: str):
    """Explicit full DOWNLOAD into a brand-new local client only, no full upload."""
    root = root.resolve()
    root.mkdir(mode=0o700, exist_ok=False, parents=True)
    with AnkiCore(root / "replica") as core:
        col = core._collection
        if not col.is_empty():
            raise ValueError("destination not empty")
        auth = col.sync_login(username, secret, endpoint)
        col.close_for_full_sync()
        try:
            col.full_upload_or_download(auth=auth, server_usn=None, upload=False)
        finally:
            col.reopen(after_full_sync=True)
        if col.is_empty() or col.db.list("PRAGMA quick_check") != ["ok"]:
            raise ValueError("empty or invalid upstream, no activation")
        col.sync_media(auth)
        core._wait_for_media_sync()
        total = col.card_count()
    (root/"verified-origin").write_text(fingerprint(endpoint, username))
    return total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--drill-backup", type=Path, required=True)
    parser.add_argument("--drill-restore", type=Path, required=True)
    parser.add_argument("--download-into-new-directory", type=Path, required=True)
    parser.add_argument("--confirmed-existing-collection-backup", action="store_true", required=True)
    args = parser.parse_args()
    endpoint = os.environ["WC_ANKI_URL"]
    url = urlsplit(endpoint)
    if (url.scheme != "https" or not url.hostname or url.username is not None
            or url.query or url.fragment or not endpoint.endswith("/")):
        raise SystemExit("HTTPS origin required")
    restore(args.drill_backup, args.drill_restore)
    if not (args.drill_restore / "replica/collection.anki2").is_file():
        raise SystemExit("drill requires an Anki replica backup")
    username = os.environ["WC_ANKI_USER"]
    secret_file = os.environ.get("WC_ANKI_SECRET_FILE", "").strip()
    if not secret_file:
        raise SystemExit("WC_ANKI_SECRET_FILE is empty but an Anki endpoint was given")
    try:
        secret = Path(secret_file).read_text().strip()
    except OSError as exc:
        raise SystemExit(f"cannot read WC_ANKI_SECRET_FILE: {exc}") from exc
    if not username or not secret:
        raise SystemExit("no credentials")
    count = download_new(args.download_into_new_directory, endpoint, username, secret)
    print(f"New replica contains {count} cards. Normal sync remains a separate opt-in.")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        raise SystemExit(f"Initialization aborted ({type(exc).__name__}). No automatic fallback.") from None
