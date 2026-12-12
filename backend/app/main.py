import asyncio
import logging
import time
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from functools import partial

from fastapi import APIRouter, Depends, FastAPI, HTTPException, Path, Query, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from . import VERSION
from . import models as m
from .service import Service, Settings


class Guard:
    """Bound streamed bodies as well as Content-Length. Never log body, path or token."""
    def __init__(self, app):
        self.app = app
        self.buckets = defaultdict(deque)

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        path = scope["path"]
        version = dict(scope["headers"]).get(b"x-wristcards-version", b"1")
        if path.startswith("/api/v1/") and version != b"1":
            return await JSONResponse({"detail": "unsupported_version"}, 400)(scope, receive, send)
        now = time.monotonic()
        sensitive = path.endswith(("/auth/login", "/devices/claim", "/devices/pair"))
        ip = (scope.get("client") or ["local"])[0]
        if len(self.buckets) > 4096:
            self.buckets = defaultdict(deque, {k: q for k, q in self.buckets.items()
                                               if q and q[-1] > now-60})
        bucket = self.buckets[(ip, sensitive)]
        while bucket and bucket[0] <= now-60:
            bucket.popleft()
        if len(bucket) >= (15 if sensitive else 1200):
            return await JSONResponse({"detail": "rate_limited"}, 429,
                                      headers={"Retry-After": "60"})(scope, receive, send)
        bucket.append(now)
        buf = bytearray()
        while True:
            msg = await receive()
            if msg["type"] == "http.disconnect":
                return
            buf.extend(msg.get("body", b""))
            if len(buf) > 512 * 1024:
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
        return await run(service().accounts.pair, device)

    @api.post("/devices/claim", response_model=m.Credential)
    async def claim(body: m.Claim):
        return await run(service().accounts.claim, body.code, body.name)

    @api.get("/devices", response_model=list[m.Device])
    async def devices(device=owner):
        return await run(service().accounts.devices)

    @api.post("/devices/revoke", response_model=m.Result)
    async def revoke(body: m.Revoke, device=owner):
        return await run(service().accounts.revoke, body.device_id)

    @api.get("/decks", response_model=list[m.Deck])
    async def decks(device=member):
        return await run(service().ledger.decks)

    @api.get("/sync/bootstrap", response_model=m.Page)
    @api.get("/sync/changes", response_model=m.Page)
    async def page(request: Request, after: int = Query(0, ge=0, le=2**63-1),
                   until: int | None = Query(None, ge=0, le=2**63-1),
                   limit: int = Query(100, ge=1, le=200), device=member):
        return await run(service().ledger.page, after=after, until=until, limit=limit,
                         bootstrap=request.url.path.endswith("/bootstrap"))

    @api.post("/reviews/batch", response_model=m.Receipt)
    async def submit(body: m.Batch, device=member):
        if any(event.device_id != device for event in body.events):
            raise HTTPException(403, "device_mismatch")
        events = [event.model_dump() for event in body.events]
        return {"acks": await run(service().ledger.submit, device, events)}

    @api.get("/reviews/conflicts", response_model=m.Receipt)
    async def conflicts(device=member):
        return {"acks": await run(service().ledger.detail, device)}

    @api.get("/sync/status", response_model=m.Status)
    async def status(device=member):
        return await run(service().status)

    @api.post("/sync/anki", response_model=m.Status)
    async def sync(device=member):
        if getattr(app.state, "sync_task", None) is None or app.state.sync_task.done():
            app.state.sync_task = asyncio.create_task(run(service().sync))
        return await asyncio.shield(app.state.sync_task)

    @api.get("/media/manifest", response_model=list[m.Media])
    async def manifest(device=member):
        return await run(service().ledger.manifest)

    @api.get("/media/{media_id}", response_class=Response,
             responses={200: {"content": {"audio/mpeg": {"schema": {"type":"string","format":"binary"}}}}})
    async def media(media_id: str = Path(pattern="^[0-9a-f]{64}$"), device=member):
        return Response(await run(service().media, media_id), media_type="audio/mpeg",
                        headers={"ETag": '"' + media_id + '"'})
    app.include_router(api)
    return app


app = create_app()
