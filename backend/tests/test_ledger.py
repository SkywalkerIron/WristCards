import copy
import uuid

import pytest

from app.ledger import Ledger


STATE0 = {
    "queue": 0,
    "type": 0,
    "step": 0,
    "due": 0,
    "last": None,
    "interval": 0,
    "reps": 0,
    "lapses": 0,
    "difficulty": None,
    "stability": None,
}
CONFIG = {
    "version": "cfg-1",
    "fsrs": True,
    "weights": [],
    "retention": 0.9,
    "max_interval": 36500,
    "learn": [1.0, 10.0],
    "relearn": [10.0],
    "new_limit": 20,
    "review_limit": 200,
    "rollover": 4,
}


def deck(name="Words"):
    return {"id": "10", "name": name, "config": copy.deepcopy(CONFIG)}


def card(front="hello", state=None):
    return {
        "id": "9007199254740993",
        "note_id": "20",
        "deck_id": "10",
        "front": front,
        "back": "你好",
        "audio": [],
        "state": copy.deepcopy(state or STATE0),
        "config_version": "cfg-1",
        "raw": "{}",
    }


def media(name="hello.mp3", media_id="a" * 64):
    return {"id": media_id, "size": 10, "name": name}


def catalog(card_record=None, include_media=True):
    rows = [("deck", deck()), ("card", card_record or card())]
    if include_media:
        rows.append(("media", media()))
    return rows


def current_card(ledger):
    page = ledger.page(bootstrap=True)
    return next(item for item in page["items"] if item["kind"] == "card")


def event_for(device, sequence, base_revision, base_state=None, resulting=None, event_id=None):
    base_state = copy.deepcopy(base_state or STATE0)
    resulting = copy.deepcopy(resulting or {**base_state, "reps": base_state["reps"] + 1})
    return {
        "event_id": event_id or str(uuid.uuid4()),
        "device_id": device,
        "client_sequence": sequence,
        "card_id": "9007199254740993",
        "rating": 3,
        "reviewed_at": 1_800_000_000_000 + sequence,
        "duration_ms": 500,
        "base_revision": base_revision,
        "base_scheduler_state": base_state,
        "scheduler_version": "fsrs6-v1",
        "config_version": "cfg-1",
        "resulting_scheduler_state": resulting,
    }


class FakeCore:
    """Synthetic AnkiCore; no collection, network, or real account."""

    def __init__(self):
        self._card = card()
        self._markers = {}
        self.apply_count = 0
        self.crash_after_commit = False
        self.apply_error = None

    def records(self):
        yield "deck", deck()
        yield "media", media()
        yield "card", copy.deepcopy(self._card)

    def record(self, kind, record_id):
        if kind == "card" and record_id == self._card["id"]:
            return copy.deepcopy(self._card)
        return None

    def has_review(self, event):
        return self._markers.get(event["card_id"]) == event["event_id"]

    def apply(self, event):
        self.apply_count += 1
        if self.apply_error:
            raise ValueError(self.apply_error)
        self._card["state"] = copy.deepcopy(event["resulting_scheduler_state"])
        self._markers[event["card_id"]] = event["event_id"]
        if self.crash_after_commit:
            self.crash_after_commit = False
            raise RuntimeError("simulated process loss after durable core commit")


@pytest.fixture
def ledger(tmp_path):
    value = Ledger(tmp_path / "ledger.sqlite")
    yield value
    value.close()


def test_refresh_diff_and_fixed_bootstrap_snapshot(ledger):
    ledger.refresh(catalog())
    first = ledger.page(bootstrap=True, limit=1)
    assert first["items"][0]["kind"] == "deck"
    old_until = first["until"]
    assert first["more"]

    changed = deck("Renamed")
    changed_card = card(front="changed")
    ledger.refresh([("deck", changed), ("card", changed_card), ("media", media("new.mp3", "b" * 64))])

    second = ledger.page(after=first["cursor"], until=old_until, limit=1, bootstrap=True)
    third = ledger.page(after=second["cursor"], until=old_until, limit=10, bootstrap=True)
    old_snapshot = first["items"] + second["items"] + third["items"]
    assert [item["kind"] for item in old_snapshot] == ["deck", "media", "card"]
    old_card = next(item for item in old_snapshot if item["kind"] == "card")
    assert old_card["data"]["front"] == "hello"
    assert old_card["data"]["base_revision"] == old_card["revision"]

    changes = ledger.page(after=old_until, limit=20)
    assert changes["until"] > old_until
    assert any(item["kind"] == "media" and item["deleted"] for item in changes["items"])
    assert any(item["kind"] == "card" and item["data"]["front"] == "changed" for item in changes["items"])

    revision = ledger.stats()["revision"]
    ledger.refresh([("deck", changed), ("card", changed_card), ("media", media("new.mp3", "b" * 64))])
    assert ledger.stats()["revision"] == revision


def test_upgrade_keeps_outbox_and_indexes_current_snapshot(tmp_path):
    path = tmp_path / "ledger.sqlite"
    with_first = Ledger(path)
    with_first.refresh(catalog())
    event = event_for("watch", 1, current_card(with_first)["revision"])
    with_first.submit("watch", [event])
    with_first.refresh(catalog(card("edited"), include_media=False))
    expected = with_first.page(bootstrap=True)
    assert any(item["deleted"] for item in expected["items"])
    with with_first._conn:
        with_first._conn.execute("DROP INDEX current_objects_revision")
        with_first._conn.execute("DELETE FROM schema_migrations WHERE version=2")
    with_first.close()
    upgraded = Ledger(path)
    try:
        assert upgraded.page(bootstrap=True) == expected
        assert upgraded.acks("watch", [event["event_id"]])[0]["status"] == "accepted"
        plan = upgraded._conn.execute("EXPLAIN QUERY PLAN SELECT * FROM current_objects "
            "WHERE revision>? AND revision<=? ORDER BY revision LIMIT ?", (0,expected["until"],80))
        assert any("current_objects_revision" in row[3] for row in plan)
        upgraded.refresh(catalog(card("another edit")))
        assert upgraded.page(bootstrap=True, until=expected["until"]) == expected
    finally:
        upgraded.close()


def test_refresh_rejects_empty_and_invalid_snapshots_atomically(ledger):
    ledger.refresh(catalog())
    before = ledger.stats()["revision"]
    with pytest.raises(ValueError, match="empty_snapshot_requires_confirmation"):
        ledger.refresh([])
    with pytest.raises(ValueError, match="record_id_must_be_string"):
        ledger.refresh([("deck", deck("new")), ("card", {**card(), "id": 123})])
    assert ledger.stats()["revision"] == before
    assert len(ledger.decks()) == 1

    ledger.refresh([], allow_empty=True)
    bootstrap = ledger.page(bootstrap=True)
    assert len(bootstrap["items"]) == 3
    assert all(item["deleted"] and item["data"] is None for item in bootstrap["items"])


def test_cursor_expiry_does_not_block_full_rebootstrap(ledger):
    ledger.refresh(catalog())
    current = ledger.stats()["revision"]
    assert ledger.prune_changes(2) == 1
    with pytest.raises(ValueError, match="cursor_expired"):
        ledger.page(after=0)
    rebuilt = ledger.page(after=0, bootstrap=True, until=current)
    assert len(rebuilt["items"]) == 3
    assert ledger.page(after=0, until=0, bootstrap=True)["items"] == []


def test_submit_is_durable_idempotent_and_does_not_invent_acks(tmp_path):
    ledger = Ledger(tmp_path / "ledger.sqlite")
    ledger.refresh(catalog())
    revision = current_card(ledger)["revision"]
    first = event_for("watch", 1, revision)
    second = event_for("watch", 2, revision, resulting={**STATE0, "reps": 2})

    assert ledger.submit("watch", [first]) == [{"event_id": first["event_id"], "status": "accepted"}]
    assert ledger.submit("watch", [first]) == [{"event_id": first["event_id"], "status": "accepted"}]
    mismatch = {**first, "rating": 2}
    assert ledger.submit("watch", [mismatch])[0]["reason"] == "event_id_payload_mismatch"
    assert ledger.submit("watch", [second])[0]["status"] == "accepted"
    assert [ack["event_id"] for ack in ledger.acks("watch", [second["event_id"], "unknown", first["event_id"]])] == [
        second["event_id"], first["event_id"]
    ]
    assert ledger.stats()["events"]["accepted"] == 2
    ledger.close()

    reopened = Ledger(tmp_path / "ledger.sqlite")
    try:
        assert reopened.acks("watch", [first["event_id"]])[0]["status"] == "accepted"
        assert reopened.stats()["events"]["accepted"] == 2
    finally:
        reopened.close()


def test_sequence_order_allows_same_device_offline_reviews(ledger):
    ledger.refresh(catalog())
    revision = current_card(ledger)["revision"]
    first_result = {**STATE0, "reps": 1}
    first = event_for("watch", 1, revision, resulting=first_result)
    second = event_for("watch", 2, revision, base_state=first_result, resulting={**STATE0, "reps": 2})
    assert all(ack["status"] == "accepted" for ack in ledger.submit("watch", [second, first]))

    core = FakeCore()
    result = ledger.process(core)
    assert result == {"applied": 2, "conflict": 0, "rejected": 0}
    assert core.apply_count == 2
    assert core._card["state"]["reps"] == 2
    assert [ack["status"] for ack in ledger.acks("watch", [first["event_id"], second["event_id"]])] == [
        "applied", "applied"
    ]


def test_other_device_or_content_change_becomes_explicit_conflict(ledger):
    ledger.refresh(catalog())
    revision = current_card(ledger)["revision"]
    event_a = event_for("watch-a", 1, revision)
    event_b = event_for("watch-b", 1, revision)
    ledger.submit("watch-a", [event_a])
    ledger.submit("watch-b", [event_b])
    core = FakeCore()
    totals = ledger.process(core)
    assert totals["applied"] == 1 and totals["conflict"] == 1
    conflict = ledger.acks("watch-b", [event_b["event_id"]])[0]
    assert conflict == {"event_id": event_b["event_id"], "status": "conflict", "reason": "card_revision_conflict"}

    new_event = event_for("watch-c", 1, current_card(ledger)["revision"])
    ledger.submit("watch-c", [new_event])
    core._card["front"] = "edited elsewhere"
    result = ledger.process(core)
    assert result["conflict"] == 1
    assert ledger.detail("watch-c")[0]["reason"] == "card_content_changed"


@pytest.mark.parametrize("change,reason", [("deleted","card_deleted"), ("config","config_changed")])
def test_offline_base_invalidated_by_remote_change(ledger, change, reason):
    core = FakeCore()
    ledger.refresh(core.records())
    event = event_for("watch", 1, current_card(ledger)["revision"])
    ledger.submit("watch", [event])
    if change == "deleted":
        core.records = lambda: iter([("deck", deck())])
    else:
        core._card["config_version"] = "changed"
    assert ledger.process(core)["conflict"] == 1
    assert ledger.detail("watch")[0]["reason"] == reason
    assert core.apply_count == 0


def test_missing_sequence_waits_for_predecessor(ledger):
    core = FakeCore()
    ledger.refresh(core.records())
    revision = current_card(ledger)["revision"]
    first = event_for("watch", 1, revision)
    second = event_for("watch", 2, revision, base_state=first["resulting_scheduler_state"])
    ledger.submit("watch", [second])
    assert ledger.process(core)["applied"] == 0
    assert ledger.stats()["events"]["accepted"] == 1
    ledger.submit("watch", [first])
    assert ledger.process(core)["applied"] == 2


def test_processing_crash_recovers_from_core_marker_without_reapplying(tmp_path):
    path = tmp_path / "ledger.sqlite"
    ledger = Ledger(path)
    core = FakeCore()
    ledger.refresh(core.records())
    revision = current_card(ledger)["revision"]
    event = event_for("watch", 1, revision)
    ledger.submit("watch", [event])
    core.crash_after_commit = True
    with pytest.raises(RuntimeError, match="simulated process loss"):
        ledger.process(core)
    ledger.close()

    reopened = Ledger(path)
    try:
        assert reopened.process(core) == {"applied": 1, "conflict": 0, "rejected": 0}
        assert core.apply_count == 1
        assert reopened.acks("watch", [event["event_id"]])[0]["status"] == "applied"
    finally:
        reopened.close()


def test_core_replay_rejections_are_kept_with_reasons(ledger):
    ledger.refresh(catalog())
    event = event_for("watch", 1, current_card(ledger)["revision"])
    ledger.submit("watch", [event])
    core = FakeCore()
    core.apply_error = "unsupported:filtered_card"
    result = ledger.process(core)
    assert result["conflict"] == 1
    assert ledger.acks("watch", [event["event_id"]])[0] == {
        "event_id": event["event_id"], "status": "conflict", "reason": "unsupported:filtered_card"
    }


def test_mark_synced_checks_latest_marker_per_card(ledger, tmp_path):
    ledger.refresh(catalog())
    revision = current_card(ledger)["revision"]
    state1 = {**STATE0, "reps": 1}
    events = [
        event_for("watch", 1, revision, resulting=state1),
        event_for("watch", 2, revision, base_state=state1, resulting={**STATE0, "reps": 2}),
    ]
    ledger.submit("watch", events)
    core = FakeCore()
    assert ledger.process(core)["applied"] == 2
    assert ledger.mark_synced(core) == 2
    assert [ack["status"] for ack in ledger.acks("watch", [e["event_id"] for e in events])] == [
        "synced_upstream", "synced_upstream"
    ]

    isolated = Ledger(tmp_path / "missing-marker.sqlite")
    try:
        isolated.refresh(catalog())
        other = event_for("phone", 1, current_card(isolated)["revision"])
        isolated.submit("phone", [other])
        isolated_core = FakeCore()
        assert isolated.process(isolated_core)["applied"] == 1
        isolated_core._markers[other["card_id"]] = "different-event"
        assert isolated.mark_synced(isolated_core) == 0
        assert isolated.acks("phone", [other["event_id"]])[0] == {
            "event_id": other["event_id"], "status": "conflict", "reason": "upstream_marker_missing"
        }
    finally:
        isolated.close()
