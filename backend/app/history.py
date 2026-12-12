"""Single-account recovery and audit trail. All calls run on the ledger worker."""
import json
import time
import uuid

from fastapi import HTTPException


def now():
    return time.time_ns() // 1_000_000


class History:
    def __init__(self, db, accounts):
        self.db = db
        self.accounts = accounts
        self._media_cache = None

    def profile(self):
        row = self.db.execute("SELECT * FROM profiles ORDER BY revision DESC LIMIT 1").fetchone()
        return dict(revision=row["revision"], preferences=json.loads(row["preferences"])) if row else dict(
            revision=0, preferences=None)

    def save(self, device, request):
        current = self.profile()
        data = request.preferences.model_dump()
        if data == current["preferences"]:
            return current
        if request.revision != current["revision"]:
            raise HTTPException(409, "profile_changed")
        if not self.is_owner(device):
            # Watches may adjust their interaction settings, never grant access.
            allowed = {"volume", "muted", "autoplay", "studyHaptics", "swipeReveal"}
            if not current["preferences"] or any(
                data[k] != current["preferences"][k] for k in data.keys() - allowed
            ):
                raise HTTPException(403, "phone_required")
        self.db.execute("INSERT INTO profiles(device_id,changed_at,preferences) VALUES(?,?,?)",
                        (device, now(), json.dumps(data)))
        return self.profile()

    def is_owner(self, device):
        row = self.accounts.db.execute(
            "SELECT admin FROM devices WHERE device_id=? AND revoked=0", (device,)).fetchone()
        if row is None:
            raise HTTPException(401, "invalid_device")
        return bool(row[0])

    def scope(self, device):
        if self.is_owner(device):
            return None
        prefs = self.profile()["preferences"]
        return None if not prefs or prefs["allDecks"] else set(prefs["deckIDs"])

    def allowed_media(self, ids):
        revision = self.db.execute("SELECT value FROM meta WHERE key='current_revision'").fetchone()[0]
        key = (revision, frozenset(ids))
        if not self._media_cache or self._media_cache[0] != key:
            hashes = {row[0] for row in self.db.execute("""
                SELECT DISTINCT a.value FROM current_objects c, json_each(c.data,'$.audio') a
                WHERE c.kind='card' AND c.deleted=0 AND json_extract(c.data,'$.deck_id')
                    IN (SELECT value FROM json_each(?))""", (json.dumps(sorted(ids)),))}
            self._media_cache = key, hashes
        return self._media_cache[1]

    def filter_page(self, device, page):
        ids = self.scope(device)
        if ids is None:
            return page
        for item in page["items"]:
            data = item["data"]
            if not data:
                continue
            kind = item["kind"]
            if kind == "card":
                current = self.db.execute(
                    "SELECT json_extract(data,'$.deck_id') FROM current_objects WHERE kind='card' AND id=?",
                    (item["id"],)).fetchone()
                visible = data["deck_id"] in ids and current and current[0] in ids
            elif kind == "deck":
                visible = item["id"] in ids
            else:
                visible = item["id"] in self.allowed_media(ids)
            if not visible:
                # Keep every revision for contiguous cursor validation and local eviction.
                item.update(deleted=True, data=None)
        return page

    def events(self, device, after, limit):
        ids = self.scope(device)
        selection = None if ids is None else json.dumps(sorted(ids))
        rows = self.db.execute("""
            WITH allowed AS (SELECT value FROM json_each(:ids))
            SELECT e.rowid AS position,e.payload,e.status,e.reason
            FROM review_events e
            LEFT JOIN current_objects c ON c.kind='card' AND c.id=e.card_id
            LEFT JOIN object_versions v ON v.kind='card' AND v.id=e.card_id
                AND v.revision=json_extract(e.payload,'$.base_revision')
            WHERE e.rowid>:after AND (:ids IS NULL OR (
                json_extract(c.data,'$.deck_id') IN allowed
                AND json_extract(v.data,'$.deck_id') IN allowed))
            ORDER BY e.rowid LIMIT :n""", dict(ids=selection, after=after, n=limit+1)).fetchall()
        sequence = self.db.execute(
            "SELECT COALESCE(MAX(client_sequence),0)+1 FROM review_events WHERE device_id=?",
            (device,)).fetchone()[0]
        return dict(items=[dict(event=json.loads(r["payload"]),
                                status="accepted" if r["status"] == "processing" else r["status"],
                                reason=r["reason"]) for r in rows[:limit]],
                    cursor=rows[limit-1]["position"] if len(rows) > limit else
                    (rows[-1]["position"] if rows else after), more=len(rows) > limit,
                    next_sequence=sequence)

    def log(self, device, kind, details, entry_id=None, happened_at=None, profile=None):
        self.db.execute("""
            INSERT OR IGNORE INTO sync_log(entry_id,device_id,happened_at,kind,details,
                profile_revision,feed_revision)
            VALUES(?,?,?,?,?,?,(SELECT value FROM meta WHERE key='current_revision'))""",
            (entry_id or str(uuid.uuid4()), device, happened_at or now(), kind,
             json.dumps(details), self.profile()["revision"] if profile is None else profile))

    def record(self, device, entry):
        owner = self.is_owner(device)
        if owner != (entry.kind in {"phone_sync", "phone_setup", "watch_report"}):
            raise HTTPException(403, "wrong_journal_role")
        self.log(device, entry.kind, entry.model_dump(exclude={"kind", "id", "at", "profile_revision"}),
                 entry.id, entry.at, entry.profile_revision)
        return {"ok": True}

    def journal(self, before, limit):
        rows = self.db.execute("""
            SELECT l.*,p.preferences FROM sync_log l
            LEFT JOIN profiles p ON p.revision=l.profile_revision
            WHERE l.revision<? ORDER BY l.revision DESC LIMIT ?""", (before, limit))
        return [dict(id=r["revision"], at=r["happened_at"], kind=r["kind"],
                     profile_revision=r["profile_revision"], feed_revision=r["feed_revision"],
                     preferences=json.loads(r["preferences"]) if r["preferences"] else None,
                     **json.loads(r["details"])) for r in rows]
