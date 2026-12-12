"""Durable, revisioned sync feed and review-event ledger.

The ledger is deliberately independent of Anki's collection implementation.  It
stores the event before any core operation and never applies a client-provided
scheduler state directly.
"""

from __future__ import annotations

import hashlib
import json
import math
import re
import sqlite3
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Iterable, Mapping


KINDS = ("card", "deck", "media")
STATUSES = ("accepted", "applied", "synced_upstream", "conflict", "rejected")
_EVENT_KEYS = {
    "event_id",
    "device_id",
    "client_sequence",
    "card_id",
    "rating",
    "reviewed_at",
    "duration_ms",
    "base_revision",
    "base_scheduler_state",
    "scheduler_version",
    "config_version",
    "resulting_scheduler_state",
}
_STATE_KEYS = {
    "queue",
    "type",
    "step",
    "due",
    "last",
    "interval",
    "reps",
    "lapses",
    "difficulty",
    "stability",
}
_CONTENT_KEYS = ("note_id", "deck_id", "front", "back", "audio", "config_version", "unsupported")
_MAX_I64 = 2**63 - 1
# A core failure that is not a domain error leaves the core state unknown, so
# the first attempts must surface it. After this many recorded failures the
# event is isolated as a conflict so one poison event cannot stall the queue.
_MAX_APPLY_ATTEMPTS = 3
_CODE_RE = re.compile(r"^[a-zA-Z0-9_.:-]{1,100}$")


def _now_ms() -> int:
    return time.time_ns() // 1_000_000


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)


def _decode(value: str) -> Any:
    return json.loads(value)


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _clean_reason(value: Any, fallback: str = "core_apply_failed") -> str:
    """Keep the diagnostic prefix even when the free-text tail is not a bare code.

    Core reasons embed human-readable detail (for example
    ``unsupported_note_type:Basic (and reversed card)``). Replacing the whole
    value with a generic fallback destroys the only diagnostic channel, so keep
    a sanitised, bounded version instead.
    """
    if not isinstance(value, str):
        return fallback
    text = "".join(ch if ch.isprintable() and ch not in "\"'" else "_" for ch in value).strip()
    if not text:
        return fallback
    if _CODE_RE.fullmatch(text):
        return text
    return text[:100]


class Ledger:
    """SQLite-backed sync ledger; callers serialize access in one process."""

    def __init__(self, path: Path):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._conn = sqlite3.connect(str(self.path), timeout=30, isolation_level=None)
        self._conn.row_factory = sqlite3.Row
        self._conn.execute("PRAGMA foreign_keys=ON")
        self._conn.execute("PRAGMA busy_timeout=30000")
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.execute("PRAGMA synchronous=FULL")
        self._migrate()

    def history(self, accounts):
        from .history import History
        return History(self._conn, accounts)

    def close(self) -> None:
        with self._lock:
            self._conn.close()

    def _migrate(self) -> None:
        root = Path(__file__).resolve().parents[1] / "migrations"
        has_table = self._conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='schema_migrations'"
        ).fetchone() is not None
        applied = (
            {int(row[0]) for row in self._conn.execute("SELECT version FROM schema_migrations").fetchall()}
            if has_table
            else set()
        )
        for version, name in enumerate(("001_ledger.sql", "002_current_revision.sql", "003_history.sql"), start=1):
            # schema_migrations must actually gate execution: re-running a future
            # non-idempotent migration (ALTER TABLE / backfill) on every start
            # would eventually fail inside Ledger.__init__ and take the bridge down.
            if version in applied:
                continue
            script = (root / name).read_text(encoding="utf-8")
            with self._conn:
                self._conn.executescript("BEGIN IMMEDIATE;\n" + script)
                self._conn.execute(
                    "INSERT OR IGNORE INTO schema_migrations(version, applied_at_ms) VALUES(?, ?)",
                    (version, _now_ms()),
                )

    def _transaction(self):
        return _Transaction(self._conn)

    def _meta_int(self, key: str) -> int:
        row = self._conn.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        if row is None:
            raise RuntimeError(f"missing ledger metadata: {key}")
        return int(row[0])

    def _set_meta(self, key: str, value: int) -> None:
        self._conn.execute(
            "INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (key, str(value)),
        )

    @staticmethod
    def _normalize_records(records: Iterable[tuple[str, dict[str, Any]]]) -> dict[tuple[str, str], dict[str, Any]]:
        normalized: dict[tuple[str, str], dict[str, Any]] = {}
        for entry in records:
            try:
                kind, raw = entry
            except (TypeError, ValueError) as exc:
                raise ValueError("invalid_record_entry") from exc
            if kind not in KINDS or not isinstance(raw, dict):
                raise ValueError("invalid_record")
            record = dict(raw)
            record_id = record.get("id")
            if not isinstance(record_id, str) or not record_id:
                raise ValueError("record_id_must_be_string")
            if "id" not in record:
                raise ValueError("record_id_required")
            if kind == "card":
                # base_revision is assigned by the ledger and must not cause a
                # new feed revision on every refresh.
                record.pop("base_revision", None)
            try:
                _json(record)
            except (TypeError, ValueError) as exc:
                raise ValueError("record_not_json_safe") from exc
            key = (kind, record_id)
            if key in normalized:
                raise ValueError("duplicate_record")
            normalized[key] = record
        return normalized

    @staticmethod
    def _record_payload(kind: str, revision: int, record: dict[str, Any]) -> str:
        data = dict(record)
        if kind == "card":
            data["base_revision"] = revision
        return _json(data)

    def _append_change(self, kind: str, record_id: str, deleted: bool, record: dict[str, Any] | None) -> int:
        now = _now_ms()
        # Allocate the feed revision first, then persist identical version and
        # change payloads in the same enclosing SQLite transaction.
        cursor = self._conn.execute(
            "INSERT INTO change_log(kind,id,deleted,data,changed_at_ms) VALUES(?,?,?,?,?)",
            (kind, record_id, int(deleted), None if deleted else "{}", now),
        )
        revision = int(cursor.lastrowid)
        data = None if deleted else self._record_payload(kind, revision, record or {})
        self._conn.execute("UPDATE change_log SET data=? WHERE revision=?", (data, revision))
        self._conn.execute(
            "INSERT INTO object_versions(revision,kind,id,deleted,data,changed_at_ms) VALUES(?,?,?,?,?,?)",
            (revision, kind, record_id, int(deleted), data, now),
        )
        self._conn.execute(
            "INSERT INTO current_objects(kind,id,revision,deleted,data) VALUES(?,?,?,?,?) "
            "ON CONFLICT(kind,id) DO UPDATE SET revision=excluded.revision, deleted=excluded.deleted, data=excluded.data",
            (kind, record_id, revision, int(deleted), data),
        )
        self._set_meta("current_revision", revision)
        return revision

    def refresh(self, records: Iterable[tuple[str, dict[str, Any]]], *, allow_empty: bool = False) -> int:
        """Atomically diff a complete authoritative ``core.records()`` snapshot.

        The iterable must contain every current card, deck, and media item.
        Passing an API page or partial selection here would incorrectly imply
        deletions; callers must only pass a complete core snapshot.
        """
        incoming = self._normalize_records(records)
        if not isinstance(allow_empty, bool):
            raise ValueError("invalid_allow_empty")
        with self._lock, self._transaction():
            existing_rows = self._conn.execute(
                "SELECT kind,id,revision,deleted,data FROM current_objects ORDER BY kind,id"
            ).fetchall()
            existing = {(row["kind"], row["id"]): row for row in existing_rows}
            if not incoming and not allow_empty and any(not row["deleted"] for row in existing_rows):
                raise ValueError("empty_snapshot_requires_confirmation")

            kind_order = {"deck": 0, "media": 1, "card": 2}
            for key in sorted(incoming, key=lambda item: (kind_order[item[0]], item[1])):
                kind, record_id = key
                record = incoming[key]
                old = existing.get(key)
                if old is not None and not old["deleted"]:
                    if old["data"] == self._record_payload(kind, old["revision"], record):
                        continue
                self._append_change(kind, record_id, False, record)

            for key, old in sorted(existing.items(), key=lambda item: (kind_order[item[0][0]], item[0][1])):
                if key not in incoming and not old["deleted"]:
                    self._append_change(key[0], key[1], True, None)
            return self._meta_int("current_revision")

    def refresh_record(self, kind: str, record: dict[str, Any]) -> int:
        """Diff and persist one core record without implying collection deletions."""
        incoming = self._normalize_records([(kind, record)])
        (record_kind, record_id), normalized = next(iter(incoming.items()))
        with self._lock, self._transaction():
            old = self._conn.execute(
                "SELECT revision,deleted,data FROM current_objects WHERE kind=? AND id=?",
                (record_kind, record_id),
            ).fetchone()
            if old is not None and not old["deleted"]:
                if old["data"] == self._record_payload(record_kind, old["revision"], normalized):
                    return self._meta_int("current_revision")
            self._append_change(record_kind, record_id, False, normalized)
            return self._meta_int("current_revision")

    @staticmethod
    def _feed_item(row: sqlite3.Row) -> dict[str, Any]:
        return {
            "revision": int(row["revision"]),
            "kind": row["kind"],
            "id": row["id"],
            "deleted": bool(row["deleted"]),
            "data": None if row["deleted"] else _decode(row["data"]),
        }

    @staticmethod
    def _validate_page_int(name: str, value: Any) -> int:
        if not _is_int(value) or value < 0 or value > _MAX_I64:
            raise ValueError(f"invalid_{name}")
        return value

    def page(
        self,
        after: int = 0,
        until: int | None = None,
        limit: int = 100,
        bootstrap: bool = False,
    ) -> dict[str, Any]:
        """Return a stable, revision-bounded bootstrap or change page."""
        after = self._validate_page_int("cursor", after)
        if until is not None:
            until = self._validate_page_int("until", until)
        if not _is_int(limit) or not 1 <= limit <= 1000:
            raise ValueError("invalid_limit")
        if not isinstance(bootstrap, bool):
            raise ValueError("invalid_bootstrap")

        with self._lock:
            floor = self._meta_int("change_floor")
            current = self._meta_int("current_revision")
            if after < floor and not bootstrap:
                raise ValueError("cursor_expired")
            snapshot_until = current if until is None else until
            if snapshot_until < floor and not bootstrap:
                raise ValueError("cursor_expired")
            if snapshot_until > current:
                raise ValueError("invalid_until")
            if after > snapshot_until:
                raise ValueError("cursor_after_until")

            if bootstrap and snapshot_until == current:
                # current_objects is the latest version of every key, including tombstones.
                # A write between requests switches subsequent pages to the historical query.
                rows = self._conn.execute(
                    "SELECT revision,kind,id,deleted,data FROM current_objects "
                    "WHERE revision>? AND revision<=? ORDER BY revision LIMIT ?",
                    (after, snapshot_until, limit + 1),
                ).fetchall()
            elif bootstrap:
                rows = self._conn.execute(
                    "SELECT v.revision,v.kind,v.id,v.deleted,v.data "
                    "FROM object_versions AS v "
                    "JOIN (SELECT kind,id,MAX(revision) AS revision FROM object_versions "
                    "      WHERE revision<=? GROUP BY kind,id) AS latest "
                    "ON latest.revision=v.revision "
                    "WHERE v.revision>? "
                    "ORDER BY v.revision LIMIT ?",
                    (snapshot_until, after, limit + 1),
                ).fetchall()
            else:
                if after < floor:
                    raise ValueError("cursor_expired")
                rows = self._conn.execute(
                    "SELECT revision,kind,id,deleted,data FROM change_log "
                    "WHERE revision>? AND revision<=? ORDER BY revision LIMIT ?",
                    (after, snapshot_until, limit + 1),
                ).fetchall()

            more = len(rows) > limit
            selected = rows[:limit]
            items = [self._feed_item(row) for row in selected]
            cursor = int(selected[-1]["revision"]) if more and selected else snapshot_until
            return {"items": items, "cursor": cursor, "until": snapshot_until, "more": more}

    def decks(self) -> list[dict[str, Any]]:
        with self._lock:
            rows = self._conn.execute(
                "SELECT data FROM current_objects WHERE kind='deck' AND deleted=0 ORDER BY id"
            ).fetchall()
            return [_decode(row[0]) for row in rows]

    def manifest(self) -> list[dict[str, Any]]:
        """Return the current media manifest, sorted by content hash/id."""
        with self._lock:
            rows = self._conn.execute(
                "SELECT data FROM current_objects WHERE kind='media' AND deleted=0 ORDER BY id"
            ).fetchall()
            return [_decode(row[0]) for row in rows]

    @staticmethod
    def _validate_state(state: Any) -> str | None:
        if not isinstance(state, dict) or set(state) != _STATE_KEYS:
            return "invalid_scheduler_state"
        for key in ("queue", "type", "step", "due", "interval", "reps", "lapses"):
            if not _is_int(state[key]) or not -_MAX_I64 <= state[key] <= _MAX_I64:
                return "invalid_scheduler_state"
        if state["queue"] not in {-1, 0, 1, 2, 3} or state["type"] not in {0, 1, 2, 3}:
            return "invalid_scheduler_state"
        if state["step"] < 0 or state["reps"] < 0 or state["lapses"] < 0:
            return "invalid_scheduler_state"
        if state["due"] < 0 or state["due"] > _MAX_I64 or state["interval"] < 0:
            return "invalid_scheduler_state"
        if state["last"] is not None and (not _is_int(state["last"]) or not 0 <= state["last"] <= _MAX_I64):
            return "invalid_scheduler_state"
        for key in ("difficulty", "stability"):
            value = state[key]
            if value is not None and (isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value)):
                return "invalid_scheduler_state"
        return None

    @classmethod
    def _validate_event(cls, device_id: str, event: Any) -> str | None:
        if not isinstance(event, dict) or set(event) != _EVENT_KEYS:
            return "invalid_event_shape"
        if event.get("device_id") != device_id or not isinstance(device_id, str) or not device_id:
            return "device_id_mismatch"
        try:
            uuid.UUID(event["event_id"])
        except (ValueError, TypeError, AttributeError):
            return "invalid_event_id"
        for key in ("device_id", "card_id", "config_version", "scheduler_version"):
            if not isinstance(event.get(key), str) or not event[key]:
                return f"invalid_{key}"
        if not event["card_id"].isascii() or not event["card_id"].isdigit() or len(event["card_id"]) > 19 or int(event["card_id"]) > _MAX_I64:
            return "invalid_card_id"
        if not _is_int(event["client_sequence"]) or not 1 <= event["client_sequence"] <= _MAX_I64:
            return "invalid_client_sequence"
        if not _is_int(event["rating"]) or event["rating"] not in {1, 2, 3, 4}:
            return "invalid_rating"
        for key in ("reviewed_at", "duration_ms", "base_revision"):
            if not _is_int(event[key]) or not 0 <= event[key] <= _MAX_I64:
                return f"invalid_{key}"
        if event["scheduler_version"] != "fsrs6-v1":
            return "unsupported_scheduler_version"
        for key in ("base_scheduler_state", "resulting_scheduler_state"):
            reason = cls._validate_state(event[key])
            if reason:
                return reason
        try:
            _json(event)
        except (TypeError, ValueError):
            return "event_not_json_safe"
        return None

    @staticmethod
    def _ack(event_id: str, status: str, reason: str | None = None) -> dict[str, str]:
        ack = {"event_id": event_id, "status": status}
        if reason:
            ack["reason"] = reason
        return ack

    def _event_ack(self, row: sqlite3.Row) -> dict[str, str]:
        status = row["status"]
        if status == "processing":
            status = "accepted"
        return self._ack(row["event_id"], status, row["reason"])

    def submit(self, device_id: str, events: list[dict[str, Any]], *, deck_ids: set[str] | None = None) -> list[dict[str, str]]:
        """Durably enqueue a batch; this method never applies events to Anki."""
        if not isinstance(device_id, str) or not device_id or len(device_id) > 200:
            raise ValueError("invalid_device_id")
        if not isinstance(events, list):
            raise ValueError("events_must_be_list")
        results: list[dict[str, str]] = []
        seen_event_ids: set[str] = set()
        with self._lock, self._transaction():
            for event in events:
                event_id = event.get("event_id") if isinstance(event, dict) else None
                if not isinstance(event_id, str):
                    raise ValueError("event_id_required")
                try:
                    parsed_uuid = str(uuid.UUID(event_id))
                except (ValueError, TypeError, AttributeError):
                    # A malformed UUID cannot address a durable ack, but it must
                    # not roll back the valid events that share this batch.
                    results.append(self._ack(str(event_id)[:64], "rejected", "invalid_event_id"))
                    continue
                if parsed_uuid != event_id:
                    # models.ReviewEvent accepts any case; normalise instead of
                    # rejecting so an uppercase UUID is not a poison pill.
                    event_id = parsed_uuid

                try:
                    payload = _json({**event, "event_id": event_id})
                except (TypeError, ValueError):
                    # A valid UUID is still required to address a durable ack.
                    payload = _json({"event_id": event_id, "invalid_payload": True})
                payload_hash = hashlib.sha256(payload.encode("utf-8")).hexdigest()
                existing = self._conn.execute(
                    "SELECT * FROM review_events WHERE event_id=?", (event_id,)
                ).fetchone()
                if existing is not None or event_id in seen_event_ids:
                    # A duplicate id inside one batch must not produce two acks
                    # for a single stored row: callers verify len(acks) and the
                    # id set, so a second ack would look like a second persist.
                    if existing is not None and existing["device_id"] == device_id and existing["payload_hash"] == payload_hash:
                        if event_id in seen_event_ids:
                            results.append(self._ack(event_id, "rejected", "duplicate_event_id_in_batch"))
                        else:
                            results.append(self._event_ack(existing))
                    elif existing is not None:
                        self._record_attempt(device_id, event_id, "event_id_payload_mismatch", payload_hash)
                        results.append(self._ack(event_id, "rejected", "event_id_payload_mismatch"))
                    else:
                        results.append(self._ack(event_id, "rejected", "duplicate_event_id_in_batch"))
                    seen_event_ids.add(event_id)
                    continue
                seen_event_ids.add(event_id)

                reason = self._validate_event(device_id, event)
                sequence = event.get("client_sequence") if _is_int(event.get("client_sequence")) else 0
                card_id = event.get("card_id") if isinstance(event.get("card_id"), str) else ""
                same_sequence = self._conn.execute(
                    "SELECT event_id FROM review_events WHERE device_id=? AND client_sequence=? LIMIT 1",
                    (device_id, sequence),
                ).fetchone() if sequence > 0 else None
                if reason is None and same_sequence is not None:
                    reason = "client_sequence_conflict"
                status = "rejected" if reason else "accepted"
                if not reason and deck_ids is not None:
                    membership = self._conn.execute("""
                        SELECT json_extract(c.data,'$.deck_id'), json_extract(v.data,'$.deck_id')
                        FROM current_objects c JOIN object_versions v
                            ON v.kind=c.kind AND v.id=c.id AND v.revision=?
                        WHERE c.kind='card' AND c.id=? AND c.deleted=0 AND v.deleted=0
                        """, (event["base_revision"], card_id)).fetchone()
                    if not membership or any(deck not in deck_ids for deck in membership):
                        # Preserve a queued offline event without applying it outside the new scope.
                        status, reason = "conflict", "deck_outside_selection"
                now = _now_ms()
                self._conn.execute(
                    "INSERT INTO review_events(event_id,device_id,client_sequence,card_id,payload,payload_hash,status,reason,accepted_at_ms,updated_at_ms) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?)",
                    (event_id, device_id, sequence, card_id, payload, payload_hash, status, reason, now, now),
                )
                self._conn.execute(
                    "INSERT OR IGNORE INTO device_cursors(device_id,next_sequence) VALUES(?,1)",
                    (device_id,),
                )
                results.append(self._ack(event_id, status, reason))
        return results

    def _record_attempt(self, device_id: str, event_id: str, reason: str, payload_hash: str) -> int:
        self._conn.execute(
            "INSERT INTO event_attempts(device_id,event_id,reason,payload_hash,created_at_ms) VALUES(?,?,?,?,?)",
            (device_id, event_id, reason, payload_hash, _now_ms()),
        )
        row = self._conn.execute(
            "SELECT COUNT(*) FROM event_attempts WHERE device_id=? AND event_id=?", (device_id, event_id)
        ).fetchone()
        return int(row[0]) if row else 1

    @staticmethod
    def _content_signature(data: dict[str, Any]) -> str:
        return _json({key: data.get(key) for key in _CONTENT_KEYS})

    def _preflight_conflict(self, event: dict[str, Any]) -> str | None:
        card_id = event["card_id"]
        base_revision = event["base_revision"]
        base_row = self._conn.execute(
            "SELECT data,deleted FROM object_versions WHERE revision=? AND kind='card' AND id=?",
            (base_revision, card_id),
        ).fetchone()
        if base_row is None or base_row["deleted"]:
            return "base_card_revision_missing"
        current = self._conn.execute(
            "SELECT revision,deleted,data FROM current_objects WHERE kind='card' AND id=?",
            (card_id,),
        ).fetchone()
        if current is None or current["deleted"]:
            return "card_deleted"
        base_data = _decode(base_row["data"])
        current_data = _decode(current["data"])
        if event["config_version"] != current_data.get("config_version"):
            return "config_changed"
        if current_data.get("unsupported"):
            return "unsupported:card"
        if self._content_signature(base_data) != self._content_signature(current_data):
            return "card_content_changed"

        # A later revision is safe to follow only when every intervening card
        # revision is attributable to this same device's earlier event. This
        # allows one offline device to queue multiple reviews while detecting
        # edits, independent Anki changes, and other devices' reviews.
        #
        # Revisions that do not change reviewable content or the scheduler
        # state (for example a native sync rewriting raw.usn/raw.mod, or a
        # refresh allocating a revision for those volatile fields) cannot be
        # attributed to any event and must not block an offline review.
        intervening = self._conn.execute(
            "SELECT revision,data FROM object_versions WHERE kind='card' AND id=? AND revision>? AND revision<=? ORDER BY revision",
            (card_id, base_revision, current["revision"]),
        ).fetchall()
        # Only revisions that changed reviewable content or scheduler state need
        # to be attributable to an event; volatile raw fields (usn/mod) rewritten
        # by a native sync cannot be explained by any event.
        semantic: list[sqlite3.Row] = []
        last_source: sqlite3.Row | None = None
        for row in intervening:
            revision_data = _decode(row["data"]) if row["data"] else {}
            if (
                self._content_signature(revision_data) == self._content_signature(base_data)
                and revision_data.get("state") == base_data.get("state")
            ):
                continue
            source = self._conn.execute(
                "SELECT device_id,client_sequence,status,payload FROM review_events WHERE card_id=? AND processed_revision=?",
                (card_id, row["revision"]),
            ).fetchone()
            if (
                source is None
                or source["device_id"] != event["device_id"]
                or source["client_sequence"] >= event["client_sequence"]
                or source["status"] not in {"applied", "synced_upstream"}
            ):
                return "card_revision_conflict"
            semantic.append(row)
            last_source = source
        prior_reviews = self._conn.execute(
            "SELECT device_id,client_sequence FROM review_events WHERE card_id=? "
            "AND processed_revision>? AND processed_revision<=? "
            "AND status IN ('applied','synced_upstream') ORDER BY processed_revision,client_sequence",
            (card_id, base_revision, current["revision"]),
        ).fetchall()
        if any(
            source["device_id"] != event["device_id"]
            or source["client_sequence"] >= event["client_sequence"]
            for source in prior_reviews
        ):
            return "card_revision_conflict"
        if current_data.get("state") != event["base_scheduler_state"]:
            # Anki serializes difficulty/stability to 3/4 decimals. Only allow
            # this for the exact continuation of our own verified offline chain.
            if not semantic or last_source is None or _decode(last_source["payload"])["resulting_scheduler_state"] != event["base_scheduler_state"]:
                return "scheduler_state_conflict"
            from .core import AnkiCore
            if not AnkiCore._states_match(current_data["state"], event["base_scheduler_state"]):
                return "scheduler_state_conflict"
        return None

    def _next_event(self, device_id: str) -> tuple[int, sqlite3.Row | None]:
        cursor = self._conn.execute(
            "SELECT next_sequence FROM device_cursors WHERE device_id=?", (device_id,)
        ).fetchone()
        expected = int(cursor[0]) if cursor else 1
        # Exactly one sequence number is matched. Ordering is load-bearing: a
        # later event's base_scheduler_state depends on its predecessor, so a
        # missing sequence must wait instead of being skipped.
        row = self._conn.execute(
            "SELECT * FROM review_events WHERE device_id=? AND client_sequence=? "
            "AND status IN ('accepted','processing','applied','synced_upstream','conflict','rejected') "
            "ORDER BY CASE status WHEN 'accepted' THEN 0 WHEN 'processing' THEN 1 ELSE 2 END, event_id LIMIT 1",
            (device_id, expected),
        ).fetchone()
        return expected, row

    def _advance_device(self, device_id: str, sequence: int) -> None:
        self._conn.execute(
            "INSERT INTO device_cursors(device_id,next_sequence) VALUES(?,?) "
            "ON CONFLICT(device_id) DO UPDATE SET next_sequence=excluded.next_sequence",
            (device_id, sequence + 1),
        )

    @staticmethod
    def _core_has_review(core: Any, event: dict[str, Any]) -> bool:
        checker = getattr(core, "has_review", None)
        if not callable(checker):
            raise ValueError("core_has_review_required")
        return bool(checker(event))

    @staticmethod
    def _core_apply(core: Any, event: dict[str, Any]) -> None:
        apply = getattr(core, "apply", None)
        if not callable(apply):
            raise ValueError("core_apply_required")
        apply(event)

    @staticmethod
    def _core_record(core: Any, kind: str, record_id: str) -> dict[str, Any] | None:
        getter = getattr(core, "record", None)
        if callable(getter):
            result = getter(kind, record_id)
            if result is not None and not isinstance(result, dict):
                raise ValueError("invalid_core_record")
            return result
        if kind == "card":
            getter = getattr(core, "card_record", None)
            if callable(getter):
                result = getter(record_id)
                if result is not None and not isinstance(result, dict):
                    raise ValueError("invalid_core_record")
                return result
        return None

    def _finish_applied(self, event_id: str, event: dict[str, Any]) -> None:
        current = self._conn.execute(
            "SELECT revision FROM current_objects WHERE kind='card' AND id=? AND deleted=0",
            (event["card_id"],),
        ).fetchone()
        now = _now_ms()
        self._conn.execute(
            "UPDATE review_events SET status='applied',reason=NULL,updated_at_ms=?,processed_revision=? WHERE event_id=?",
            (now, int(current[0]) if current else None, event_id),
        )

    def recover_interrupted(self, core: Any) -> None:
        with self._lock:
            rows = self._conn.execute(
                "SELECT payload FROM review_events WHERE status='processing' ORDER BY client_sequence"
            ).fetchall()
            for row in rows:
                event = _decode(row["payload"])
                if not core.recover_marked(event):
                    continue
                record = core.card_record(event["card_id"])
                if record is None:
                    # A card that vanished inside the crash window cannot be
                    # recovered. Isolate the event instead of aborting startup:
                    # an uncaught error here fails Service.__init__ and takes the
                    # whole bridge (including /health) offline.
                    with self._transaction():
                        self._conn.execute(
                            "UPDATE review_events SET status='conflict',reason='incomplete_review_recovery',updated_at_ms=? WHERE event_id=?",
                            (_now_ms(), event["event_id"]),
                        )
                        self._advance_device(event["device_id"], event["client_sequence"])
                    continue
                self.refresh_record("card", record)
                with self._transaction():
                    self._finish_applied(event["event_id"], event)
                    self._advance_device(event["device_id"], event["client_sequence"])

    def process(self, core: Any) -> dict[str, int]:
        """Reconcile accepted reviews against the core and recover interrupted applies."""
        # Refresh before inspecting events. If the process died after an Anki
        # commit, its card revision is restored before the idempotency marker is
        # checked below.
        self.refresh(core.records())
        totals = {"applied": 0, "conflict": 0, "rejected": 0}
        with self._lock:
            devices = [row[0] for row in self._conn.execute("SELECT device_id FROM device_cursors ORDER BY device_id")]
            for device_id in devices:
                while True:
                    expected, row = self._next_event(device_id)
                    if row is None:
                        break
                    status = row["status"]
                    if status in {"applied", "synced_upstream", "conflict", "rejected"}:
                        with self._transaction():
                            self._advance_device(device_id, expected)
                        continue

                    event = _decode(row["payload"])
                    # A durable core marker takes precedence over comparing
                    # revisions: a crash may have committed the card update
                    # while the event row still says processing.
                    already_applied = self._core_has_review(core, event)
                    conflict = None if already_applied else self._preflight_conflict(event)
                    if conflict:
                        with self._transaction():
                            self._conn.execute(
                                "UPDATE review_events SET status='conflict',reason=?,updated_at_ms=? WHERE event_id=?",
                                (conflict, _now_ms(), row["event_id"]),
                            )
                            self._advance_device(device_id, expected)
                        totals["conflict"] += 1
                        continue

                    with self._transaction():
                        self._conn.execute(
                            "UPDATE review_events SET status='processing',reason=NULL,updated_at_ms=? WHERE event_id=?",
                            (_now_ms(), row["event_id"]),
                        )

                    try:
                        if not already_applied:
                            self._core_apply(core, event)
                            already_applied = self._core_has_review(core, event)
                    except ValueError as exc:
                        # A core may raise after committing. Check its durable
                        # event marker before deciding the event is unresolved.
                        if self._core_has_review(core, event):
                            already_applied = True
                        else:
                            reason = _clean_reason(exc.args[0] if exc.args else None)
                            status = "rejected" if reason.startswith("rejected:") else "conflict"
                            with self._transaction():
                                self._conn.execute(
                                    "UPDATE review_events SET status=?,reason=?,updated_at_ms=? WHERE event_id=?",
                                    (status, reason, _now_ms(), row["event_id"]),
                                )
                                self._advance_device(device_id, expected)
                            totals[status] += 1
                            continue
                    except Exception as exc:  # noqa: BLE001 - bounded retry, then isolate
                        # A non-domain failure means the core's state is unknown.
                        # Re-read the marker: if the core committed, the event is
                        # applied but the caller still must learn that something
                        # went wrong, so the error propagates while the durable
                        # marker decides the status.
                        if self._core_has_review(core, event):
                            raise
                        attempts = self._record_attempt(
                            device_id,
                            row["event_id"],
                            type(exc).__name__,
                            row["payload_hash"] if "payload_hash" in row.keys() else "",
                        )
                        if attempts < _MAX_APPLY_ATTEMPTS:
                            raise
                        with self._transaction():
                            self._conn.execute(
                                "UPDATE review_events SET status='conflict',reason='core_apply_failed',updated_at_ms=? WHERE event_id=?",
                                (_now_ms(), row["event_id"]),
                            )
                            self._advance_device(device_id, expected)
                        totals["conflict"] += 1
                        continue

                    if not already_applied:
                        with self._transaction():
                            self._conn.execute(
                                "UPDATE review_events SET status='conflict',reason='review_marker_missing',updated_at_ms=? WHERE event_id=?",
                                (_now_ms(), row["event_id"]),
                            )
                            self._advance_device(device_id, expected)
                        totals["conflict"] += 1
                        continue

                    # Captures the core's resulting scheduler state before the
                    # durable acknowledgement transitions to applied.
                    core_record = self._core_record(core, "card", event["card_id"])
                    if core_record is None:
                        # Compatibility path for cores without a single-record
                        # getter. This happens once per applied event, preserving
                        # correctness at the cost of a full collection scan.
                        self.refresh(core.records())
                    else:
                        self.refresh_record("card", core_record)
                    with self._transaction():
                        self._finish_applied(row["event_id"], event)
                        self._advance_device(device_id, expected)
                    totals["applied"] += 1
        return totals

    def mark_synced(self, core: Any) -> int:
        """Mark locally applied reviews as upstream-confirmed after native sync.

        The caller must invoke this only after the native Anki sync returned
        success. Events without a positive core marker stay ``applied``.
        """
        self.refresh(core.records())
        with self._lock:
            rows = self._conn.execute(
                "SELECT event_id,payload FROM review_events WHERE status='applied' "
                "ORDER BY card_id,COALESCE(processed_revision,-1),client_sequence,accepted_at_ms,event_id"
            ).fetchall()
            if not rows:
                return 0
            latest_by_card: dict[str, sqlite3.Row] = {}
            all_by_card: dict[str, list[sqlite3.Row]] = {}
            for row in rows:
                event = _decode(row["payload"])
                card_id = event["card_id"]
                all_by_card.setdefault(card_id, []).append(row)
                latest_by_card[card_id] = row

            confirmed: list[str] = []
            missing: list[str] = []
            for card_id, latest in latest_by_card.items():
                if self._core_has_review(core, _decode(latest["payload"])):
                    for row in all_by_card[card_id]:
                        present = getattr(core, "history_contains", None)
                        if present is None or present(_decode(row["payload"])):
                            confirmed.append(row["event_id"])
                        else:
                            missing.append(row["event_id"])
                else:
                    missing.extend(row["event_id"] for row in all_by_card[card_id])
            with self._transaction():
                now = _now_ms()
                if confirmed:
                    self._conn.executemany(
                    "UPDATE review_events SET status='synced_upstream',reason=NULL,updated_at_ms=?,synced_at_ms=? WHERE event_id=? AND status='applied'",
                    [(now, now, event_id) for event_id in confirmed],
                    )
                if missing:
                    self._conn.executemany(
                        "UPDATE review_events SET status='conflict',reason='upstream_marker_missing',updated_at_ms=? WHERE event_id=? AND status='applied'",
                        [(now, event_id) for event_id in missing],
                    )
            return len(confirmed)

    def acks(self, device_id: str, event_ids: list[str]) -> list[dict[str, str]]:
        """Return durable acknowledgements only; unknown IDs are omitted."""
        if not isinstance(event_ids, list):
            raise ValueError("event_ids_must_be_list")
        with self._lock:
            result: list[dict[str, str]] = []
            for event_id in event_ids:
                row = self._conn.execute(
                    "SELECT * FROM review_events WHERE device_id=? AND event_id=?",
                    (device_id, event_id),
                ).fetchone()
                if row is not None:
                    result.append(self._event_ack(row))
            return result

    def detail(self, device_id: str) -> list[dict[str, str]]:
        """Return the latest 100 conflict/rejection acknowledgements for a device."""
        with self._lock:
            rows = self._conn.execute(
                "SELECT event_id,status,reason,updated_at_ms AS stamp FROM review_events WHERE device_id=? "
                "AND status IN ('conflict','rejected') "
                "UNION ALL "
                "SELECT event_id,'rejected' AS status,reason,created_at_ms AS stamp FROM event_attempts WHERE device_id=? "
                "ORDER BY stamp DESC,event_id DESC LIMIT 100",
                (device_id, device_id),
            ).fetchall()
            return [self._ack(row["event_id"], row["status"], row["reason"]) for row in rows]

    def stats(self) -> dict[str, Any]:
        with self._lock:
            object_counts = {
                kind: int(self._conn.execute(
                    "SELECT COUNT(*) FROM current_objects WHERE kind=? AND deleted=0", (kind,)
                ).fetchone()[0])
                for kind in KINDS
            }
            event_counts = {status: 0 for status in STATUSES}
            for row in self._conn.execute("SELECT status,COUNT(*) AS count FROM review_events GROUP BY status"):
                status = "accepted" if row["status"] == "processing" else row["status"]
                event_counts[status] += int(row["count"])
            return {
                "revision": self._meta_int("current_revision"),
                "change_floor": self._meta_int("change_floor"),
                "objects": object_counts,
                "events": event_counts,
                "pending_events": event_counts["accepted"],
                "conflicts": event_counts["conflict"],
                "rejected": event_counts["rejected"],
            }

    def prune_changes(self, before_revision: int) -> int:
        """Expire incremental cursors older than ``before_revision``.

        Version history remains available for already-issued snapshot bounds;
        page requests below the new floor receive ``cursor_expired``.
        """
        before_revision = self._validate_page_int("revision", before_revision)
        with self._lock, self._transaction():
            current = self._meta_int("current_revision")
            if before_revision > current + 1:
                raise ValueError("invalid_revision")
            new_floor = max(self._meta_int("change_floor"), before_revision - 1)
            self._conn.execute("DELETE FROM change_log WHERE revision<?", (before_revision,))
            self._set_meta("change_floor", new_floor)
            return new_floor


class _Transaction:
    def __init__(self, connection: sqlite3.Connection):
        self.connection = connection

    def __enter__(self):
        self.connection.execute("BEGIN IMMEDIATE")
        return self.connection

    def __exit__(self, exc_type, exc, traceback):
        if exc_type is None:
            self.connection.commit()
        else:
            self.connection.rollback()
        return False
