import json
from pathlib import Path
import pytest
from app.auth import password_hash
from app.service import Settings
from app.main import create_app
from app.onboard import download_new, fingerprint


def test_explicit_init_rejects_existing_folder_before_connection(tmp_path):
    protected = tmp_path / "existing"
    protected.mkdir()
    marker = protected / "preserve"
    marker.write_text("unchanged")
    with pytest.raises(FileExistsError):
        download_new(protected, "https://invalid.example/", "unused", "unused")
    assert marker.read_text() == "unchanged"


def test_no_switch_to_another_upstream(monkeypatch,tmp_path):
    url = "https://example.invalid/anki/"
    secret = tmp_path / "synthetic"
    secret.write_text("test-only")
    root = tmp_path / "lab"
    (root / "replica").mkdir(parents=True)
    (root / "verified-origin").write_text(fingerprint(url, "original"))
    for key,value in dict(WC_DATA=str(root), WC_ANKI_URL=url, WC_ANKI_USER="different",
                          WC_ANKI_SECRET_FILE=str(secret), WC_ENABLE_WRITES="verified-and-enabled",
                          WC_PASSWORD_HASH=password_hash("lab")).items():
        monkeypatch.setenv(key,value)
    with pytest.raises(RuntimeError):
        Settings.environment()
    monkeypatch.setenv("WC_ANKI_USER","original")
    with pytest.raises(RuntimeError):
        Settings.environment()


def test_openapi_matches_checked_in_schema():
    spec = Path(__file__).resolve().parents[2]/"docs"/"openapi.json"
    assert json.loads(spec.read_text(encoding="utf8")) == create_app().openapi()


def test_synthetic_local_never_activates_an_upstream(tmp_path, monkeypatch):
    monkeypatch.setenv("WC_PASSWORD_HASH", password_hash("lab"))
    monkeypatch.setenv("WC_DATA", str(tmp_path))
    monkeypatch.setenv("WC_ANKI_URL", "")
    monkeypatch.setenv("WC_ENABLE_WRITES", "synthetic-local")
    with pytest.raises(RuntimeError):
        Settings.environment()
    (tmp_path/"synthetic-only").touch()
    assert Settings.environment().write_enabled and not Settings.environment().endpoint
    (tmp_path/"verified-origin").touch()
    with pytest.raises(RuntimeError):
        Settings.environment()
