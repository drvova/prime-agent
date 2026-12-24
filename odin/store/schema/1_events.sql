-- The event log. `sessions` and `entries` are an earlier form of the transcripts:
-- nothing reads or writes them.
CREATE TABLE events (
    seq        INTEGER PRIMARY KEY AUTOINCREMENT,
    id         TEXT NOT NULL UNIQUE,
    ts         INTEGER NOT NULL,
    topic      TEXT NOT NULL,
    source     TEXT NOT NULL,
    session    TEXT,
    trust      TEXT NOT NULL,
    cause      TEXT,
    reply      TEXT,
    payload    TEXT NOT NULL,
    expires_at INTEGER
);
CREATE INDEX events_topic ON events (topic, seq);
CREATE INDEX events_session ON events (session, seq);
CREATE INDEX events_expiry ON events (expires_at) WHERE expires_at IS NOT NULL;

CREATE TABLE sessions (
    id               TEXT PRIMARY KEY,
    cwd              TEXT,
    created          TEXT,
    updated          INTEGER NOT NULL,
    trailing_newline INTEGER NOT NULL,
    imported_from    TEXT,
    source_sha256    TEXT
);
CREATE UNIQUE INDEX sessions_imported_from ON sessions (imported_from)
    WHERE imported_from IS NOT NULL;

CREATE TABLE entries (
    session   TEXT NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
    seq       INTEGER NOT NULL,
    entry_id  TEXT,
    parent_id TEXT,
    kind      TEXT,
    line      TEXT NOT NULL,
    PRIMARY KEY (session, seq)
) WITHOUT ROWID;
CREATE INDEX entries_entry_id ON entries (session, entry_id) WHERE entry_id IS NOT NULL;
