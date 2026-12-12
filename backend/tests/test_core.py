"""Synthetic-only tests for the Anki 26.11 adapter."""

import json
import time
import uuid

import pytest
from app.core import AnkiCore
from anki.scheduler.v3 import CardAnswer


def _seed_basic(core: AnkiCore, *, audio: bool = False) -> int:
    col = core._collection
    col.set_config("fsrs", True)
    deck_config = col.decks.config_dict_for_deck_id(1)
    deck_config["fsrsParams6"] = list(
        col.decks.get_deck_configs_for_update(1).defaults.config.fsrs_params_6
    )
    col.decks.update_config(deck_config)
    note = col.new_note(col.models.by_name("Basic"))
    note["Front"] = "synthetic word"
    note["Back"] = "合成释义<br>daily practice"
    if audio:
        col.media.write_data("fixture.mp3", b"synthetic-mp3-fixture")
        note["Front"] += " [sound:fixture.mp3]"
    col.add_note(note, 1)
    return int(col.find_cards("")[0])


def _good_event(core: AnkiCore, card_id: int, *, reviewed_at: int | None = None) -> dict:
    col = core._collection
    card = core.card_record(str(card_id))
    assert card is not None
    stamp = reviewed_at if reviewed_at is not None else int(time.time() * 1000)
    states = col._backend.get_scheduling_states(card_id)
    new = states.good.normal.learning
    config = next(
        data["config"]
        for kind, data in core.records()
        if kind == "deck" and data["id"] == "1"
    )
    result = dict(card["state"])
    result.update(
        queue=1,
        type=1,
        step=len(config["learn"]) - int(new.remaining_steps),
        due=stamp + int(new.scheduled_secs) * 1000,
        last=stamp,
        reps=int(card["state"]["reps"]) + 1,
        difficulty=float(new.memory_state.difficulty),
        stability=float(new.memory_state.stability),
    )
    return {
        "event_id": str(uuid.uuid4()),
        "device_id": "synthetic-device",
        "client_sequence": 1,
        "card_id": str(card_id),
        "rating": 3,
        "reviewed_at": stamp,
        "duration_ms": 1500,
        "base_revision": 1,
        "base_scheduler_state": card["state"],
        "scheduler_version": "fsrs6-v1",
        "config_version": card["config_version"],
        "resulting_scheduler_state": result,
    }


def test_records_render_basic_audio_and_keep_state_stable(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        card_id = _seed_basic(core, audio=True)
        first = list(core.records())
        second = list(core.records())
        kind, card = next((kind, item) for kind, item in first if kind == "card")
        assert kind == "card"
        assert card["front"] == "synthetic word"
        assert card["back"] == "synthetic word\n合成释义\ndaily practice"
        assert card["audio"] and len(card["audio"][0]) == 64
        assert card["state"]["due"] == 0
        assert card["config_version"] == next(
            item["config"]["version"] for kind, item in first if kind == "deck"
        )
        assert len(next(item["config"]["weights"] for kind, item in first if kind == "deck")) == 21
        assert core.card_record(str(card_id)) == card
        assert next(item for kind, item in second if kind == "card")["state"] == card["state"]
        media_id = card["audio"][0]
        assert core.media_path(media_id).read_bytes() == b"synthetic-mp3-fixture"


def test_basic_reverse_and_safe_text_runs(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        col = core._collection
        col.set_config("fsrs", True)
        note = col.new_note(col.models.by_name("Basic (and reversed card)"))
        note.fields[:2] = ["<b>word</b> &amp; <i>phrase</i>", "单词<br>短语"]
        col.add_note(note, 1)
        cards = [c for k,c in core.records() if k=="card"]
        assert {c["front"] for c in cards} == {"word & phrase", "单词\n短语"}
        assert all(c["unsupported"] is None for c in cards)
        runs = json.loads(next(c["raw"] for c in cards if c["front"].startswith("word")))["front_runs"]
        assert runs[0]["bold"] and runs[-1]["italic"]


def test_native_apply_keeps_exact_millisecond_revlog_and_is_idempotent(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        card_id = _seed_basic(core)
        stamp = int(time.time()) * 1000 + 237
        event = _good_event(core, card_id, reviewed_at=stamp)
        core.apply(event)
        assert core.has_review(event)
        col = core._collection
        assert col.db.all(
            "select id,ease,time from revlog where cid=?", card_id
        ) == [[stamp, 3, 1500]]
        record = core.card_record(str(card_id))
        assert record is not None
        assert record["state"]["last"] == stamp
        assert record["state"]["due"] == event["resulting_scheduler_state"]["due"] // 1000 * 1000
        core.apply(event)
        assert col.db.scalar("select count(*) from revlog where cid=?", card_id) == 1

        colliding_event = dict(event, event_id=str(uuid.uuid4()))
        assert not core.has_review(colliding_event)
        with pytest.raises(ValueError, match="conflict:matching_revlog_without_event_marker"):
            core.apply(colliding_event)
        assert col.db.scalar("select count(*) from revlog where cid=?", card_id) == 1


def test_cross_day_event_is_retained_without_native_write(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        card_id = _seed_basic(core)
        event = _good_event(core, card_id)
        timing = core._collection.sched._timing_today()
        event["reviewed_at"] = (int(timing.next_day_at) - 86_401) * 1000
        with pytest.raises(ValueError, match="conflict:cross_day_replay"):
            core.apply(event)
        assert core._collection.db.scalar("select count(*) from revlog") == 0
        assert core.card_record(str(card_id))["state"]["reps"] == 0


def test_invalid_or_complex_template_is_marked_unsupported(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        card_id = _seed_basic(core)
        col = core._collection
        notetype = col.models.by_name("Basic")
        notetype["tmpls"][0]["qfmt"] = "{{Front}}<script>window.alert(1)</script>"
        col.models.save(notetype)
        record = core.card_record(str(card_id))
        assert record is not None
        assert record["unsupported"] == "unsupported_note_type:Basic"
        assert "window.alert" not in record["front"]


def test_marker_is_stored_as_small_anki_custom_data_object(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        card_id = _seed_basic(core)
        event = _good_event(core, card_id)
        core.apply(event)
        data = json.loads(core._collection.get_card(card_id).custom_data)
        assert data["wce"] == event["event_id"]


def test_exit_after_native_commit_recovers_before_sync(tmp_path):
    import subprocess
    import sys
    from app.service import Service, Settings
    settings = Settings(tmp_path, "synthetic", write_enabled=True)
    with AnkiCore(tmp_path / "replica") as core:
        cid = _seed_basic(core)
        event = _good_event(core, cid, reviewed_at=int(time.time()*1000) - 12000)
    service = Service(settings)
    event["base_revision"] = next(item["revision"] for item in service.ledger.page(bootstrap=True)["items"]
                                  if item["kind"] == "card")
    service.ledger.submit(event["device_id"], [event])
    service.close()
    crash = """
import os, sys
from pathlib import Path
from app.service import Service, Settings
service = Service(Settings(Path(sys.argv[1]), "synthetic", write_enabled=True))
service.core._finalize_review = lambda event: os._exit(73)
service.sync()
"""
    proc = subprocess.run([sys.executable, "-c", crash, str(tmp_path)], timeout=30)
    assert proc.returncode == 73
    service = Service(settings)
    try:
        assert service.core.has_review(event)
        assert service.ledger.acks(event["device_id"], [event["event_id"]])[0]["status"] == "applied"
        service.sync()
        assert service.core._collection.db.all("select id,ease from revlog") == [[event["reviewed_at"], 3]]
    finally:
        service.close()


def test_clock_collision_and_custom_scheduler_are_blocked(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        cid = _seed_basic(core)
        event = _good_event(core, cid)
        core.apply(event)
        collision = dict(event, event_id=str(uuid.uuid4()), rating=1)
        with pytest.raises(ValueError, match="timestamp_collision"):
            core.apply(collision)
        core._collection.set_config("cardStateCustomizer", "/* synthetic */")
        assert core.card_record(str(cid))["unsupported"] == "custom_scheduler"
        assert core._collection.db.scalar("select count(*) from revlog") == 1


def test_autoplay_follows_deck_and_side(tmp_path):
    with AnkiCore(tmp_path / "replica") as core:
        cid = _seed_basic(core, audio=True)
        col = core._collection
        config = col.decks.config_dict_for_deck_id(1)
        config["autoplay"] = False
        col.decks.update_config(config)
        note = col.get_card(cid).note()
        col.media.write_data("answer.mp3", b"another-synthetic-sound")
        note["Back"] += " [sound:answer.mp3]"
        col.update_note(note)
        records = list(core.records())
        card = next(data for kind, data in records if kind == "card")
        deck = next(data for kind, data in records if kind == "deck")
        raw = json.loads(card["raw"])
        assert deck["config"]["autoplay"] is False
        assert raw["front_audio"] == card["audio"][:1]
        assert raw["back_audio"] == card["audio"][1:] and len(card["audio"]) == 2
