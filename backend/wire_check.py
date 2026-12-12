"""Run in a NEW disposable lab. Shares only synthetic JSON with Swift tests."""
from pathlib import Path
import argparse
import json
import os
import subprocess
import sys
import time
from app.auth import password_hash
from app.models import Batch, Page
from app.service import Service, Settings
from app.synthetic import seed

def check(root, mode):
    if mode == "prepare":
        root.mkdir(exist_ok=False)
        seed(root / "data", 4)
    if not (root/"data"/"synthetic-only").is_file():
        raise RuntimeError("not a synthetic test folder")
    if mode == "verify":
        subprocess.run([sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider",
                        "--tb=short", "tests/verify_wire.py"], cwd=Path(__file__).parent,
                       env=dict(os.environ, WRIST_WIRE_LAB=str(root)), check=True)
    service = Service(Settings(root / "data", password_hash("wire-test-only"), write_enabled=True))
    try:
        if mode == "prepare":
            page = Page.model_validate(service.ledger.page(bootstrap=True))
            (root/"page.json").write_text(page.model_dump_json(), encoding="utf8")
            (root/"time.txt").write_text(str(int(time.time())*1000-85000+123))
        else:
            batch = Batch.model_validate_json((root/"events.json").read_text())
            events = [event.model_dump() for event in batch.events]
            ids = [e["event_id"] for e in events]
            assert len(set(ids)) == 5
            service.ledger.submit("swift-test", events)
            service.sync()
            service.ledger.submit("swift-test", events)
            service.sync()
            acks = service.ledger.acks("swift-test",ids)
            print([(e["rating"], next(a for a in acks if a["event_id"]==e["event_id"])) for e in events])
            rows = service.core._collection.db.all("select id, ease from revlog order by id")
            print("actual", rows)
            # No network is configured, applied is the strongest possible acknowledgement.
            for event in events:
                ack = next(a for a in acks if a["event_id"]==event["event_id"])
                if ack["status"] == "applied":
                    assert rows.count([event["reviewed_at"],event["rating"]]) == 1
                else:
                    assert ack["status"] == "conflict" and ack.get("reason")
                    assert [event["reviewed_at"],event["rating"]] not in rows
            assert sorted(ids) == sorted(a["event_id"] for a in acks)
            assert len(rows) == 5 and all(a["status"] == "applied" for a in acks)
    finally:
        service.close()

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("mode", choices=["prepare","verify"])
    p.add_argument("root",type=Path)
    args=p.parse_args()
    check(args.root.resolve(),args.mode)
