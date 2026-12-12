"""Anki 26.11 adapter used by the isolated WristCards bridge.

All collection mutations go through Anki's Python/Rust API.  The only SQL
queries below are read-only revlog lookups used for crash recovery.
"""

from __future__ import annotations

import hashlib
import json
import re
import threading
import time
import uuid
from dataclasses import dataclass
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, Iterable
from urllib.parse import urlparse

from anki.collection import Collection
from anki.media import media_paths_from_col_path
from anki.sound import SoundOrVideoTag, strip_av_refs
from anki.cards import Card


_QUEUE_VALUES = {-1, 0, 1, 2, 3}
_CARD_TYPES = {0, 1, 2, 3}
_MARKER_KEY = "wce"
_DAY_MS = 86_400_000
_MINUTE_MS = 60_000


class _PlainText(HTMLParser):
    """Small safe text extractor; script/style contents are discarded."""

    _ignored = {"script", "style", "svg", "math"}
    _breaks = {"br", "hr", "p", "div", "li", "tr", "h1", "h2", "h3"}

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self.ignore_depth = 0
        self.emphasis = {"b": 0, "i": 0}
        self.runs: list[dict[str, Any]] = []

    def append(self, text: str) -> None:
        self.parts.append(text)
        self.runs.append(dict(text=text, bold=self.emphasis["b"] > 0, italic=self.emphasis["i"] > 0))

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag in self._ignored:
            self.ignore_depth += 1
        elif not self.ignore_depth and tag in self._breaks:
            self.append("\n")
        elif not self.ignore_depth and tag in ("strong","b","em","i"):
            self.emphasis["b" if tag in ("strong","b") else "i"] += 1
        elif not self.ignore_depth and tag == "img":
            alt = dict(attrs).get("alt")
            if alt:
                self.append(alt)

    def handle_endtag(self, tag: str) -> None:
        if tag in self._ignored and self.ignore_depth:
            self.ignore_depth -= 1
        elif not self.ignore_depth and tag in self._breaks:
            self.append("\n")
        elif not self.ignore_depth and tag in ("strong","b","em","i"):
            key = "b" if tag in ("strong","b") else "i"
            self.emphasis[key] = max(0, self.emphasis[key] - 1)

    def handle_data(self, data: str) -> None:
        if not self.ignore_depth:
            self.append(data)


def _plain_text(value: str, raw: dict | None = None, key: str = "") -> str:
    parser = _PlainText()
    parser.feed(value)
    parser.close()
    if raw is not None and len(parser.runs) <= 128 and any(r["bold"] or r["italic"] for r in parser.runs):
        raw[key] = parser.runs
    text = "".join(parser.parts)
    lines = [re.sub(r"[\t\f\v ]+", " ", line).strip() for line in text.splitlines()]
    return "\n".join(line for line in lines if line)


def _json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _as_int(value: Any, name: str, minimum: int = 0) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
        raise ValueError(f"rejected:invalid_{name}")
    return value


def _same_number(left: Any, right: Any, tolerance: float = 0.00051) -> bool:
    if left is None or right is None:
        return left is right
    try:
        return abs(float(left) - float(right)) <= tolerance
    except (TypeError, ValueError):
        return False


@dataclass(frozen=True)
class _Timing:
    days_elapsed: int
    next_day_at: int
    now: int

    @classmethod
    def from_collection(cls, col: Collection) -> "_Timing":
        value = col.sched._timing_today()
        return cls(
            days_elapsed=int(value.days_elapsed),
            next_day_at=int(value.next_day_at),
            now=int(time.time()),
        )


class AnkiCore:
    """A single-process replica backed by the pinned official Anki core."""

    def __init__(self, root: Path) -> None:
        requested = Path(root)
        if requested.suffix.lower() == ".anki2":
            self.root = requested.parent
            self.collection_path = requested
        else:
            self.root = requested
            self.collection_path = self.root / "collection.anki2"
        self.root.mkdir(parents=True, exist_ok=True)
        self.collection_path.parent.mkdir(parents=True, exist_ok=True)
        self._col: Collection | None = Collection(str(self.collection_path))
        self._lock = threading.RLock()
        self._media_root = Path(media_paths_from_col_path(str(self.collection_path))[0])
        self._media_cache = {}
        self._by_name = {}
        self._files = {}
        self._snapshot_config = None

    @property
    def _collection(self) -> Collection:
        if self._col is None:
            raise RuntimeError("core_closed")
        return self._col

    def close(self) -> None:
        with self._lock:
            if self._col is not None:
                self._col.close()
                self._col = None

    def __enter__(self) -> "AnkiCore":
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def checkpoint(self, folder: Path) -> bool:
        """Native rotating collection backup before a write-capable sync. No media."""
        with self._lock:
            folder.mkdir(mode=0o700, parents=True, exist_ok=True)
            return self._collection.create_backup(
                backup_folder=str(folder.resolve()), force=True, wait_for_completion=True
            )

    def _media_index(self) -> dict[str, tuple[Path, int, str]]:
        index: dict[str, tuple[Path, int, str]] = {}
        self._by_name = {}
        self._files = index
        if not self._media_root.exists():
            return index
        root = self._media_root.resolve()
        for path in sorted(self._media_root.iterdir()):
            try:
                if path.is_symlink() or not path.is_file() or path.suffix.lower() != ".mp3":
                    continue
                resolved = path.resolve(strict=True)
                resolved.relative_to(root)
                stat = resolved.stat()
                signature = (stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns)
                cached = self._media_cache.get(resolved)
                if cached and signature == cached[0]:
                    digest = cached[1]
                else:
                    with resolved.open("rb") as stream:
                        digest = hashlib.file_digest(stream, "sha256").hexdigest()
                    self._media_cache[resolved] = (signature, digest)
                self._by_name[path.name] = digest
                index.setdefault(digest, (resolved, stat.st_size, path.name))
            except (OSError, ValueError):
                continue
        return index

    def media_path(self, media_id: str) -> Path:
        if not isinstance(media_id, str) or not re.fullmatch(r"[0-9a-f]{64}", media_id):
            raise ValueError("rejected:invalid_media_id")
        with self._lock:
            match = self._files.get(media_id) or self._media_index().get(media_id)
            if match is None:
                raise ValueError("rejected:media_not_found")
            return match[0]

    def _effective_config(self, deck_id: int) -> tuple[dict[str, Any], str]:
        if self._snapshot_config is not None and deck_id in self._snapshot_config:
            return self._snapshot_config[deck_id]
        col = self._collection
        deck_config = col.decks.config_dict_for_deck_id(deck_id)
        rollover = int(col.conf.get("rollover", 4))
        fsrs = bool(col.get_config("fsrs", False))
        weights = (
            deck_config.get("fsrsParams6")
            or deck_config.get("fsrsParams5")
            or deck_config.get("fsrsWeights")
        )
        if not weights:
            default_config = col.decks.get_deck_configs_for_update(deck_id).defaults
            weights = list(default_config.config.fsrs_params_6)
        effective = {
            "deck": deck_config,
            "fsrs": fsrs,
            "weights": weights,
            "rollover": rollover,
            "scheduler_version": 3 if col.v3_scheduler() else col.sched_ver(),
        }
        version = hashlib.sha256(_json(effective).encode("utf-8")).hexdigest()
        new = deck_config.get("new", {})
        lapse = deck_config.get("lapse", {})
        review = deck_config.get("rev", {})
        config = {
            "version": version,
            "fsrs": fsrs,
            "weights": [float(item) for item in weights],
            "retention": float(deck_config.get("desiredRetention", 0.9)),
            "max_interval": int(review.get("maxIvl", 36500)),
            "learn": [float(item) for item in new.get("delays", [])],
            "relearn": [float(item) for item in lapse.get("delays", [])],
            "autoplay": bool(deck_config.get("autoplay", True)),
            "new_limit": int(new.get("perDay", 0)),
            "review_limit": int(review.get("perDay", 0)),
            "rollover": rollover,
        }
        if self._snapshot_config is not None:
            self._snapshot_config[deck_id] = (config, version)
        return config, version

    def _revlog_last_ms(self, card_id: int) -> int | None:
        row = self._collection.db.first(
            "select max(id) from revlog where cid = ? and type in (0, 1, 2, 3)",
            card_id,
        )
        if not row or row[0] is None:
            return None
        return int(row[0])

    @staticmethod
    def _raw_card(card: Card) -> dict[str, Any]:
        memory = card.memory_state
        return {
            "id": str(card.id),
            "nid": str(card.nid),
            "did": str(card.did),
            "ord": int(card.ord),
            "mod": int(card.mod),
            "usn": int(card.usn),
            "type": int(card.type),
            "queue": int(card.queue),
            "due": int(card.due),
            "ivl": int(card.ivl),
            "factor": int(card.factor),
            "reps": int(card.reps),
            "lapses": int(card.lapses),
            "left": int(card.left),
            "odue": int(card.odue),
            "odid": str(card.odid),
            "flags": int(card.flags),
            "original_position": card.original_position,
            "memory_state": (
                {
                    "stability": float(memory.stability),
                    "difficulty": float(memory.difficulty),
                }
                if memory is not None
                else None
            ),
            "desired_retention": card.desired_retention,
            "decay": card.decay,
            "last_review_time_secs": card.last_review_time,
            "custom_data": card.custom_data,
        }

    @staticmethod
    def _due_ms(card: Card, timing: _Timing) -> int:
        queue = int(card.queue)
        if int(card.type) == 0:
            return 0
        if queue == 1:
            return int(card.due) * 1000
        if queue in (2, 3):
            return (
                timing.next_day_at * 1000
                + (int(card.due) - timing.days_elapsed - 1) * _DAY_MS
            )
        return 0

    def _state_for_card(self, card: Card, timing: _Timing) -> tuple[dict[str, Any], str | None]:
        config, config_version = self._effective_config(int(card.did))
        raw_queue = int(card.queue)
        unsupported: str | None = None
        if raw_queue not in _QUEUE_VALUES:
            queue = -1
            unsupported = f"unsupported_queue:{raw_queue}"
        else:
            queue = raw_queue
        if raw_queue in (-2, -3):
            unsupported = f"unsupported_queue:{raw_queue}"
        if raw_queue == -1:
            unsupported = "suspended"
        if not config["fsrs"] or len(config["weights"]) != 21:
            unsupported = unsupported or "requires_fsrs6"
        if self._collection.get_config("cardStateCustomizer", ""):
            unsupported = unsupported or "custom_scheduler"
        notetype = card.note().note_type()
        note_type_name = str(notetype.get("name", ""))
        field_names = {str(field.get("name", "")) for field in notetype.get("flds", [])}
        templates = notetype.get("tmpls", [])
        template_text = " ".join(
            str(template.get(key, ""))
            for template in templates
            for key in ("qfmt", "afmt")
        )
        basic_structure = (
            notetype.get("type", 0) == 0
            and len(field_names) == 2
            and len(templates) in (1, 2)
            and not re.search(r"<\s*script\b|javascript:", template_text, re.IGNORECASE)
            and not re.search(r"\{\{\s*(?:type:|cloze:|furigana:)", template_text, re.IGNORECASE)
        )
        if not basic_structure:
            unsupported = unsupported or f"unsupported_note_type:{note_type_name[:64]}"
        if int(card.odid) != 0:
            unsupported = unsupported or "unsupported_filtered_deck"

        step_list = config["relearn"] if int(card.type) == 3 else config["learn"]
        step = max(0, len(step_list) - (int(card.left) % 1000)) if queue in (1, 3) else 0
        memory = card.memory_state
        last_ms = self._revlog_last_ms(int(card.id))
        if last_ms is None and card.last_review_time is not None:
            last_ms = int(card.last_review_time) * 1000
        state = {
            "queue": queue,
            "type": int(card.type),
            "step": step,
            "due": self._due_ms(card, timing),
            "last": last_ms,
            "interval": int(card.ivl),
            "reps": int(card.reps),
            "lapses": int(card.lapses),
            "difficulty": float(memory.difficulty) if memory is not None else None,
            "stability": float(memory.stability) if memory is not None else None,
        }
        if int(card.type) not in _CARD_TYPES:
            unsupported = unsupported or f"unsupported_card_type:{int(card.type)}"
        return state, unsupported

    @staticmethod
    def _audio_filenames(card: Card) -> list[str]:
        filenames: list[str] = []
        for tags in (card.question_av_tags(), card.answer_av_tags()):
            for tag in tags:
                if isinstance(tag, SoundOrVideoTag) and Path(tag.filename).name == tag.filename:
                    filenames.append(tag.filename)
        return list(dict.fromkeys(filenames))

    def _card_record(self, card_id: int, timing: _Timing, media: dict[str, tuple[Path, int, str]]) -> dict[str, Any] | None:
        col = self._collection
        try:
            card = col.get_card(card_id)
        except Exception:
            return None
        if not card.id:
            return None
        state, unsupported = self._state_for_card(card, timing)
        config, config_version = self._effective_config(int(card.did))
        rendered = card.render_output()
        if re.search(r"<\s*(?:script|math|svg|iframe|video|img|object|canvas)\b|\\\(|\\\[|\[latex\]",
                     rendered.question_text + rendered.answer_text, re.IGNORECASE):
            unsupported = unsupported or "unsupported_rendering"
        filenames = self._audio_filenames(card)
        by_name = self._by_name
        audio = list(dict.fromkeys(by_name[name] for name in filenames if name in by_name))
        if any(name not in by_name for name in filenames):
            unsupported = unsupported or "missing_media"
        raw = self._raw_card(card)
        for side, tags in (("front_audio", card.question_av_tags()), ("back_audio", card.answer_av_tags())):
            raw[side] = [by_name[tag.filename] for tag in tags if isinstance(tag, SoundOrVideoTag)
                         and tag.filename in by_name and Path(tag.filename).name == tag.filename]
        if config["fsrs"] and not unsupported and card.type == 0 and card.queue == 0:
            easy = col._backend.get_scheduling_states(card.id).easy
            if easy.normal.HasField("review"):
                raw["native_new_easy_days"] = int(easy.normal.review.scheduled_days)
        return {
            "id": str(card.id),
            "note_id": str(card.nid),
            "deck_id": str(card.did),
            "front": _plain_text(strip_av_refs(rendered.question_text), raw, "front_runs"),
            "back": _plain_text(strip_av_refs(rendered.answer_text), raw, "back_runs"),
            "audio": audio,
            "state": state,
            "config_version": config_version,
            "raw": _json(raw),
            "unsupported": unsupported,
        }

    def _deck_record(self, deck_id: int) -> dict[str, Any] | None:
        col = self._collection
        deck = col.decks.get(deck_id, default=False)
        if not deck:
            return None
        config, _ = self._effective_config(deck_id)
        return {"id": str(deck_id), "name": str(deck["name"]), "config": config}

    def _media_records(self, media: dict[str, tuple[Path, int, str]]) -> list[tuple[str, dict[str, Any]]]:
        return [
            ("media", {"id": digest, "size": size, "name": name})
            for digest, (_, size, name) in sorted(media.items())
        ]

    def records(self) -> Iterable[tuple[str, dict[str, Any]]]:
        """Yield a consistent collection snapshot as (kind, contract record)."""
        with self._lock:
            col = self._collection
            timing = _Timing.from_collection(col)
            media = self._media_index()
            self._snapshot_config = {}
            try:
                for deck in col.decks.all_names_and_ids(include_filtered=True):
                    record = self._deck_record(int(deck.id))
                    if record is not None:
                        yield "deck", record
                for card_id in col.find_cards(""):
                    record = self._card_record(int(card_id), timing, media)
                    if record is None:
                        raise RuntimeError("incomplete_snapshot")
                    yield "card", record
                yield from self._media_records(media)
            finally:
                self._snapshot_config = None

    def record(self, kind: str, record_id: str) -> dict[str, Any] | None:
        """Return one record, suitable for incremental ledger refreshes."""
        with self._lock:
            col = self._collection
            if kind == "deck":
                try:
                    return self._deck_record(int(record_id))
                except (TypeError, ValueError):
                    return None
            if kind == "card":
                try:
                    return self._card_record(
                        int(record_id), _Timing.from_collection(col), self._media_index()
                    )
                except (TypeError, ValueError):
                    return None
            if kind == "media":
                item = self._media_index().get(record_id)
                if item is None:
                    return None
                return {"id": record_id, "size": item[1], "name": item[2]}
            raise ValueError("rejected:invalid_record_kind")

    def card_record(self, card_id: str) -> dict[str, Any] | None:
        return self.record("card", card_id)

    @staticmethod
    def _event_state(event: dict[str, Any], key: str) -> dict[str, Any]:
        value = event.get(key)
        if not isinstance(value, dict):
            raise ValueError(f"rejected:invalid_{key}")
        required = {
            "queue", "type", "step", "due", "last", "interval", "reps", "lapses",
            "difficulty", "stability",
        }
        if not required.issubset(value):
            raise ValueError(f"rejected:incomplete_{key}")
        for field in ("queue", "type", "step", "due", "interval", "reps", "lapses"):
            _as_int(value[field], f"{key}_{field}", -1 if field == "queue" else 0)
        if value["last"] is not None:
            _as_int(value["last"], f"{key}_last")
        return value

    @staticmethod
    def _states_match(left: dict[str, Any], right: dict[str, Any], *, ignore_due: bool = False) -> bool:
        fields = ("queue", "type", "step", "last", "interval", "reps", "lapses")
        if not ignore_due:
            fields += ("due",)
        return all(left.get(field) == right.get(field) for field in fields) and all(
            _same_number(left.get(field), right.get(field)) for field in ("difficulty", "stability")
        )

    @staticmethod
    def _marker(card: Card) -> str | None:
        try:
            value = json.loads(card.custom_data or "{}")
        except (TypeError, json.JSONDecodeError):
            return None
        marker = value.get(_MARKER_KEY) if isinstance(value, dict) else None
        return marker if isinstance(marker, str) else None

    @staticmethod
    def _with_marker(card: Card, event_id: str, native_delay_secs: int | None = None) -> str:
        try:
            value = json.loads(card.custom_data or "{}")
        except (TypeError, json.JSONDecodeError):
            raise ValueError("unsupported:invalid_existing_custom_data") from None
        if not isinstance(value, dict):
            raise ValueError("unsupported:non_object_existing_custom_data")
        if "wcs" in value and value.get(_MARKER_KEY) != event_id:
            raise ValueError("unsupported:reserved_custom_data")
        if _MARKER_KEY in value and value[_MARKER_KEY] != event_id:
            try:
                uuid.UUID(value[_MARKER_KEY])
            except (ValueError, TypeError, AttributeError):
                raise ValueError("unsupported:reserved_custom_data") from None
        value[_MARKER_KEY] = event_id
        if native_delay_secs is None:
            value.pop("wcs", None)
        else:
            value["wcs"] = int(native_delay_secs)
        serialized = _json(value)
        if len(serialized.encode("utf-8")) > 100 or any(len(key.encode("utf-8")) > 8 for key in value):
            raise ValueError("unsupported:custom_data_marker_capacity")
        return serialized

    def _revlog_matches(self, event: dict[str, Any]) -> bool:
        card_id = str(event.get("card_id", ""))
        reviewed_at = event.get("reviewed_at")
        rating = event.get("rating")
        if (not card_id.isdecimal() or len(card_id) > 19 or int(card_id) >= 2**63
                or not isinstance(reviewed_at, int) or not isinstance(rating, int)):
            return False
        return bool(
            self._collection.db.scalar(
                "select 1 from revlog where cid = ? and id = ? and ease = ? limit 1",
                int(card_id), reviewed_at, rating,
            )
        )

    def history_contains(self, event: dict[str, Any]) -> bool:
        with self._lock:
            return self._revlog_matches(event)

    def recover_marked(self, event: dict[str, Any]) -> bool:
        """Finish an interrupted native answer before allowing any upstream sync."""
        with self._lock:
            if not self._revlog_matches(event):
                return False
            card = self._collection.get_card(int(event["card_id"]))
            if self._marker(card) != event["event_id"]:
                return False  # unrelated answer, preflight will detect the collision
            if not self.has_review(event) or "wcs" in json.loads(card.custom_data):
                self._finalize_review(event)
            if not self.has_review(event):
                raise RuntimeError("incomplete_review_recovery")
            return True

    def _correct_due_from_event(self, card: Card, event: dict[str, Any]) -> None:
        result = self._event_state(event, "resulting_scheduler_state")
        due_ms = int(result["due"])
        if int(card.type) == 0:
            card.due = int(card.due)
        elif int(card.queue) == 1:
            # Anki stores learning due timestamps in whole seconds. Preserve
            # reviewed_at at millisecond precision in revlog, and floor only
            # the card's scheduler due time to Anki's native precision.
            card.due = due_ms // 1000
        elif int(card.queue) in (2, 3):
            timing = _Timing.from_collection(self._collection)
            delta = due_ms - timing.next_day_at * 1000
            if delta % _DAY_MS:
                raise ValueError("conflict:invalid_day_due")
            card.due = timing.days_elapsed + 1 + delta // _DAY_MS
        else:
            raise ValueError("unsupported:result_queue")

    def _finalize_review(self, event: dict[str, Any]) -> None:
        card_id = int(event["card_id"])
        card = self._collection.get_card(card_id)
        timing = _Timing.from_collection(self._collection)
        actual, _ = self._state_for_card(card, timing)
        expected = self._event_state(event, "resulting_scheduler_state")
        if not self._states_match(actual, expected, ignore_due=True):
            raise ValueError("conflict:review_state_mismatch")
        if int(expected["queue"]) == 1:
            marker_data = json.loads(card.custom_data or "{}")
            native_delay = marker_data.get("wcs") if isinstance(marker_data, dict) else None
            if not isinstance(native_delay, int) or not self._validate_learning_due(
                event, expected, card, timing, native_delay_secs=native_delay,
                verify_actual_due=False,
            ):
                raise ValueError("conflict:learning_due_out_of_range")
        elif not self._states_match(actual, expected):
            raise ValueError("conflict:native_due_mismatch")
        card.custom_data = self._with_marker(card, str(event["event_id"]))
        self._correct_due_from_event(card, event)
        self._collection.update_card(card, skip_undo_entry=True)

    def has_review(self, event: dict[str, Any]) -> bool:
        """Return true only when the exact review and final card state are present."""
        with self._lock:
            if not self._revlog_matches(event):
                return False
            if not self._collection.db.scalar("select 1 from cards where id=?", int(event["card_id"])):
                return False
            card = self._collection.get_card(int(event["card_id"]))
            if self._marker(card) != str(event.get("event_id", "")):
                return False
            actual, _ = self._state_for_card(card, _Timing.from_collection(self._collection))
            expected = self._event_state(event, "resulting_scheduler_state")
            return self._states_match(actual, expected, ignore_due=True) and self._due_matches_event(actual, expected)

    @staticmethod
    def _due_matches_event(actual: dict[str, Any], expected: dict[str, Any]) -> bool:
        actual_due = int(actual["due"])
        expected_due = int(expected["due"])
        if int(expected["queue"]) == 1:
            expected_due = expected_due // 1000 * 1000
        return actual_due == expected_due

    @staticmethod
    def _event_day(timing: _Timing, reviewed_at_ms: int) -> bool:
        day_start_ms = (timing.next_day_at - 86_400) * 1000
        return day_start_ms <= reviewed_at_ms < timing.next_day_at * 1000

    def _validate_learning_due(
        self,
        event: dict[str, Any],
        result: dict[str, Any],
        card: Card,
        timing: _Timing,
        *,
        native_delay_secs: int,
        verify_actual_due: bool,
    ) -> bool:
        if int(result["queue"]) != 1:
            return True
        base_seconds = int(native_delay_secs)
        if base_seconds < 0:
            return False
        fuzz = min(int(base_seconds * 0.25), 300)
        reviewed_at_ms = int(event["reviewed_at"])
        target_due_ms = int(result["due"])
        target_delay_seconds = target_due_ms // 1000 - reviewed_at_ms // 1000
        if not base_seconds <= target_delay_seconds <= base_seconds + max(0, fuzz - 1):
            return False
        if target_due_ms >= timing.next_day_at * 1000:
            return False
        if verify_actual_due:
            actual_delay = int(card.due) - timing.now
            return base_seconds - 1 <= actual_delay <= base_seconds + max(0, fuzz - 1) + 1
        return True

    def apply(self, event: dict[str, Any]) -> None:
        """Apply an event through Anki's scheduler, preserving original review time.

        Anki 26.11 does not expose a historical-review import operation.  This
        adapter only applies same-collection-day events whose submitted result
        agrees with a native answer.  It rejects cross-day replay and stale
        scheduling configs; callers must keep those events pending for conflict
        handling rather than shifting the review to upload time.
        """
        with self._lock:
            if not isinstance(event, dict):
                raise ValueError("rejected:invalid_event")
            try:
                event_id = str(uuid.UUID(str(event.get("event_id", ""))))
            except (TypeError, ValueError):
                raise ValueError("rejected:invalid_event_id") from None
            card_id = event.get("card_id")
            if not isinstance(card_id, str) or not card_id.isdecimal():
                raise ValueError("rejected:invalid_card_id")
            rating = _as_int(event.get("rating"), "rating", 1)
            if rating > 4:
                raise ValueError("rejected:invalid_rating")
            reviewed_at = _as_int(event.get("reviewed_at"), "reviewed_at", 1)
            duration_ms = _as_int(event.get("duration_ms"), "duration_ms")
            if duration_ms > 0xFFFFFFFF:
                raise ValueError("rejected:duration_out_of_range")
            if self.has_review(event):
                return
            col = self._collection
            if self._revlog_matches(event):
                if self._marker(col.get_card(int(card_id))) != event_id:
                    raise ValueError("conflict:matching_revlog_without_event_marker")
                # A crash may occur after AnswerCard commits its revlog but before
                # the corrected learning due time and final marker are stored.
                # Repair only from the exact revlog entry; never answer twice.
                self._finalize_review(event)
                return
            if col.db.scalar("select 1 from revlog where id=?", reviewed_at):
                raise ValueError("conflict:timestamp_collision")
            try:
                card = col.get_card(int(card_id))
            except Exception:
                raise ValueError("rejected:card_not_found") from None
            timing = _Timing.from_collection(col)
            if not self._event_day(timing, reviewed_at):
                raise ValueError("conflict:cross_day_replay")
            now_ms = timing.now * 1000
            if reviewed_at > now_ms + 60_000:
                raise ValueError("conflict:review_time_in_future")
            if int(card.queue) in (-2, -3) or int(card.odid) != 0:
                raise ValueError("unsupported:filtered_or_buried_card")
            if int(card.queue) not in _QUEUE_VALUES or int(card.type) not in _CARD_TYPES:
                raise ValueError("unsupported:card_state")

            base = self._event_state(event, "base_scheduler_state")
            result = self._event_state(event, "resulting_scheduler_state")
            current, unsupported = self._state_for_card(card, timing)
            if unsupported:
                raise ValueError(f"unsupported:{unsupported}")
            if not self._states_match(current, base):
                raise ValueError("conflict:base_state_mismatch")
            if current.get("last") is not None and reviewed_at <= current["last"]:
                raise ValueError("conflict:review_out_of_order")
            _, config_version = self._effective_config(int(card.did))
            if event.get("config_version") != config_version:
                raise ValueError("conflict:config_version_mismatch")
            if event.get("scheduler_version") != "fsrs6-v1":
                raise ValueError("unsupported:scheduler_version")

            try:
                native_states = col._backend.get_scheduling_states(card.id)
                card.start_timer()
                answer = col.sched.build_answer(
                    card=card,
                    states=native_states,
                    rating=rating - 1,
                )
                answer.answered_at_millis = reviewed_at
                answer.milliseconds_taken = duration_ms
                next_kind = answer.new_state.WhichOneof("kind")
                if next_kind == "normal":
                    normal_kind = answer.new_state.normal.WhichOneof("kind")
                    if normal_kind == "learning":
                        native_delay = int(answer.new_state.normal.learning.scheduled_secs)
                    elif normal_kind == "relearning":
                        native_delay = int(answer.new_state.normal.relearning.learning.scheduled_secs)
                    else:
                        native_delay = None
                elif next_kind == "filtered" and answer.new_state.filtered.WhichOneof("kind") == "rescheduling":
                    normal = answer.new_state.filtered.rescheduling.original_state
                    normal_kind = normal.WhichOneof("kind")
                    if normal_kind == "learning":
                        native_delay = int(normal.learning.scheduled_secs)
                    elif normal_kind == "relearning":
                        native_delay = int(normal.relearning.learning.scheduled_secs)
                    else:
                        native_delay = None
                else:
                    native_delay = None
                answer.new_state.custom_data = self._with_marker(card, event_id, native_delay)
                col.sched.answer_card(answer)
            except Exception as exc:
                if self._revlog_matches(event):
                    raise RuntimeError("pending_review_recovery") from exc
                raise ValueError("conflict:anki_scheduler_rejected") from None

            updated = col.get_card(int(card_id))
            after_timing = _Timing.from_collection(col)
            actual, _ = self._state_for_card(updated, after_timing)
            if not self._states_match(actual, result, ignore_due=True):
                try:
                    col.undo()
                except Exception:
                    raise RuntimeError("core_apply_rollback_failed") from None
                raise ValueError("conflict:native_result_mismatch")
            if int(result["queue"]) == 1:
                due_is_safe = self._validate_learning_due(
                    event, result, updated, after_timing,
                    native_delay_secs=native_delay if native_delay is not None else -1,
                    verify_actual_due=True,
                )
            else:
                due_is_safe = self._states_match(actual, result)
            if not due_is_safe:
                try:
                    col.undo()
                except Exception:
                    raise RuntimeError("core_apply_rollback_failed") from None
                raise ValueError("conflict:native_due_mismatch")
            try:
                self._finalize_review(event)
            except Exception as exc:
                raise RuntimeError("pending_review_recovery") from exc

    @staticmethod
    def _loopback_endpoint(endpoint: str) -> bool:
        parsed = urlparse(endpoint)
        return parsed.scheme in {"http", "https"} and parsed.hostname in {
            "127.0.0.1", "::1", "localhost"
        }

    def _wait_for_media_sync(self, timeout_seconds: float = 300.0) -> None:
        deadline = time.monotonic() + timeout_seconds
        while True:
            status = self._collection.media_sync_status()
            if not status.active:
                return
            if time.monotonic() >= deadline:
                raise RuntimeError("media_sync_timeout")
            time.sleep(0.05)

    def sync(self, endpoint: str, user: str, password: str) -> dict[str, Any]:
        """Run regular Anki collection and media sync; never choose a full sync."""
        with self._lock:
            col = self._collection
            try:
                auth = col.sync_login(user, password, endpoint.rstrip("/"))
                output = col.sync_collection(auth, sync_media=True)
                if output.required not in (output.NO_CHANGES, output.NORMAL_SYNC):
                    raise ValueError("conflict:full_sync_required")
                self._wait_for_media_sync()
            except ValueError:
                raise
            except Exception:
                raise RuntimeError("sync_failed") from None
            required = "no_changes" if output.required == output.NO_CHANGES else "normal_sync"
            return {"required": required, "media_synced": True}

    def initialize_synthetic_sync(
        self, endpoint: str, user: str, password: str, direction: str
    ) -> dict[str, Any]:
        """Explicitly initialize a new loopback test account in one direction.

        This helper is for a disposable synthetic collection and an empty local
        sync server only.  It refuses to resolve a full-sync conflict when both
        sides contain data.
        """
        if not self._loopback_endpoint(endpoint):
            raise ValueError("rejected:synthetic_sync_requires_loopback")
        if direction not in {"upload", "download"}:
            raise ValueError("rejected:synthetic_sync_direction")
        with self._lock:
            col = self._collection
            auth = col.sync_login(user, password, endpoint.rstrip("/"))
            output = col.sync_collection(auth, sync_media=True)
            upload = output.required == output.FULL_UPLOAD
            download = output.required == output.FULL_DOWNLOAD
            if direction == "upload" and not upload:
                raise ValueError("rejected:synthetic_server_not_empty")
            if direction == "download" and not download:
                raise ValueError("rejected:synthetic_download_not_required")
            if direction == "upload" and col.is_empty():
                raise ValueError("rejected:synthetic_upload_collection_empty")
            if direction == "download" and not col.is_empty():
                raise ValueError("rejected:synthetic_download_collection_not_empty")
            col.full_upload_or_download(
                auth=auth,
                server_usn=output.server_media_usn,
                upload=direction == "upload",
            )
            self._wait_for_media_sync()
            follow_up = col.sync_collection(auth, sync_media=True)
            if follow_up.required not in (follow_up.NO_CHANGES, follow_up.NORMAL_SYNC):
                raise ValueError("conflict:synthetic_follow_up_sync_required")
            self._wait_for_media_sync()
            return {
                "direction": direction,
                "required": "no_changes" if follow_up.required == follow_up.NO_CHANGES else "normal_sync",
                "media_synced": True,
            }
