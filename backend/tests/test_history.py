import hashlib
import json
import secrets
import os
import subprocess
import sys
import time
import uuid
from datetime import datetime, timezone

from app.audit_mcp import dispatch
from test_api import BASE, HASH, STATE, client, login


def pair(c):
    code = c.post(BASE+"/devices/pair").json()["code"]
    watch = c.post(BASE+"/devices/claim", json={"name": "synthetic", "code": code}).json()
    return {"Authorization": "Bearer " + watch["token"]}, watch["device_id"]


def preferences():
    return dict(deckIDs=["1"], allDecks=False, audio="all", wifiOnly=True, autoSync=True,
                cacheMB=256, volume=0.25, autoplay=True, muted=True)


def event(device, seq, at):
    return dict(event_id=str(uuid.uuid4()), device_id=device, client_sequence=seq,
                card_id="9007199254740993", rating=3, reviewed_at=at, duration_ms=1250,
                base_revision=1, base_scheduler_state=STATE,
                resulting_scheduler_state={**STATE, "reps": 1, "due": at+60000},
                scheduler_version="fsrs6-v1", config_version="v1")


def test_settings_scope_and_media(tmp_path):
    url = BASE+"/profile"
    with client(tmp_path) as c:
        login(c)
        headers, device = pair(c)
        assert c.get(url).json()["preferences"] is None
        p = preferences()
        profile = c.post(url, json=dict(revision=0, preferences=p)).json()
        assert profile["revision"] == 1
        assert c.get(BASE+"/media/"+HASH, headers=headers).status_code == 200
        assert c.post(url, headers=headers, json=dict(revision=1, preferences=dict(p, allDecks=True))).status_code == 403
        assert c.post(url, headers=headers, json=dict(revision=1, preferences=dict(p, volume=2))).status_code == 422
        changed = c.post(url, headers=headers, json=dict(revision=1, preferences=dict(p, volume=0.1))).json()
        assert changed["revision"] == 2
        assert c.post(url, json=profile).status_code == 409
        assert c.post(url, json=dict(revision=2, preferences=dict(p, deckIDs=[]))).status_code == 200
        assert not c.get(BASE+"/decks", headers=headers).json()
        for path in ("/sync/changes", "/sync/bootstrap"):
            items = c.get(BASE+path, headers=headers).json()["items"]
            assert len(items) == 3 and all(i["deleted"] and i["data"] is None for i in items)
        assert not c.get(BASE+"/media/manifest", headers=headers).json()
        assert c.get(BASE+"/media/"+HASH, headers=headers).status_code == 404
        assert c.get(BASE+"/media/"+HASH).status_code == 200
        outside = event(device, 1, int(time.time()*1000))
        ack = c.post(BASE+"/reviews/batch", headers=headers, json={"events":[outside]}).json()["acks"][0]
        assert ack["status"] == "conflict" and ack["reason"] == "deck_outside_selection"
        assert not c.get(BASE+"/reviews/history", headers=headers).json()["items"]
        assert len(c.get(BASE+"/reviews/history").json()["items"]) == 1
        assert c.get(BASE+"/decks").json()[0]["id"] == "1"
        assert c.post(BASE+"/decks", json={}).status_code == 405
        assert c.delete(BASE+"/decks/1").status_code in (404,405)
        assert c.get(BASE+"/sync/journal", headers=headers).status_code == 403
    with client(tmp_path) as c:
        login(c)
        assert c.get(url).json()["preferences"]["deckIDs"] == []


def test_reinstall_journal_and_mcp(tmp_path, monkeypatch):
    key = secrets.token_urlsafe(32)
    monkeypatch.delenv("WC_MCP_TOKEN_SHA256", raising=False)
    stamp = int(datetime(2026, 12, 11, 16, tzinfo=timezone.utc).timestamp()*1000)
    with client(tmp_path) as c:
        login(c)
        headers, device = pair(c)
        events = [event(device, i+1, stamp+i-1) for i in range(3)]
        events[1]["duration_ms"] = 0
        for _ in range(2):
            assert c.post(BASE+"/reviews/batch", headers=headers, json={"events":events}).status_code == 200
        first = c.get(BASE+"/reviews/history?limit=2", headers=headers).json()
        assert first["next_sequence"] == 4 and first["more"]
        assert len(c.get(BASE+"/reviews/history", params={"after": first["cursor"]},
                         headers=headers).json()["items"]) == 1
        new, _ = pair(c)
        restored = c.get(BASE+"/reviews/history", headers=new).json()
        assert restored["next_sequence"] == 1 and len(restored["items"]) == 3
        entry = dict(id=str(uuid.uuid4()), kind="watch_report", at=stamp, completed=3,
                     downloaded=20, cachedBytes=17, pending=3, failed=False)
        for _ in range(2):
            assert c.post(BASE+"/sync/journal", json=entry).status_code == 200
        assert len(c.get(BASE+"/sync/journal").json()) == 1
        assert c.post(BASE+"/sync/journal", json=dict(entry, token="forbidden")).status_code == 422
        assert c.post(BASE+"/sync/anki").status_code == 200
        assert len(c.get(BASE+"/sync/journal").json()) == 3
        request = dict(jsonrpc="2.0", method="initialize", id=1)
        assert c.post("/mcp", json=request).status_code == 404
        monkeypatch.setenv("WC_MCP_TOKEN_SHA256", hashlib.sha256(key.encode()).hexdigest())
        assert c.post("/mcp", json=request).status_code == 401
        c.headers["Authorization"] = "Bearer " + key
        assert c.get(BASE+"/decks").status_code == 401
        assert c.post("/mcp", json=request, headers={"Origin":"https://example.invalid"}).status_code == 403
        assert c.post("/mcp", json=request).json()["result"]["capabilities"] == {"tools": {}}
        assert c.post("/mcp", json=dict(jsonrpc="2.0", method="notifications/initialized")).status_code == 202
        request["method"] = "tools/list"
        tools = c.post("/mcp", json=request).json()["result"]["tools"]
        assert all(t["annotations"]["readOnlyHint"] for t in tools)
        request["method"] = "tools/call"
        request["params"] = dict(name="daily_reviews", arguments=dict(day="2026-12-12", limit=1))
        body = c.post("/mcp", json=request).json()["result"]
        report = json.loads(body["content"][0]["text"])
        assert report["counts"] == {"accepted": 2} and report["total_seconds"] == 1.25
        assert report["items"][0]["signals"] == ["check_duration"] and report["more"]
        assert report["items"][0]["card_id"] == "9007199254740993"
        request["params"]["arguments"]["offset"] = 1
        reply = dispatch(tmp_path/"ledger.sqlite", request)
        assert json.loads(reply["result"]["content"][0]["text"])["items"][0]["seconds"] == 1.25
        request["params"] = dict(name="sync_journal", arguments=dict(day="2026-12-12"))
        reply = c.post("/mcp", json=request).json()
        assert any(x["kind"] == "watch_report" for x in json.loads(reply["result"]["content"][0]["text"])["items"])
        for bad in [dict(name="delete_deck"),dict(name="daily_reviews",arguments=dict(limit=0))]:
            assert "error" in c.post("/mcp",json=dict(request, params=bad)).json()


def test_failed_backup_stops_native_sync(tmp_path):
    import pytest
    from fastapi import HTTPException
    from app.auth import password_hash
    from app.service import Service, Settings
    from test_api import Catalog

    class Broken(Catalog):
        def checkpoint(self, folder):
            raise OSError("synthetic failure")

        def sync(self, *args):
            raise AssertionError("must stop before native sync")

    service = Service(Settings(tmp_path, password_hash("synthetic"), "http://127.0.0.1/",
                               write_enabled=True), Broken)
    try:
        with pytest.raises(HTTPException) as failure:
            service.sync()
        assert failure.value.detail == "backup_failed"
        assert service.history.journal(999, 1)[0]["kind"] == "anki_failed"
    finally:
        service.close()


def test_stdio_end_to_end(tmp_path):
    with client(tmp_path) as c:
        user = login(c)
        e = event(user["device_id"], 1, int(time.time() * 1000))
        assert c.post(BASE+"/reviews/batch", json={"events": [e]}).status_code == 200
        requests = [
            dict(jsonrpc="2.0", id=1, method="initialize", params={"protocolVersion":"2025-06-18"}),
            dict(jsonrpc="2.0", method="notifications/initialized"),
            dict(jsonrpc="2.0", id=2, method="tools/list"),
            dict(jsonrpc="2.0", id=3, method="tools/call", params={"name":"daily_reviews"}),
        ]
        result = subprocess.run([sys.executable, "-m", "app.audit_mcp"],
                                input="".join(json.dumps(req)+"\n" for req in requests),
                                env=dict(os.environ, WC_DATA=str(tmp_path)),
                                capture_output=True, text=True, timeout=10, check=True)
        replies = [json.loads(line) for line in result.stdout.splitlines()]
        assert [r["id"] for r in replies] == [1,2,3]
        assert replies[0]["result"]["protocolVersion"] == "2025-06-18"
        report = json.loads(replies[2]["result"]["content"][0]["text"])
        assert report["items"][0]["event_id"] == e["event_id"]
        assert report["items"][0]["seconds"] == 1.25
        assert report["counts"] == {"accepted": 1}
        assert not result.stderr
