from typing import Annotated, Literal
from pydantic import BaseModel, ConfigDict, Field, SecretStr, StringConstraints

Identifier = Annotated[str, StringConstraints(pattern=r"^[0-9]{1,19}$")]
Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=80)]
Positive = Annotated[int, Field(ge=1, le=2**63-1)]
Millis = Annotated[int, Field(ge=0, le=253402300799999)]


class Model(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False, strict=True)


class Login(Model):
    password: SecretStr = Field(max_length=1024)
    name: Name


class Claim(Model):
    code: str = Field(min_length=8, max_length=128)
    name: Name


class Credential(Model):
    device_id: str
    token: str


class Device(Model):
    device_id: str
    name: str
    revoked: bool


class Revoke(Model):
    device_id: str = Field(max_length=64)


class Pairing(Model):
    code: str


class Config(Model):
    version: str
    fsrs: bool
    weights: list[float]
    retention: float
    max_interval: int
    learn: list[float]
    relearn: list[float]
    autoplay: bool = True
    new_limit: int
    review_limit: int
    rollover: int


class Deck(Model):
    id: Identifier
    name: str
    config: Config


class CardState(Model):
    queue: int = Field(ge=-3, le=4)
    type: int = Field(ge=0, le=3)
    step: int = Field(ge=0, le=10000)
    due: Millis
    last: Millis | None = None
    interval: int = Field(ge=0, le=2**31-1)
    reps: int = Field(ge=0, le=2**31-1)
    lapses: int = Field(ge=0, le=2**31-1)
    difficulty: float | None = None
    stability: float | None = None


class Card(Model):
    base_revision: Positive
    id: Identifier
    note_id: Identifier
    deck_id: Identifier
    front: str
    back: str
    audio: list[str]
    state: CardState
    config_version: str
    raw: str
    unsupported: str | None = None


class Media(Model):
    id: str = Field(pattern="^[0-9a-f]{64}$")
    size: int
    name: str


class Change(Model):
    revision: Positive
    kind: Literal["card", "deck", "media"]
    id: str
    deleted: bool
    data: Card | Deck | Media | None


class Page(Model):
    items: list[Change]
    cursor: int
    until: int
    more: bool


class ReviewEvent(Model):
    event_id: str = Field(pattern=r"(?i)^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$")
    device_id: Name
    client_sequence: int = Field(ge=1, le=2**63-2)
    card_id: Identifier
    rating: int = Field(ge=1, le=4)
    reviewed_at: Millis
    duration_ms: int = Field(ge=0, le=86_400_000)
    base_revision: Positive
    base_scheduler_state: CardState
    scheduler_version: str = Field(max_length=80)
    config_version: str = Field(max_length=128)
    resulting_scheduler_state: CardState


class Batch(Model):
    events: list[ReviewEvent] = Field(min_length=1, max_length=100)


class Ack(Model):
    event_id: str
    status: Literal["accepted", "applied", "synced_upstream", "conflict", "rejected"]
    reason: str | None = None


class Receipt(Model):
    acks: list[Ack]


class Status(Model):
    version: str
    anki_version: str
    upstream: bool
    write_enabled: bool
    counts: dict[str, int]
    error: str | None


class Result(Model):
    ok: bool


class Problem(Model):
    detail: str


class Preferences(Model):
    deckIDs: list[Identifier] = Field(max_length=5000)
    allDecks: bool
    audio: Literal["none", "onDemand", "all"]
    wifiOnly: bool
    autoSync: bool
    cacheMB: int = Field(ge=1, le=2048)
    clearAudioID: str | None = Field(default=None, pattern=r"^[0-9a-fA-F-]{36}$")
    muted: bool = False
    volume: float = Field(default=0.7, ge=0, le=1)
    autoplay: bool = False
    studyHaptics: bool = True
    swipeReveal: bool = True
    managerHaptics: bool = True


class ProfileUpdate(Model):
    revision: int = Field(ge=0)
    preferences: Preferences


class Profile(Model):
    revision: int
    preferences: Preferences | None


class Snapshot(Model):
    event: ReviewEvent
    status: str
    reason: str | None


class HistoryPage(Model):
    items: list[Snapshot]
    cursor: int
    more: bool
    next_sequence: Positive


class SyncEntry(Model):
    id: str = Field(pattern=r"^[0-9a-fA-F-]{36}$")
    at: Millis
    kind: Literal["watch_report", "phone_setup", "phone_sync", "watch_sync", "watch_failed"]
    pending: int = Field(ge=0, le=2**31-1)
    completed: int = Field(ge=0, le=2**31-1)
    downloaded: int = Field(ge=0, le=2**31-1)
    cachedBytes: Millis
    failed: bool
    profile_revision: int | None = Field(default=None, ge=0, le=2**63-1)
    request_id: str | None = Field(default=None, pattern=r"^[0-9a-fA-F-]{36}$")
