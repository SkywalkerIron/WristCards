"""Read-only WristCards MCP server. No Anki collection or device credentials needed."""
import json
import os
import re
import time
import sqlite3
import sys
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

from . import VERSION

MAX_MESSAGE = 64 * 1024
VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")
TOOLS = {
    "daily_reviews": "WristCards 今日或指定日逐卡评分、耗时、调度前后、确认及可疑信号。结果按复习时间归日，下一页沿用 day、through 和 next_offset 作为 offset，直至 more=false。信号需人工核实。",
    "sync_journal": "WristCards 当天手机、手表和 Anki 同步记录及版本。下一页沿用 day、through 和 next_offset 作为 offset，直至 more=false。"
}
SCHEMA = {"type": "object", "additionalProperties": False, "properties": {
    "day": {"type": "string", "format": "date", "description": "YYYY-MM-DD, default today"},
    "offset_minutes": {"type": "integer", "minimum": -720, "maximum": 840, "default": 480},
    "rollover": {"type": "integer", "minimum": 0, "maximum": 23, "default": 0},
    "offset": {"type": "integer", "minimum": 0, "default": 0},
    "through": {"type": "integer", "minimum": 0, "maximum": 2**63-1,
                "description": "Pass through from page one to exclude later arrivals."},
    "limit": {"type": "integer", "minimum": 1, "maximum": 100, "default": 40}
}}


def _details(raw):
    # Legacy or future log formats must not publish arbitrary data via MCP.
    values = json.loads(raw)
    keys = {"pending", "completed", "downloaded", "cachedBytes", "failed", "created",
            "accepted", "processing", "applied", "synced_upstream", "conflict", "rejected",
            "card", "deck", "media", "revision"}
    safe = {k: v for k, v in values.items() if k in keys and type(v) in (int, bool)}
    if isinstance(values.get("request_id"), str) and re.fullmatch("[a-fA-F0-9-]{36}", values["request_id"]):
        safe["request_id"] = values["request_id"]
    if values.get("error") in ("backup_failed", "sync_failed", "full_sync_required"):
        safe["error"] = values["error"]
    return safe


def _state(value):
    # Keep the audit contract numeric even if a future scheduler stores private metadata.
    fields = {"queue", "type", "step", "due", "last", "interval", "reps", "lapses", "difficulty", "stability"}
    return {k: v for k, v in value.items() if k in fields and (v is None or type(v) in (int, float))}


def describe(row):
    event = json.loads(row["payload"])
    before, after = _state(event["base_scheduler_state"]), _state(event["resulting_scheduler_state"])
    signals = []
    applied = _state(json.loads(row["processed_state"])) if row["processed_state"] else None
    if applied and any(applied[k] != after[k] for k in ("interval", "queue", "type", "reps", "lapses")):
        signals.append("bridge_state_mismatch")
    if applied and abs(applied["due"] - after["due"]) >= 1000:
        signals.append("bridge_due_mismatch")
    if after["reps"] != before["reps"] + 1:
        signals.append("unexpected_reps")
    if after["lapses"] < before["lapses"]:
        signals.append("lapses_decreased")
    if after["due"] <= event["reviewed_at"]:
        signals.append("due_not_after_review")
    if event["duration_ms"] == 0 or event["duration_ms"] > 300000:
        signals.append("check_duration")
    if row["status"] in ("conflict", "rejected"):
        signals.append(row["status"])
    if event["reviewed_at"] > row["accepted_at_ms"] + 60000:
        signals.append("clock_ahead")
    return dict(event_id=event["event_id"], card_id=event["card_id"], deck_id=row["deck_id"],
                reviewed_at=event["reviewed_at"], rating=event["rating"],
                seconds=event["duration_ms"] / 1000, before=before, after=after, applied_state=applied,
                base_revision=event["base_revision"], processed_revision=row["processed_revision"],
                status=row["status"], reason=row["reason"], received_at=row["accepted_at_ms"],
                synced_at=row["synced_at_ms"], signals=signals)


def report(db, tool, day=None, offset_minutes=480, rollover=0, offset=0, limit=40, through=None):
    if not all(type(x) is int for x in (offset, limit, offset_minutes, rollover)):
        raise ValueError
    if not (0 <= offset < 2**63 and 1 <= limit <= 100 and -720 <= offset_minutes <= 840 and 0 <= rollover <= 23):
        raise ValueError
    if day is not None and not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", day):
        raise ValueError
    if through is not None and (type(through) is not int or not 0 <= through < 2**63):
        raise ValueError
    latest_sql = ("SELECT COALESCE(MAX(rowid),0) FROM review_events" if tool == "daily_reviews"
                  else "SELECT COALESCE(MAX(revision),0) FROM sync_log")
    high = db.execute(latest_sql).fetchone()[0]
    through = min(high, through) if through is not None else high
    zone = timezone(timedelta(minutes=offset_minutes))
    selected = date.fromisoformat(day) if day is not None else (
        datetime.now(zone) - timedelta(hours=rollover)).date()
    start = int(datetime(selected.year, selected.month, selected.day, rollover, tzinfo=zone).timestamp()*1000)
    window = (start, start + 86400000, through)
    result = dict(day=str(selected), start_ms=start, end_exclusive_ms=window[1], offset=offset, through=through)
    if tool == "daily_reviews":
        predicate = ("json_extract(e.payload,'$.reviewed_at') >= ? AND "
                     "json_extract(e.payload,'$.reviewed_at') < ? AND e.rowid <= ?")
        counts = db.execute(f"""SELECT status, COUNT(*), SUM(json_extract(payload,'$.duration_ms'))
                            FROM review_events e WHERE {predicate} GROUP BY status""", window).fetchall()
        result["counts"] = {r[0]: r[1] for r in counts}
        latest = db.execute("""SELECT kind,happened_at,details FROM sync_log
            WHERE kind IN ('watch_sync','watch_failed','watch_report') AND happened_at < ?
            ORDER BY happened_at DESC,revision DESC LIMIT 1""", (window[1],)).fetchone()
        result["last_watch_report"] = (dict(kind=latest["kind"], at=latest["happened_at"],
                                           **_details(latest["details"])) if latest else None)
        result["received_during_day"] = db.execute(
            "SELECT COUNT(*) FROM review_events WHERE accepted_at_ms>=? AND accepted_at_ms<? AND rowid<=?", window).fetchone()[0]
        result["total_seconds"] = sum(r[2] for r in counts) / 1000
        result["confirmed_seconds"] = sum(r[2] for r in counts if r[0] == "synced_upstream") / 1000
        result["confirmed_cards"] = db.execute(
            f"SELECT COUNT(DISTINCT card_id) FROM review_events e WHERE {predicate} AND status='synced_upstream'",
            window).fetchone()[0]
        result["distinct_cards"] = db.execute(
            f"SELECT COUNT(DISTINCT card_id) FROM review_events e WHERE {predicate}", window).fetchone()[0]
        rows = db.execute(f"""SELECT e.*,json_extract(v.data,'$.deck_id') AS deck_id,
            json_extract(p.data,'$.state') AS processed_state
            FROM review_events e LEFT JOIN object_versions v
            ON v.revision=json_extract(e.payload,'$.base_revision') AND v.kind='card' AND v.id=e.card_id
            LEFT JOIN object_versions p ON p.revision=e.processed_revision AND p.kind='card' AND p.id=e.card_id
            WHERE {predicate} ORDER BY json_extract(payload,'$.reviewed_at'), e.rowid LIMIT ? OFFSET ?""",
            (*window, limit + 1, offset)).fetchall()
        result["items"] = [describe(row) for row in rows[:limit]]
    elif tool == "sync_journal":
        rows = db.execute("""SELECT revision,happened_at,kind,details,profile_revision,feed_revision
            FROM sync_log WHERE happened_at>=? AND happened_at<? AND revision<=? ORDER BY happened_at,revision
            LIMIT ? OFFSET ?""", (*window, limit + 1, offset)).fetchall()
        result["items"] = [dict(dict(r), details=_details(r["details"])) for r in rows[:limit]]
    else:
        raise ValueError
    result["more"] = len(rows) > limit
    result["next_offset"] = offset + len(result["items"])
    return result


def dispatch(path, message):
    ident = message.get("id") if isinstance(message, dict) else None

    if ident is not None and not (
        (type(ident) is int and -(2**63) <= ident < 2**63)
        or (isinstance(ident, str) and len(ident) <= 256 and not re.search(r"[\ud800-\udfff]", ident))
    ):
        return dict(jsonrpc="2.0", id=None, error=dict(code=-32600, message="Invalid request id"))

    def error(code, text):
        return dict(jsonrpc="2.0", id=ident, error=dict(code=code, message=text))

    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0" or not isinstance(message.get("method"), str):
        return error(-32600, "Invalid request")
    if ident is None:
        return None
    method = message["method"]
    params = message.get("params", {})
    if not isinstance(params, dict):
        return error(-32602, "Invalid params")
    if method == "initialize":
        version = params.get("protocolVersion")
        result = dict(protocolVersion=version if version in VERSIONS else VERSIONS[0],
                      capabilities={"tools": {}}, serverInfo=dict(name="wristcards-audit", version=VERSION))
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": [dict(name=k, description=v, inputSchema=SCHEMA,
                                annotations={"readOnlyHint": True, "openWorldHint": False})
                            for k, v in TOOLS.items()]}
    elif method == "tools/call":
        name = params.get("name")
        args = params.get("arguments", {})
        if (not isinstance(name, str) or name not in TOOLS or not isinstance(args, dict)
                or args.keys() - SCHEMA["properties"].keys() or None in args.values()):
            return error(-32602, "Unknown tool or invalid arguments")
        try:
            with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=2)) as db:
                deadline = time.monotonic() + 3
                db.set_progress_handler(lambda: int(time.monotonic() >= deadline), 10000)
                db.row_factory = sqlite3.Row
                db.execute("PRAGMA query_only=ON")
                db.execute("BEGIN")
                data = report(db, name, **args)
            result = {"content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False)}]}
        except (ValueError, TypeError, OverflowError):
            return error(-32602, "Invalid arguments")
        except (sqlite3.Error, OSError, KeyError, AttributeError):
            result = {"isError": True, "content": [{"type": "text", "text": "Audit unavailable"}]}
    else:
        return error(-32601, "Method not found")
    return dict(jsonrpc="2.0", id=ident, result=result)


def parse_message(data):
    def reject_constant(_):
        raise ValueError

    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError
        return fields

    return json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=reject_constant)


def serve_stdio(path, stream):
    while line := stream.readline(MAX_MESSAGE + 1):
        try:
            if len(line) > MAX_MESSAGE:
                while line and not line.endswith(b"\n"):
                    line = stream.readline(MAX_MESSAGE + 1)
                raise ValueError
            reply = dispatch(path, parse_message(line))
        except (ValueError, RecursionError):
            reply = dict(jsonrpc="2.0", id=None, error=dict(code=-32700, message="Parse error"))
        if reply is not None:
            print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    serve_stdio(Path(os.environ.get("WC_DATA", "./data")) / "ledger.sqlite", sys.stdin.buffer)
