"""Rate limiter must key on the real client, not on the reverse proxy.

Before this, Guard used scope["client"][0] while serve.py runs with
proxy_headers=False. Behind the documented nginx + Cloudflare tunnel every
external caller shares the proxy socket address, so one client exhausting the
15/min login budget locked out everybody else.
"""
import os

import pytest

from app.main import Guard


def scope(client, headers=()):
    return {"type": "http", "client": (client, 12345), "headers": list(headers),
            "path": "/api/v1/auth/login"}


@pytest.fixture
def guard():
    old = os.environ.get("WC_TRUSTED_PROXIES")
    os.environ["WC_TRUSTED_PROXIES"] = "127.0.0.1,::1"
    yield Guard(app=None)
    if old is None:
        os.environ.pop("WC_TRUSTED_PROXIES", None)
    else:
        os.environ["WC_TRUSTED_PROXIES"] = old


def test_forwarded_header_separates_clients_behind_proxy(guard):
    a = guard._client_key(scope("127.0.0.1", [(b"x-real-ip", b"203.0.113.7")]))
    b = guard._client_key(scope("127.0.0.1", [(b"x-real-ip", b"198.51.100.9")]))
    assert a == "203.0.113.7"
    assert b == "198.51.100.9"
    assert a != b


def test_cloudflare_header_is_preferred(guard):
    key = guard._client_key(scope("127.0.0.1", [
        (b"cf-connecting-ip", b"203.0.113.7"),
        (b"x-real-ip", b"10.0.0.1"),
    ]))
    assert key == "203.0.113.7"


def test_rightmost_forwarded_for_entry_is_used(guard):
    key = guard._client_key(scope("127.0.0.1", [
        (b"x-forwarded-for", b"1.2.3.4, 203.0.113.7"),
    ]))
    assert key == "203.0.113.7"


def test_untrusted_peer_cannot_spoof_forwarded_header(guard):
    # A direct caller is not a trusted proxy, so its headers are ignored.
    key = guard._client_key(scope("198.51.100.9", [(b"x-real-ip", b"203.0.113.7")]))
    assert key == "198.51.100.9"


def test_direct_callers_still_get_distinct_buckets(guard):
    a = guard._client_key(scope("198.51.100.9"))
    b = guard._client_key(scope("203.0.113.7"))
    assert a != b
