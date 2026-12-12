"""Single owner. No plaintext password, bearer or pairing code in SQLite."""
import hashlib
import hmac
import secrets
import sqlite3
import time
import uuid
from pathlib import Path

from fastapi import HTTPException

def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def password_hash(password: str, salt: str | None = None) -> str:
    salt = salt or secrets.token_hex(16)
    key = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt),
                         n=2**15, r=8, p=1, maxmem=64*1024*1024)
    return salt + ":" + key.hex()


class Accounts:
    def __init__(self, path: Path, verifier: str):
        self.verifier = verifier
        self.db = sqlite3.connect(path, timeout=10)
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS devices(
            device_id TEXT PRIMARY KEY, token_hash TEXT UNIQUE, name TEXT,
            admin INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS codes(
            hash TEXT PRIMARY KEY, issuer TEXT NOT NULL, expires INTEGER NOT NULL);
        PRAGMA user_version=1;
        """)

    def _issue(self, name, admin):
        device_id, token = str(uuid.uuid4()), secrets.token_urlsafe(32)
        self.db.execute("INSERT INTO devices VALUES (?,?,?,?,0)",
                        (device_id, digest(token), name, int(admin)))
        return dict(device_id=device_id, token=token)

    def login(self, password: str, name: str):
        candidate = password_hash(password, self.verifier.split(":")[0])
        if not hmac.compare_digest(self.verifier, candidate):
            raise HTTPException(401, "invalid_credentials")
        with self.db:
            return self._issue(name, True)

    def authenticate(self, token: str, admin=False):
        row = self.db.execute(
            "SELECT * FROM devices WHERE token_hash=? AND revoked=0", (digest(token),)
        ).fetchone()
        if not row:
            raise HTTPException(401, "invalid_device")
        if admin and not row["admin"]:
            raise HTTPException(403, "phone_required")
        return row["device_id"]

    def pair(self, issuer):
        code = secrets.token_hex(6)
        with self.db:
            self.db.execute("DELETE FROM codes WHERE issuer=? OR expires<=?", (issuer, time.time()))
            self.db.execute("INSERT INTO codes VALUES (?,?,?)",
                            (digest(code), issuer, int(time.time()) + 300))
        return {"code": code}

    def claim(self, code, name):
        with self.db:
            deleted = self.db.execute(
                """DELETE FROM codes WHERE hash=? AND expires>?
                   AND issuer IN (SELECT device_id FROM devices WHERE admin=1 AND revoked=0)""",
                (digest(code), time.time()))
            if deleted.rowcount != 1:
                raise HTTPException(401, "invalid_or_expired_code")
            return self._issue(name, False)

    def devices(self):
        return [dict(device_id=row[0], name=row[1], revoked=bool(row[2]))
                for row in self.db.execute("SELECT device_id,name,revoked FROM devices")]

    def revoke(self, device):
        with self.db:
            if not self.db.execute("UPDATE devices SET revoked=1 WHERE device_id=?", (device,)).rowcount:
                raise HTTPException(404, "device_not_found")
            self.db.execute("DELETE FROM codes WHERE issuer=?", (device,))
        return {"ok": True}


if __name__ == "__main__":
    import getpass
    secret = getpass.getpass("Bridge password (at least 16 characters): ")
    if len(secret) < 16:
        raise SystemExit("password too short")
    print(password_hash(secret))
