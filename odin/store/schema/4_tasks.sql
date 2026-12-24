-- The runtime's task lanes. `seq` is a task's place in insertion order, fixed by
-- its first save; `created` and `updated` are Unix milliseconds of its first and
-- last save.
CREATE TABLE tasks (
    seq      INTEGER PRIMARY KEY AUTOINCREMENT,
    id       TEXT NOT NULL UNIQUE,
    session  TEXT NOT NULL,
    priority TEXT NOT NULL,
    state    TEXT NOT NULL,
    trigger  TEXT NOT NULL,
    prompt   TEXT NOT NULL,
    trust    TEXT NOT NULL,
    attempts INTEGER NOT NULL,
    error    TEXT,
    created  INTEGER NOT NULL,
    updated  INTEGER NOT NULL
);
CREATE INDEX tasks_state ON tasks (state, session);
