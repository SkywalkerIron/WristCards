CREATE TABLE IF NOT EXISTS profiles (
    revision INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL,
    changed_at INTEGER NOT NULL,
    preferences TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS sync_log (
    revision INTEGER PRIMARY KEY AUTOINCREMENT,
    entry_id TEXT UNIQUE NOT NULL,
    device_id TEXT NOT NULL,
    happened_at INTEGER NOT NULL,
    kind TEXT NOT NULL,
    details TEXT NOT NULL,
    profile_revision INTEGER NOT NULL,
    feed_revision INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sync_time ON sync_log(happened_at);
CREATE INDEX IF NOT EXISTS review_day ON review_events(json_extract(payload,'$.reviewed_at'));
