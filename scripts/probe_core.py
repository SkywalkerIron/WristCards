"""Generate fixed-input scheduling fixtures using only synthetic Anki data."""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Any

from anki.collection import Collection
from anki.scheduler.v3 import CardAnswer

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))

from app.core import AnkiCore


RATINGS = {
    1: CardAnswer.AGAIN,
    2: CardAnswer.HARD,
    3: CardAnswer.GOOD,
    4: CardAnswer.EASY,
}


def _make_synthetic_collection(root: Path, case_name: str) -> tuple[int, dict[str, Any]]:
    root.mkdir(parents=True)
    with AnkiCore(root) as core:
        col = core._collection
        col.set_config("fsrs", True)
        deck_config = col.decks.config_dict_for_deck_id(1)
        defaults = col.decks.get_deck_configs_for_update(1).defaults.config
        deck_config["fsrsParams6"] = list(defaults.fsrs_params_6)
        deck_config["desiredRetention"] = 0.9
        deck_config["rev"]["maxIvl"] = 36500
        if case_name == "review-fsrs":
            deck_config["new"]["delays"] = []
        else:
            deck_config["new"]["delays"] = [1.0, 10.0]
        deck_config["lapse"]["delays"] = [10.0]
        col.decks.update_config(deck_config)
        col.conf.set("rollover", 4)
        note = col.new_note(col.models.by_name("Basic"))
        note["Front"] = f"Synthetic {case_name}"
        note["Back"] = "合成释义"
        col.add_note(note, 1)
        card_id = int(col.find_cards("")[0])
        if case_name == "learning-step-0":
            _answer(col, card_id, CardAnswer.AGAIN, int(time.time() * 1000), 1000)
        elif case_name == "review-fsrs":
            _answer(col, card_id, CardAnswer.GOOD, int(time.time() * 1000), 1000)
        card = core.card_record(str(card_id))
        if card is None:
            raise RuntimeError("synthetic_card_missing")
        return card_id, card


def _answer(col: Collection, card_id: int, rating: int, reviewed_at: int, duration_ms: int) -> None:
    states = col._backend.get_scheduling_states(card_id)
    card = col.get_card(card_id)
    card.start_timer()
    answer = col.sched.build_answer(card=card, states=states, rating=rating)
    answer.answered_at_millis = reviewed_at
    answer.milliseconds_taken = duration_ms
    col.sched.answer_card(answer)


def _generate_case(base_dir: Path, case_name: str) -> dict[str, Any]:
    card_id, base_record = _make_synthetic_collection(base_dir / "seed", case_name)
    # Close before copying to guarantee the database and media catalog are flushed.
    with AnkiCore(base_dir / "seed") as source:
        local_timing = source._collection.sched._timing_today()
        now_secs = int(time.time())
        reviewed_at = (now_secs + 1) * 1000
        day_start = (int(local_timing.next_day_at) - 86400) * 1000
        if reviewed_at < day_start or reviewed_at >= int(local_timing.next_day_at) * 1000:
            raise RuntimeError("fixture_review_time_outside_collection_day")
        base_record = source.card_record(str(card_id)) or base_record
        config_version = base_record["config_version"]
        config = next(
            data["config"]
            for kind, data in source.records()
            if kind == "deck" and data["id"] == "1"
        )

    expected: dict[str, Any] = {}
    for rating, native_rating in RATINGS.items():
        trial_dir = base_dir / f"{case_name}-{rating}"
        shutil.copytree(base_dir / "seed", trial_dir)
        with AnkiCore(trial_dir) as trial:
            col = trial._collection
            states = col._backend.get_scheduling_states(card_id)
            selected = {
                1: states.again,
                2: states.hard,
                3: states.good,
                4: states.easy,
            }[rating]
            selected_kind = selected.WhichOneof("kind")
            native_delay = None
            if selected_kind == "normal":
                state_kind = selected.normal.WhichOneof("kind")
                if state_kind == "learning":
                    native_delay = int(selected.normal.learning.scheduled_secs)
                elif state_kind == "relearning":
                    native_delay = int(selected.normal.relearning.learning.scheduled_secs)
            _answer(col, card_id, native_rating, reviewed_at, 1500)
            after = int(time.time())
            result = trial.card_record(str(card_id))
            if result is None:
                raise RuntimeError("native_result_missing")
            resulting_state = dict(result["state"])
            if int(resulting_state["queue"]) == 1:
                if native_delay is None:
                    raise RuntimeError("native_learning_delay_missing")
                resulting_state["due"] = reviewed_at + native_delay * 1000
            row = col.db.first(
                "select id,ease,type,ivl,lastIvl,time,factor from revlog where cid=? order by id desc limit 1",
                card_id,
            )
            expected[str(rating)] = {
                "native_observed_due": result["state"]["due"],
                "resulting_state": resulting_state,
                "native_scheduled_secs": native_delay,
                "revlog_after": {
                    "id_ms": int(row[0]),
                    "rating": int(row[1]),
                    "kind": int(row[2]),
                    "interval": int(row[3]),
                    "last_interval": int(row[4]),
                    "duration_ms": int(row[5]),
                    "factor": int(row[6]),
                },
            }
            expected[str(rating)]["core_observed_at_secs"] = after

    return {
        "name": case_name,
        "input": {
            "state": base_record["state"],
            "raw": base_record["raw"],
            "reviewed_at": reviewed_at,
            "config_version": config_version,
        },
        "config": config,
        "expected_by_rating": expected,
    }


def generate_fixture(output: Path) -> None:
    repo_root = Path(__file__).resolve().parents[1]
    scratch = repo_root / ".scratch"
    scratch.mkdir(exist_ok=True)
    with TemporaryDirectory(prefix="anki_probe_", dir=scratch) as temp:
        base = Path(temp)
        cases = [
            _generate_case(base / "new", "new"),
            _generate_case(base / "learning", "learning-step-0"),
            _generate_case(base / "review", "review-fsrs"),
        ]
    output.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "anki_version": "26.11",
        "scheduler_version": "anki-26.11-fsrs6",
        "generated_at": int(time.time() * 1000),
        "timezone": "Anki collection rollover day; host-local offset at generation",
        "source": "synthetic collections, official Anki Python/Rust core 26.11",
        "cases": cases,
    }
    output.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--fixture",
        type=Path,
        default=Path(__file__).resolve().parents[1] / "fixtures" / "anki-26.11-fsrs6.json",
    )
    args = parser.parse_args()
    generate_fixture(args.fixture)
    print(args.fixture.resolve())


if __name__ == "__main__":
    main()
