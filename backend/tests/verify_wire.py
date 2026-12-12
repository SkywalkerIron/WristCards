"""Called explicitly by wire_check.py with output from the Swift test process."""
import os
import shutil
from pathlib import Path
import pytest
from fastapi import HTTPException
from test_roundtrip import upstream
from app.core import AnkiCore
from app.onboard import download_new
from app.auth import password_hash
from app.service import Service, Settings
from app.models import Batch


def test_swift_history_in_second_anki_client(tmp_path, upstream, monkeypatch):
    lab = Path(os.environ["WRIST_WIRE_LAB"])
    assert (lab/"data/synthetic-only").is_file()
    events = [e.model_dump() for e in Batch.model_validate_json((lab/"events.json").read_bytes()).events]
    assert len(events) == 5 and sorted(e["rating"] for e in events) == [1,2,3,3,4]
    assert events[0]["card_id"] == events[-1]["card_id"]
    ids = [e["event_id"] for e in events]
    root = tmp_path/"client"
    shutil.copytree(lab/"data/replica", root/"replica")
    with AnkiCore(root/"replica") as replica:
        assert replica._collection.db.scalar("select count(*) from revlog") == 0
        replica.initialize_synthetic_sync(*upstream, direction="upload")
    peer = tmp_path/"peer"
    assert download_new(peer, *upstream) == 4
    settings = Settings(root, password_hash("synthetic-wire"), *upstream, write_enabled=True)
    service = Service(settings)
    try:
        service.ledger.submit("swift-test", events)
        def power_loss(_core):
            raise RuntimeError("after_sync_before_ack")
        monkeypatch.setattr(service.ledger, "mark_synced", power_loss)
        with pytest.raises(HTTPException) as interrupted:
            service.sync()
        assert interrupted.value.status_code == 503
        pending = service.ledger.acks("swift-test", ids)
        assert len(pending) == 5 and all(x["status"] == "applied" for x in pending), pending
    finally:
        service.close()
    service = Service(settings)
    try:
        service.ledger.submit("swift-test", events)
        service.sync()
        receipts = service.ledger.acks("swift-test", ids)
        assert [x["status"] for x in receipts] == ["synced_upstream"]*5, receipts
    finally:
        service.close()
    with AnkiCore(peer/"replica") as reader:
        reader.sync(*upstream)
        assert reader._collection.db.all("select id,cid,ease,time from revlog order by id") == [
            [e["reviewed_at"], int(e["card_id"]), e["rating"], e["duration_ms"]] for e in events
        ]
        for e in events[1:]:
            assert reader.has_review(e)
