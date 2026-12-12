CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

INSERT OR IGNORE INTO meta(key, value) VALUES
    ('current_revision', '0'),
    ('change_floor', '0');

CREATE TABLE IF NOT EXISTS current_objects (
    kind TEXT NOT NULL CHECK (kind IN ('card', 'deck', 'media')),
    id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    data TEXT,
    PRIMARY KEY (kind, id),
    CHECK ((deleted = 1 AND data IS NULL) OR (deleted = 0 AND data IS NOT NULL))
);

CREATE TABLE IF NOT EXISTS object_versions (
    revision INTEGER PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('card', 'deck', 'media')),
    id TEXT NOT NULL,
    deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    data TEXT,
    changed_at_ms INTEGER NOT NULL,
    CHECK ((deleted = 1 AND data IS NULL) OR (deleted = 0 AND data IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS object_versions_lookup
    ON object_versions(kind, id, revision DESC);

CREATE TABLE IF NOT EXISTS change_log (
    revision INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL CHECK (kind IN ('card', 'deck', 'media')),
    id TEXT NOT NULL,
    deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)),
    data TEXT,
    changed_at_ms INTEGER NOT NULL,
    CHECK ((deleted = 1 AND data IS NULL) OR (deleted = 0 AND data IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS change_log_page ON change_log(revision);

CREATE TABLE IF NOT EXISTS review_events (
    event_id TEXT PRIMARY KEY,
    device_id TEXT NOT NULL,
    client_sequence INTEGER NOT NULL,
    card_id TEXT NOT NULL,
    payload TEXT NOT NULL,
    payload_hash TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('accepted', 'processing', 'applied', 'synced_upstream', 'conflict', 'rejected')),
    reason TEXT,
    accepted_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    processed_revision INTEGER,
    synced_at_ms INTEGER
);
CREATE INDEX IF NOT EXISTS review_events_process
    ON review_events(device_id, client_sequence, status);
CREATE INDEX IF NOT EXISTS review_events_detail
    ON review_events(device_id, status, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS review_events_card
    ON review_events(card_id, processed_revision);

CREATE TABLE IF NOT EXISTS device_cursors (
    device_id TEXT PRIMARY KEY,
    next_sequence INTEGER NOT NULL CHECK (next_sequence >= 1)
);

CREATE TABLE IF NOT EXISTS event_attempts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    event_id TEXT NOT NULL,
    reason TEXT NOT NULL,
    payload_hash TEXT NOT NULL,
    created_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS event_attempts_detail
    ON event_attempts(device_id, created_at_ms DESC);
