"""HTTP → durable ledger → native Anki → another independent client, loopback only."""
import os
import json
import hashlib
import secrets
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from app.auth import password_hash
from app.audit_mcp import dispatch
from app.core import AnkiCore
from app.main import create_app
from app.service import Settings
from app.synthetic import seed
from app.onboard import download_new


@pytest.fixture
def upstream(tmp_path, monkeypatch):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    password = secrets.token_hex(18)
    base = tmp_path / "server"
    base.mkdir()
    for key in list(os.environ):
        if key.lower().endswith("_proxy") or key.startswith("SYNC_"):
            monkeypatch.delenv(key, raising=False)
    monkeypatch.setenv("NO_PROXY", "127.0.0.1,localhost")
    env = dict(os.environ, SYNC_USER1="device:"+password, SYNC_BASE=str(base),
               SYNC_HOST="127.0.0.1", SYNC_PORT=str(port), RUST_LOG="error")
    proc = subprocess.Popen([sys.executable, "-m", "anki.syncserver"], env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(140):
            if proc.poll() is not None:
                pytest.fail("isolated Anki sync server exited")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=.2):
                    break
            except OSError:
                time.sleep(.05)
        else:
            pytest.fail("loopback server did not start")
        yield f"http://127.0.0.1:{port}/", "device", password
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def test_regular_sync_refuses_full_upload(tmp_path, upstream):
    root = tmp_path / "synthetic"
    seed(root, 2)
    with AnkiCore(root/"replica") as replica:
        with pytest.raises(ValueError, match="full_sync_required"):
            replica.sync(*upstream)
        assert replica._collection.card_count() == 2
        with pytest.raises(ValueError, match="full_sync_required"):
            replica.sync(*upstream)


def test_full_http_roundtrip(tmp_path, upstream):
    desktop = tmp_path/"desktop"
    bridge = tmp_path/"bridge"
    seed(desktop, 2)
    sound = (Path(__file__).resolve().parents[2]/"fixtures"/"tone.mp3").read_bytes()
    key = hashlib.sha256(sound).hexdigest()
    with AnkiCore(desktop/"replica") as peer:
        col = peer._collection
        col.media.write_data("test-tone.mp3", sound)
        for nid in col.find_notes(""):
            note = col.get_note(nid)
            note.fields[0] += " [sound:test-tone.mp3]"
            col.update_note(note)
        peer.initialize_synthetic_sync(*upstream, direction="upload")
    assert download_new(bridge, *upstream) == 2

    settings = Settings(bridge, password_hash("synthetic-bridge"), *upstream, write_enabled=True)
    with TestClient(create_app(settings)) as api:
        phone = api.post("/api/v1/auth/login", json={"name":"phone","password":"synthetic-bridge"}).json()
        api.headers["Authorization"] = "Bearer "+phone["token"]
        code = api.post("/api/v1/devices/pair").json()["code"]
        watch = api.post("/api/v1/devices/claim", json={"name":"watch","code":code}).json()
        api.headers["Authorization"] = "Bearer "+watch["token"]
        page = api.get("/api/v1/sync/bootstrap").json()
        item = next(i for i in page["items"] if i["kind"]=="card")
        card = item["data"]
        assert card["audio"] == [key]
        assert json.loads(card["raw"])["front_audio"] == [key]
        assert next(i for i in page["items"] if i["kind"] == "deck")["data"]["config"]["autoplay"]
        assert api.get("/api/v1/media/"+key).content == sound
        assert not card["unsupported"]
        stamp = int(time.time())*1000-2000+123
        # Independent native preview used only to prepare a matching offline result.
        with AnkiCore(desktop/"replica") as peer:
            states = peer._collection._backend.get_scheduling_states(int(card["id"]))
            next_step = states.good.normal.learning
            after = dict(card["state"], queue=1, type=1, step=1, reps=1, last=stamp,
                         due=(stamp//1000+next_step.scheduled_secs)*1000,
                         stability=next_step.memory_state.stability, difficulty=next_step.memory_state.difficulty)
        event = dict(event_id=str(uuid.uuid4()), device_id=watch["device_id"], client_sequence=1,
                     card_id=card["id"], base_revision=item["revision"], config_version=card["config_version"],
                     base_scheduler_state=card["state"],resulting_scheduler_state=after,
                     scheduler_version="fsrs6-v1",reviewed_at=stamp,duration_ms=1500,rating=3)
        path = "/api/v1/reviews/batch"
        assert api.post(path,json={"events":[event]}).json()["acks"][0]["status"]=="accepted"
        result = api.post("/api/v1/sync/anki")
        assert result.status_code == 200, result.text
        ack = api.post(path,json={"events":[event]}).json()["acks"][0]
        assert ack["status"] == "synced_upstream", ack
        page_after = api.get("/api/v1/reviews/history").json()
        assert any((bridge/"checkpoints").glob("*.colpkg"))
        assert page_after["next_sequence"] == 2
        assert page_after["items"][0]["status"] == "synced_upstream"
        assert page_after["items"][0]["event"]["duration_ms"] == 1500
        from datetime import datetime, timezone
        day = datetime.fromtimestamp(stamp / 1000, timezone.utc).date().isoformat()
        response = dispatch(bridge/"ledger.sqlite", dict(jsonrpc="2.0", method="tools/call", id=1,
                            params=dict(name="daily_reviews", arguments=dict(day=day, offset_minutes=0))))
        row = json.loads(response["result"]["content"][0]["text"])["items"][0]
        assert row["applied_state"]["reps"] == 1 and row["seconds"] == 1.5
        assert row["status"] == "synced_upstream" and not row["signals"]

    with AnkiCore(desktop/"replica") as peer:
        peer.sync(*upstream)
        col = peer._collection
        assert col.db.all("select id,ease,time from revlog where cid=?",int(card["id"])) == [[stamp,3,1500]]
        note = col.get_note(int(card["note_id"]))
        note.fields[1] = "Updated by another device"
        col.update_note(note)
        peer.sync(*upstream)
    with TestClient(create_app(settings)) as api:
        api.headers["Authorization"] = "Bearer "+watch["token"]
        assert api.post(path,json={"events":[event]}).json()["acks"][0]["status"]=="synced_upstream"
        assert api.post("/api/v1/sync/anki").status_code==200
        changes = api.get("/api/v1/sync/changes",params={"after":page["cursor"]}).json()
        assert any(i["kind"]=="card" and "Updated by another device" in i["data"]["back"]
                   for i in changes["items"])
    with AnkiCore(bridge/"replica") as replica:
        assert replica._collection.db.scalar("select count(*) from revlog") == 1
