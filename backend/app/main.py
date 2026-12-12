import asyncio
import ipaddress
import json
import logging
import hmac
import os
import re
import time
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from functools import partial

from fastapi import APIRouter, Depends, FastAPI, HTTPException, Path, Query, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from .audit_mcp import MAX_MESSAGE, VERSIONS, dispatch, parse_message
from .auth import digest
from . import VERSION
from . import models as m
from .service import Service, Settings


class Guard:
    """Bound streamed bodies as well as Content-Length. Never log body, path or token."""
    def __init__(self, app):
        self.app = app
        self.buckets = defaultdict(deque)
        # Behind the documented nginx/Cloudflare tunnel every external client
        # shares the proxy's socket address, so keying the rate limiter on
        # scope["client"] put every user in one bucket and let a single client
        # exhaust the 15/min login budget for everybody. Only honour forwarded
        # addresses when the immediate peer is a configured trusted proxy, so a
        # direct caller cannot spoof its way into a fresh bucket.
        self.trusted = []
        # The default must include the Docker bridge gateway: inside a
        # container the peer is 172.17.0.1 (or the network's gateway), never
        # 127.0.0.1, so a loopback-only list silently disables the forwarded
        # headers and puts every client back in one bucket.
        #
        # Security note: trusting a private range means any process that can
        # reach this port from inside that range can choose its own bucket.
        # That is acceptable for the documented single-host deployment (the
        # only peers are the docker gateway and the local reverse proxy). A
        # multi-tenant network must narrow this to the proxy's exact address.
        default_proxies = "127.0.0.1,::1,172.16.0.0/12,10.0.0.0/8,192.168.0.0/16"
        for raw in os.environ.get("WC_TRUSTED_PROXIES", default_proxies).split(","):
            raw = raw.strip()
            if not raw:
                continue
            try:
                self.trusted.append(ipaddress.ip_network(raw, strict=False))
            except ValueError:
                logging.getLogger("wristcards").warning(
                    json.dumps({"event": "ignored_trusted_proxy", "value": raw}))

    def _trusted(self, host):
        try:
            addr = ipaddress.ip_address(host)
        except ValueError:
            return False
        return any(addr in net for net in self.trusted)

    def _client_key(self, scope):
        peer = (scope.get("client") or ("local", 0))[0]
        if not self._trusted(peer):
            return peer
        headers = dict(scope.get("headers") or ())
        # Cloudflare sets CF-Connecting-IP; nginx sets X-Real-IP and appends to
        # X-Forwarded-For. Take the right-most XFF entry, which is the one the
        # trusted proxy itself observed.
        candidate = headers.get(b"cf-connecting-ip") or headers.get(b"x-real-ip")
        if candidate:
            value = candidate.decode("latin-1").strip()
            if value:
                return value
        forwarded = headers.get(b"x-forwarded-for")
        if forwarded:
            parts = [p.strip() for p in forwarded.decode("latin-1").split(",") if p.strip()]
            if parts:
                return parts[-1]
        return peer

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        path = scope["path"]
        version = dict(scope["headers"]).get(b"x-wristcards-version", b"1")
        if path.startswith("/api/v1/") and version != b"1":
            return await JSONResponse({"detail": "unsupported_version"}, 400)(scope, receive, send)
        now = time.monotonic()
        sensitive = path.endswith(("/auth/login", "/devices/claim", "/devices/pair"))
        ip = self._client_key(scope)
        if len(self.buckets) > 4096:
            self.buckets = defaultdict(deque, {k: q for k, q in self.buckets.items()
                                               if q and q[-1] > now-60})
        audit = path.rstrip("/") == "/mcp"
        bucket = self.buckets[(ip, "audit" if audit else sensitive)]
        while bucket and bucket[0] <= now-60:
            bucket.popleft()
        if len(bucket) >= (15 if sensitive else 120 if audit else 1200):
            return await JSONResponse({"detail": "rate_limited"}, 429,
                                      headers={"Retry-After": "60"})(scope, receive, send)
        bucket.append(now)
        buf = bytearray()
        while True:
            msg = await receive()
            if msg["type"] == "http.disconnect":
                return
            buf.extend(msg.get("body", b""))
            if len(buf) > (MAX_MESSAGE if audit else 512 * 1024):
                return await JSONResponse({"detail": "body_too_large"}, 413)(scope, receive, send)
            if not msg.get("more_body"):
                break
        sent = False
        async def replay():
            nonlocal sent
            if sent:
                return await receive()
            sent = True
            return {"type": "http.request", "body": bytes(buf), "more_body": False}

        async def respond(message):
            if message["type"] == "http.response.start":
                message["headers"].append((b"cache-control", b"no-store"))
            await send(message)
        await self.app(scope, replay, respond)


def create_app(settings=None, factory=Service):
    @asynccontextmanager
    async def lifespan(app):
        with ThreadPoolExecutor(max_workers=1, thread_name_prefix="anki") as worker:
            app.state.worker = worker
            app.state.service = await run(factory, settings or Settings.environment())
            try:
                yield
            finally:
                await run(app.state.service.close)

    app = FastAPI(title="WristCards", version=VERSION, lifespan=lifespan,
                  docs_url=None, redoc_url=None, openapi_url=None)
    app.add_middleware(Guard)
    api = APIRouter(prefix="/api/v1", responses={
        code: {"model": m.Problem} for code in (400, 401, 403, 404, 409, 413, 422, 429, 503)
    })

    async def run(fn, *args, **kwargs):
        return await asyncio.get_running_loop().run_in_executor(
            app.state.worker, partial(fn, *args, **kwargs))

    @app.exception_handler(RequestValidationError)
    async def validation_error(request, exc):
        return JSONResponse({"detail": "invalid_request"}, 422)

    @app.exception_handler(ValueError)
    async def domain_error(request, exc):
        return JSONResponse({"detail": "invalid_cursor_or_conflict"}, 409)

    @app.exception_handler(Exception)
    async def unexpected(request, exc):
        logging.getLogger("wristcards").error('{"event":"internal_error","type":"%s"}',
                                              type(exc).__name__)
        return JSONResponse({"detail": "internal_error"}, 500)

    def service():
        return app.state.service

    async def authorized(device, fn, *args, **kwargs):
        # Recheck on the same worker turn as the read/write. Revocation or a scope
        # change may have run since the HTTP dependency authenticated this request.
        def invoke():
            service().history.is_owner(device)  # also rejects missing/revoked devices
            return fn(*args, **kwargs)
        return await run(invoke)

    bearer = HTTPBearer(auto_error=False)
    def require(admin=False):
        async def device(auth: HTTPAuthorizationCredentials | None = Depends(bearer)):
            if not auth:
                raise HTTPException(401, "authentication_required")
            return await run(service().accounts.authenticate, auth.credentials, admin)
        return device
    member = Depends(require())
    owner = Depends(require(True))

    @app.get("/health", response_model=m.Result)
    async def health():
        return {"ok": True}

    @app.get("/ready", response_model=m.Result)
    async def ready():
        await run(service().ledger.stats)
        return {"ok": True}

    @api.post("/auth/login", response_model=m.Credential)
    async def login(body: m.Login):
        return await run(service().accounts.login, body.password.get_secret_value(), body.name)

    @api.post("/devices/pair", response_model=m.Pairing)
    async def pair(device=owner):
        return await authorized(device, service().accounts.pair, device)

    @api.post("/devices/claim", response_model=m.Credential)
    async def claim(body: m.Claim):
        return await run(service().accounts.claim, body.code, body.name)

    @api.get("/devices", response_model=list[m.Device])
    async def devices(device=owner):
        return await authorized(device, service().accounts.devices)

    @api.post("/devices/revoke", response_model=m.Result)
    async def revoke(body: m.Revoke, device=owner):
        return await authorized(device, service().accounts.revoke, body.device_id)

    @api.get("/decks", response_model=list[m.Deck])
    async def decks(device=member):
        def selected():
            ids = service().history.scope(device)
            return [d for d in service().ledger.decks() if ids is None or d["id"] in ids]
        return await run(selected)

    @api.get("/profile", response_model=m.Profile)
    async def profile(device=member):
        return await authorized(device, service().history.profile)

    @api.post("/profile", response_model=m.Profile)
    async def save_profile(body: m.ProfileUpdate, device=member):
        return await authorized(device, service().history.save, device, body)

    @api.get("/reviews/history", response_model=m.HistoryPage)
    async def history(after: int = Query(0, ge=0, le=2**63-1),
                      limit: int = Query(100, ge=1, le=200), device=member):
        return await run(service().history.events, device, after, limit)

    @api.post("/sync/journal", response_model=m.Result)
    async def log_entry(body: m.SyncEntry, device=member):
        return await run(service().history.record, device, body)

    @api.get("/sync/journal")
    async def journal(before: int = Query(2**63-1, gt=0, le=2**63-1),
                      limit: int = Query(50, ge=1, le=100), device=owner):
        return await authorized(device, service().history.journal, before, limit)

    @api.get("/sync/bootstrap", response_model=m.Page)
    @api.get("/sync/changes", response_model=m.Page)
    async def page(request: Request, after: int = Query(0, ge=0, le=2**63-1),
                   until: int | None = Query(None, ge=0, le=2**63-1),
                   limit: int = Query(100, ge=1, le=200), device=member):
        bootstrap = request.url.path.endswith("/bootstrap")
        def selected():
            page = service().ledger.page(after=after, until=until, limit=limit, bootstrap=bootstrap)
            return service().history.filter_page(device, page)
        return await run(selected)

    @api.post("/reviews/batch", response_model=m.Receipt)
    async def submit(body: m.Batch, device=member):
        if any(event.device_id != device for event in body.events):
            raise HTTPException(403, "device_mismatch")
        events = [event.model_dump() for event in body.events]

        def receive():
            return service().ledger.submit(device, events, deck_ids=service().history.scope(device))
        return {"acks": await run(receive)}

    @api.get("/reviews/conflicts", response_model=m.Receipt)
    async def conflicts(device=member):
        return {"acks": await authorized(device, service().ledger.detail, device)}

    @api.get("/sync/status", response_model=m.Status)
    async def status(device=member):
        return await authorized(device, service().status)

    @api.post("/sync/anki", response_model=m.Status)
    async def sync(device=member):
        if getattr(app.state, "sync_task", None) is None or app.state.sync_task.done():
            app.state.sync_task = asyncio.create_task(authorized(device, service().sync, device))
        return await asyncio.shield(app.state.sync_task)

    @api.get("/media/manifest", response_model=list[m.Media])
    async def manifest(device=member):
        def selected():
            ids = service().history.scope(device)
            items = service().ledger.manifest()
            if ids is None:
                return items
            allowed = service().history.allowed_media(ids)
            return [item for item in items if item["id"] in allowed]
        return await run(selected)

    @api.get("/media/{media_id}", response_class=Response,
             responses={200: {"content": {"audio/mpeg": {"schema": {"type":"string","format":"binary"}}}}})
    async def media(media_id: str = Path(pattern="^[0-9a-f]{64}$"), device=member):
        def selected():
            ids = service().history.scope(device)
            if ids is not None and media_id not in service().history.allowed_media(ids):
                raise HTTPException(404, "unknown_media")
            return service().media(media_id)
        return Response(await run(selected), media_type="audio/mpeg", headers={"ETag": '"' + media_id + '"'})

    @app.post("/mcp")
    async def mcp(request: Request, auth: HTTPAuthorizationCredentials | None = Depends(bearer)):
        verifier = os.environ.get("WC_MCP_TOKEN_SHA256", "")
        if not re.fullmatch(r"[a-f0-9]{64}", verifier):
            raise HTTPException(404, "disabled")
        if request.headers.get("origin") is not None:
            raise HTTPException(403, "non_browser_clients_only")
        if (not auth or len(request.headers.getlist("authorization")) != 1
                or not hmac.compare_digest(digest(auth.credentials), verifier)):
            raise HTTPException(401, "invalid_audit_token")
        if request.headers.get("mcp-protocol-version", VERSIONS[0]) not in VERSIONS:
            raise HTTPException(400, "unsupported_version")
        try:
            if request.headers.get("content-type", "").split(";")[0].strip().lower() != "application/json":
                raise HTTPException(415, "expected_json")
            message = parse_message(await request.body())
        except (ValueError, RecursionError):
            raise HTTPException(400, "invalid_json") from None
        # Never enqueue audit SQL on the Anki worker. The reader owns a separate ro connection.
        reply = await asyncio.to_thread(dispatch, service().ledger.path, message)
        return Response(status_code=202) if reply is None else JSONResponse(reply)

    app.include_router(api)
    return app


app = create_app()
