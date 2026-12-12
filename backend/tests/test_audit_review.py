"""Disposable SQLite + ASGI regression cases for the 0.2.1 review."""
import hashlib
import json
import secrets
import sqlite3
import uuid

import pytest

from app import audit_mcp
from app.auth import password_hash
from app.service import Service, Settings
from test_api import BASE, Catalog, client, login
from test_history import event, pair, preferences


def audit(path, **args):
    result = audit_mcp.dispatch(path / "ledger.sqlite", dict(
        jsonrpc="2.0", id=4, method="tools/call", params=dict(name="daily_reviews", arguments=args)))
    return json.loads(result["result"]["content"][0]["text"])


def test_audit_pages_do_not_shift_on_late_upload(tmp_path):
    with client(tmp_path) as c:
        device = login(c)["device_id"]
        day = dict(day="2026-12-12", limit=1)
        stamp = 1797004800000
        reviews = [event(device, i, stamp+i) for i in (1, 2)]
        assert c.post(BASE+"/reviews/batch", json={"events": reviews}).status_code == 200
        first = audit(tmp_path, **day)
        assert first["items"][0]["event_id"] == reviews[0]["event_id"]
        assert first["confirmed_cards"] == first["confirmed_seconds"] == 0
        assert c.post(BASE+"/reviews/batch", json={"events": [event(device, 3, stamp)]}).status_code == 200
        second = audit(tmp_path, offset=first["next_offset"], through=first["through"], **day)
        assert second["items"][0]["event_id"] == reviews[1]["event_id"]
        assert not second["more"] and second["counts"] == {"accepted": 2}
        assert audit(tmp_path, **day)["counts"] == {"accepted": 3}


def test_mcp_request_limits_and_read_only(tmp_path, monkeypatch):
    key = secrets.token_urlsafe(32)
    monkeypatch.setenv("WC_MCP_TOKEN_SHA256", hashlib.sha256(key.encode()).hexdigest())
    with client(tmp_path) as c:
        c.headers["Authorization"] = "Bearer " + key
        assert c.post("/mcp", content=b"{}", headers={"content-type":"text/plain"}).status_code == 415
        assert c.post("/mcp", content=b" "*(audit_mcp.MAX_MESSAGE+1)).status_code == 413
        assert c.post("/mcp", content=b'{"id":1,"id":2}', headers={"content-type":"application/json"}).status_code == 400
        assert c.post("/mcp", json=dict(jsonrpc="2.0", id={}, method="ping")).json()["error"]["code"] == -32600
        for args in [{"day":"20261212"}, {"day":None}, {"limit":True}, {"through":-1}, {"extra":4}]:
            msg = dict(jsonrpc="2.0", id=1, method="tools/call", params=dict(name="daily_reviews", arguments=args))
            assert c.post("/mcp",json=msg).json()["error"]["code"] == -32602
        def check_connection(db, *args, **kwargs):
            assert db.execute("PRAGMA query_only").fetchone()[0] == 1
            with pytest.raises(sqlite3.OperationalError):
                db.execute("CREATE TABLE disposable_check(id INTEGER)")
            return {"verified":True}
        monkeypatch.setattr(audit_mcp, "report", check_connection)
        assert audit(tmp_path)["verified"]


def test_moved_card_history_and_revoked_scope(tmp_path):
    service = Service(Settings(tmp_path, password_hash("synthetic-only")), Catalog)
    try:
        owner = service.accounts.login("synthetic-only", "test")["device_id"]
        watch = service.accounts.claim(service.accounts.pair(owner)["code"], "watch")["device_id"]
        items = service.ledger.page(bootstrap=True)["items"]
        card = next(item for item in items if item["kind"] == "card")
        e = dict(event(watch, 1, 1000), base_revision=card["revision"])
        service.ledger.submit(watch,[e])
        from app.models import ProfileUpdate
        service.history.save(owner, ProfileUpdate(revision=0, preferences=preferences()))
        assert len(service.history.events(watch, 0, 10)["items"]) == 1
        service.ledger.refresh_record("card", dict(card["data"], deck_id="2"))
        service.history.save(owner, ProfileUpdate(revision=1, preferences=dict(preferences(), deckIDs=["2"])))
        assert not service.history.events(watch, 0, 10)["items"]
        assert len(service.history.events(owner, 0, 10)["items"]) == 1
        late = dict(event(watch, 2, 1001), base_revision=card["revision"])
        ack = service.ledger.submit(watch, [late], deck_ids=service.history.scope(watch))[0]
        assert ack["status"] == "conflict" and ack["reason"] == "deck_outside_selection"
        assert not service.history.events(watch, 0, 10)["items"]
        assert len(service.history.events(owner, 0, 10)["items"]) == 2
        service.accounts.revoke(watch)
        from fastapi import HTTPException
        with pytest.raises(HTTPException) as failure:
            service.history.scope(watch)
        assert failure.value.status_code == 401
    finally:
        service.close()


def test_journal_role_and_private_fields(tmp_path):
    with client(tmp_path) as c:
        login(c)
        headers, _ = pair(c)
        entry = dict(id=str(uuid.uuid4()), kind="phone_setup", at=1000, completed=0, pending=0,
                     downloaded=0, cachedBytes=0, failed=False)
        assert c.post(BASE+"/sync/journal", headers=headers, json=entry).status_code == 403
        assert c.post(BASE+"/sync/journal", json=dict(entry, kind="watch_sync")).status_code == 403
        assert c.post(BASE+"/sync/journal", json=dict(entry, completed=2**63)).status_code == 422
        assert audit_mcp._details(json.dumps({"pending": 1, "future_private_field":"test"})) == {"pending":1}


def test_confirmed_totals_keep_attempts_and_exclude_private_state(tmp_path):
    # Synthetic ledger only. Model receipt states independently of native Anki.
    with client(tmp_path) as c:
        device = login(c)["device_id"]
        events = [event(device, i, 1797004800000+i) for i in range(1, 5)]
        assert c.post(BASE+"/reviews/batch", json={"events": events}).status_code == 200
    with sqlite3.connect(tmp_path/"ledger.sqlite") as db:
        for e, status in zip(events, ["synced_upstream", "synced_upstream", "conflict", "rejected"]):
            e["base_scheduler_state"] = dict(e["base_scheduler_state"], private="not for audit")
            db.execute("UPDATE review_events SET status=?,payload=? WHERE event_id=?",
                       (status, json.dumps(e), e["event_id"]))
    report = audit(tmp_path, day="2026-12-12")
    assert report["total_seconds"] == 5 and report["confirmed_seconds"] == 2.5
    assert report["confirmed_cards"] == report["distinct_cards"] == 1
    assert "not for audit" not in json.dumps(report)
    assert [r["signals"] for r in report["items"][-2:]] == [["conflict"], ["rejected"]]
