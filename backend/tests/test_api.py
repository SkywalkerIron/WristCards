"""HTTP contract and failure tests. Real SQLite, synthetic catalog, no network."""
import hashlib
import json
import time
import uuid
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from app.auth import password_hash
from app.backup import create, restore
from app.service import Settings, Service
from app.main import create_app

BASE = "/api/v1"
CONTENT = b"ID3\x04synthetic-media-test"
HASH = hashlib.sha256(CONTENT).hexdigest()
CONFIG = dict(version="v1", fsrs=True, weights=[], retention=.9, max_interval=36500,
              learn=[1,10], relearn=[10], new_limit=20, review_limit=200, rollover=4)
STATE = dict(queue=0, type=0, step=0, due=0, interval=0, reps=0, lapses=0,
             difficulty=None, stability=None, last=None)


class Catalog:
    def __init__(self, root):
        root.mkdir(exist_ok=True)
        self.path = root / "test.mp3"
        self.path.write_bytes(CONTENT)

    def close(self):
        pass

    def records(self):
        yield "deck", dict(id="1", name="词汇::英文", config=CONFIG)
        yield "card", dict(id="9007199254740993", note_id="2", deck_id="1", front="study",
                           back="学习", audio=[HASH], state=STATE, raw="{}", config_version="v1")
        yield "media", dict(id=HASH, size=len(CONTENT), name="test.mp3")

    def media_path(self, key):
        if key != HASH:
            raise KeyError(key)
        return self.path


def client(root):
    return TestClient(create_app(Settings(root, password_hash("synthetic-test-only")),
                                 lambda settings: Service(settings, Catalog)))


def login(c):
    reply = c.post(BASE+"/auth/login", json=dict(password="synthetic-test-only", name="phone"))
    assert reply.status_code == 200, reply.text
    c.headers["Authorization"] = "Bearer " + reply.json()["token"]
    return reply.json()


def test_pair_claim_revoke_replay(tmp_path):
    with client(tmp_path) as c:
        assert c.get(BASE+"/decks").status_code == 401
        assert c.get(BASE+"/decks",headers={"X-WristCards-Version":"2"}).status_code == 400
        assert c.get("/openapi.json").status_code == 404
        assert c.get("/ready").json()["ok"]
        phone = login(c)
        code = c.post(BASE+"/devices/pair").json()["code"]
        body = dict(name="S8", code=code)
        watch = c.post(BASE+"/devices/claim", json=body).json()
        assert c.post(BASE+"/devices/claim", json=body).status_code == 401
        watch_auth = {"Authorization": "Bearer " + watch["token"]}
        assert c.get(BASE+"/devices", headers=watch_auth).status_code == 403
        assert c.post(BASE+"/devices/pair", headers=watch_auth).status_code == 403
        assert c.get(BASE+"/decks", headers=watch_auth).json()[0]["name"] == "词汇::英文"
        assert c.post(BASE+"/devices/revoke", json={"device_id":watch["device_id"]}).json()["ok"]
        assert c.get(BASE+"/decks", headers=watch_auth).status_code == 401
    raw = (tmp_path / "accounts.sqlite").read_bytes()
    for secret in (watch["token"], phone["token"], code, "synthetic-test-only"):
        assert secret.encode() not in raw


def test_pages_events_restart_and_backup(tmp_path):
    root = tmp_path/"data"
    with client(root) as c:
        phone = login(c)
        page = c.get(BASE+"/sync/bootstrap?limit=1").json()
        assert page["more"]
        tail = c.get(BASE+"/sync/bootstrap", params={"after":page["cursor"],"until":page["until"]}).json()
        card = next(i for i in page["items"]+tail["items"] if i["kind"] == "card")
        assert card["data"]["id"] == "9007199254740993"
        event = dict(event_id=str(uuid.uuid4()), device_id=phone["device_id"], client_sequence=1,
                     card_id=card["id"], rating=3, reviewed_at=int(time.time()*1000), duration_ms=750,
                     base_revision=card["revision"], base_scheduler_state=STATE,
                     resulting_scheduler_state={**STATE, "reps":1}, scheduler_version="fsrs6-v1",
                     config_version="v1")
        post = BASE+"/reviews/batch"
        assert c.post(post,json={"events":[{**event,"device_id":"other"}]}).status_code == 403
        assert c.post(post,json={"events":[{**event,"rating":5}]}).status_code == 422
        for _ in range(2):
            assert c.post(post,json={"events":[event]}).json()["acks"][0]["status"] == "accepted"
        status = c.post(BASE+"/sync/anki").json()
        assert status["write_enabled"] is False and status["counts"]["accepted"] == 1
        assert not c.get(BASE+"/sync/changes",params={"after":tail["cursor"]}).json()["items"]
    create(root,tmp_path/"backup")
    restore(tmp_path/"backup",tmp_path/"restored")
    for target in (root,tmp_path/"restored"):
        with client(target) as c:
            c.headers["Authorization"] = "Bearer " + phone["token"]
            assert c.post(post,json={"events":[event]}).json()["acks"][0]["status"] == "accepted"
            assert c.get(BASE+"/sync/status").json()["counts"]["accepted"] == 1
    with pytest.raises(ValueError):
        restore(tmp_path/"backup",root)
    (tmp_path/"backup/data/replica/test.mp3").write_bytes(b"broken")
    with pytest.raises(ValueError):
        restore(tmp_path/"backup",tmp_path/"corrupt")


def test_guard_validation_media_and_limits(tmp_path):
    with client(tmp_path) as c:
        login(c)
        assert c.get(BASE+"/media/manifest").json()[0]["id"] == HASH
        assert c.get(BASE+"/media/"+HASH).content == CONTENT
        assert c.get(BASE+"/media/"+"0"*64).status_code == 404
        assert c.get(BASE+"/media/%2E%2E%2Faccounts.sqlite").status_code in (404,422)
        (tmp_path/"replica/test.mp3").write_bytes(b"interrupted")
        assert c.get(BASE+"/media/"+HASH).status_code == 409
        assert c.post(BASE+"/reviews/batch", content=b" "*530000).status_code == 413
        assert c.get(BASE+"/sync/changes?limit=201").status_code == 422
        for _ in range(15):
            reply = c.post(BASE+"/auth/login",json={"password":"secret-must-not-echo"})
            assert "secret-must-not-echo" not in reply.text
        assert reply.status_code == 429


def test_production_fails_closed(monkeypatch,tmp_path):
    monkeypatch.setenv("WC_DATA", str(tmp_path))
    monkeypatch.setenv("WC_PASSWORD_HASH",password_hash("isolated"))
    monkeypatch.setenv("WC_ANKI_URL","http://invalid.example/")
    with pytest.raises(RuntimeError):
        Settings.environment()
    monkeypatch.setenv("WC_ANKI_URL","")
    monkeypatch.setenv("WC_ENABLE_WRITES","verified-and-enabled")
    with pytest.raises(RuntimeError):
        Settings.environment()


def test_no_second_native_roundtrip_when_idle(tmp_path):
    calls = []
    class CountingCatalog(Catalog):
        def sync(self, *args):
            calls.append("native")

    service = Service(Settings(tmp_path, password_hash("synthetic"), "http://127.0.0.1/",
                               write_enabled=True), CountingCatalog)
    try:
        assert service.sync()["counts"]["applied"] == 0
        assert calls == ["native"]
    finally:
        service.close()
