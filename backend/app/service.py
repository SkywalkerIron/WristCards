"""Serialize every Anki and SQLite call on the same worker thread."""
from dataclasses import dataclass, field
from importlib.metadata import version
from pathlib import Path
import hashlib
import logging
import os
import re
from urllib.parse import urlsplit

from fastapi import HTTPException
from . import VERSION
from .auth import Accounts

log = logging.getLogger("wristcards")


@dataclass(frozen=True)
class Settings:
    root: Path
    verifier: str = field(repr=False)
    endpoint: str = ""
    username: str = field(default="", repr=False)
    password: str = field(default="", repr=False)
    write_enabled: bool = False

    @classmethod
    def environment(cls):
        root = Path(os.environ.get("WC_DATA", "./data")).resolve()
        verifier = os.environ.get("WC_PASSWORD_HASH", "")
        if not re.fullmatch("[a-f0-9]{32}:[a-f0-9]{128}", verifier):
            raise RuntimeError("set WC_PASSWORD_HASH using python -m app.auth")
        endpoint = os.environ.get("WC_ANKI_URL", "")
        writing = os.environ.get("WC_ENABLE_WRITES") == "verified-and-enabled"
        if not endpoint:
            if writing:
                raise RuntimeError("writes require a verified replica")
            sandbox = os.environ.get("WC_ENABLE_WRITES") == "synthetic-local"
            if sandbox and (not (root / "synthetic-only").is_file() or (root / "verified-origin").exists()):
                raise RuntimeError("synthetic-local requires a separate synthetic replica")
            return cls(root, verifier, write_enabled=sandbox)
        url = urlsplit(endpoint)
        if (url.scheme != "https" or not url.hostname or url.username is not None
                or url.query or url.fragment or not endpoint.endswith("/")):
            raise RuntimeError("require an HTTPS base URL ending in / without credentials")
        username = os.environ["WC_ANKI_USER"]
        secret_file = os.environ.get("WC_ANKI_SECRET_FILE", "").strip()
        # A missing path used to raise FileNotFoundError (or read a directory)
        # from inside the lifespan hook, which surfaced as an opaque traceback.
        # Fail with a message that names the variable instead.
        if not secret_file:
            raise RuntimeError("WC_ANKI_URL is set but WC_ANKI_SECRET_FILE is empty")
        try:
            secret = Path(secret_file).read_text().strip()
        except OSError as exc:
            raise RuntimeError(f"cannot read WC_ANKI_SECRET_FILE: {exc}") from exc
        fingerprint = hashlib.sha256((endpoint + "\n" + username).encode()).hexdigest()
        if (not secret or not username or (root / "synthetic-only").exists()
                or not (root / "replica/collection.anki2").is_file()
                or (root / "replica/collection.anki2").stat().st_size == 0
                or not (root / "verified-origin").is_file()
                or (root / "verified-origin").read_text().strip() != fingerprint):
            raise RuntimeError("missing verified replica or origin changed")
        if not writing:
            # Even a normal Anki sync can push unsynced changes.
            raise RuntimeError("native sync requires explicit write approval")
        return cls(root, verifier, endpoint, username, secret, writing)


class Service:
    def __init__(self, settings, core_factory=None):
        from .ledger import Ledger
        if core_factory is None:
            from .core import AnkiCore
            core_factory = AnkiCore
        self.settings = settings
        root = settings.root
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.accounts = Accounts(root / "accounts.sqlite", settings.verifier)
        self.ledger = Ledger(root / "ledger.sqlite")
        self.history = self.ledger.history(self.accounts)
        self.core = core_factory(root / "replica")
        if settings.write_enabled:
            self.ledger.recover_interrupted(self.core)
        self.ledger.refresh(self.core.records())
        self.error = None

    def close(self):
        try:
            self.core.close()
        finally:
            self.ledger.close()
            self.accounts.db.close()

    def status(self):
        stats = self.ledger.stats()
        return dict(version=VERSION, anki_version=version("anki"),
                    upstream=bool(self.settings.endpoint), write_enabled=self.settings.write_enabled,
                    counts={**stats["objects"], **stats["events"], "revision": stats["revision"]},
                    error=self.error)

    def sync(self, device="local"):
        self.history.log(device, "anki_started", self.ledger.stats()["events"])
        try:
            if self.settings.write_enabled and hasattr(self.core, "checkpoint"):
                try:
                    created = self.core.checkpoint(self.settings.root / "checkpoints")
                except Exception:
                    self.error = "backup_failed"
                    raise HTTPException(503, self.error) from None
                self.history.log(device, "checkpoint", {"created": created})
            result = self._sync()
        except Exception:
            self.history.log(device, "anki_failed", {"error": self.error or "sync_failed"})
            raise
        self.history.log(device, "anki_finished", result["counts"])
        return result

    def _sync(self):
        settings = self.settings
        try:
            if settings.write_enabled:
                self.ledger.recover_interrupted(self.core)
            if settings.endpoint:
                if not settings.write_enabled:
                    raise HTTPException(403, "writes_disabled")
                self.core.sync(settings.endpoint, settings.username, settings.password)
            if settings.write_enabled:
                self.ledger.process(self.core)
                if settings.endpoint and self.ledger.stats()["events"]["applied"]:
                    self.core.sync(settings.endpoint, settings.username, settings.password)
                    self.ledger.mark_synced(self.core)
            else:
                self.ledger.refresh(self.core.records())
            self.error = None
            return self.status()
        except HTTPException:
            raise
        except Exception as exc:
            # Never expose arbitrary exception messages: Anki errors can contain URLs.
            self.error = ("full_sync_required" if "full" in str(exc).lower()
                          else "sync_failed")
            log.warning('{"event":"%s","type":"%s"}', self.error, type(exc).__name__)
            raise HTTPException(409 if self.error == "full_sync_required" else 503,
                                self.error) from None

    def media(self, media_id):
        try:
            path = self.core.media_path(media_id)
            if not path or path.is_symlink() or not path.resolve().is_relative_to(
                    (self.settings.root / "replica").resolve()):
                raise HTTPException(404, "unknown_media")
            if path.stat().st_size > 32 * 1024 * 1024:
                raise HTTPException(413, "media_too_large")
            data = path.read_bytes()
        except (KeyError, ValueError, OSError):
            raise HTTPException(404, "unknown_media") from None
        if hashlib.sha256(data).hexdigest() != media_id:
            raise HTTPException(409, "media_changed")
        return data
