from pathlib import Path
import pytest
from fastapi.testclient import TestClient
from app.auth import password_hash
from app.main import create_app
from app.service import Settings
from app.synthetic import seed
from app.backup import create, restore


def test_native_replica_http_pagination_and_restored_copy(tmp_path):
    root = tmp_path / "new"
    seed(root, 101)
    with pytest.raises(FileExistsError):
        seed(root, 1)
    verifier = password_hash("test")
    for path in [root, tmp_path/"restored"]:
        with TestClient(create_app(Settings(path, verifier))) as client:
            credential = client.post("/api/v1/auth/login", json={"name":"lab","password":"test"}).json()
            client.headers["Authorization"] = "Bearer " + credential["token"]
            status = client.post("/api/v1/sync/anki").json()
            assert status["counts"]["card"] == 101
            assert not status["write_enabled"]
            first = client.get("/api/v1/sync/bootstrap?limit=80").json()
            assert len(first["items"]) == 80 and first["more"]
            second = client.get("/api/v1/sync/bootstrap",params={
                "limit":80,"until":first["until"],"after":first["cursor"]}).json()
            items = first["items"] + second["items"]
            assert len({item["id"] for item in items if item["kind"]=="card"}) == 101
            assert all(isinstance(item["id"],str) for item in items)
            assert any("合成卡" in item["data"]["back"] for item in items if item["kind"]=="card")
        if path == root:
            create(root,tmp_path/"copy")
            restore(tmp_path/"copy",tmp_path/"restored")
