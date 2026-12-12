"""Stopped-service backup and restore drill. Never replace an existing tree."""
import argparse
import hashlib
import json
import shutil
import sqlite3
import tempfile
from pathlib import Path


def inventory(root: Path):
    result = {}
    for file in sorted(root.rglob("*")):
        if file.is_symlink():
            raise ValueError("symlink in backup tree")
        if file.is_file():
            with file.open("rb") as stream:
                result[file.relative_to(root).as_posix()] = hashlib.file_digest(stream, "sha256").hexdigest()
    return result


def check(root: Path):
    for file in root.rglob("*"):
        if file.is_file() and file.suffix == ".anki2":
            # Anki registers its own unicase collation. Check a separate copy so
            # opening the collection cannot migrate the restored original.
            from anki.collection import Collection
            with tempfile.TemporaryDirectory() as tmp:
                clone = Path(tmp) / "verify.anki2"
                shutil.copyfile(file, clone)
                for suffix in ("-wal", "-shm"):
                    sidecar = Path(str(file) + suffix)
                    if sidecar.is_file():
                        shutil.copyfile(sidecar, str(clone) + suffix)
                col = Collection(str(clone))
                try:
                    if col.db.list("PRAGMA quick_check") != ["ok"]:
                        raise ValueError("Anki database integrity failure")
                finally:
                    col.close()
        elif file.is_file() and file.suffix in (".sqlite", ".db", ".anki21"):
            db = sqlite3.connect(file.as_uri() + "?mode=ro", uri=True)
            try:
                if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise ValueError("database integrity failure")
            finally:
                db.close()


def create(source: Path, destination: Path):
    source, destination = source.resolve(), destination.resolve()
    if destination.is_relative_to(source) or not (source / "ledger.sqlite").is_file():
        raise ValueError("invalid backup paths")
    before = inventory(source)
    destination.mkdir(mode=0o700, parents=True, exist_ok=False)
    shutil.copytree(source, destination / "data")
    if inventory(destination / "data") != before or inventory(source) != before:
        raise ValueError("data changed, stop service before backup")
    (destination / "manifest.json").write_text(json.dumps(before, sort_keys=True))


def restore(source: Path, destination: Path):
    source, destination = source.resolve(), destination.resolve()
    if destination.is_relative_to(source) or destination.exists():
        raise ValueError("restore requires a new directory")
    expected = json.loads((source / "manifest.json").read_text())
    if not expected or inventory(source / "data") != expected:
        raise ValueError("backup checksum failure")
    shutil.copytree(source / "data", destination)
    if inventory(destination) != expected:
        raise ValueError("restore verification failure")
    check(destination)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=["create", "restore"])
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    (create if args.operation == "create" else restore)(args.source, args.destination)
