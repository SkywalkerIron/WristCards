"""Create a NEW isolated test replica. Never opens an existing directory."""
import argparse
import time
from pathlib import Path
from anki.collection import AddNoteRequest
from .core import AnkiCore


def seed(root: Path, count: int):
    root = root.resolve()
    if not 1 <= count <= 100_000:
        raise ValueError("invalid count")
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    (root / "synthetic-only").write_text("Disposable local fixture. No upstream.\n")
    with AnkiCore(root / "replica") as adapter:
        col = adapter._collection
        col.set_config("fsrs", True)
        model = col.models.current()
        for start in range(0, count, 250):
            requests = []
            for index in range(start, min(start + 250, count)):
                note = col.new_note(model)
                note.fields[:2] = [f"Study {index+1}", f"学习 · 第 {index+1} 张合成卡<br>例句：Practice every day."]
                requests.append(AddNoteRequest(note=note, deck_id=1))
            col.add_notes(requests)
        if col.card_count() != count:
            raise RuntimeError("unexpected card count")


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("new_directory", type=Path)
    p.add_argument("--count", default=100, type=int)
    args = p.parse_args()
    seed(args.new_directory, args.count)
