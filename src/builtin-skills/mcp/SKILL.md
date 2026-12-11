---
name: mcp
description: Use external MCP services generically from the Janet kernel - search the supported-service catalog, inspect the user's connections, discover live tool schemas, and call tools on any connection (Notion, Linear, Slack, and the rest of the catalog) without per-service packages.
---

# MCP Services

Every external service reachable over MCP uses the same three kernel
functions: `mcp-list` (by `:kind`), `mcp-call` and `mcp-reload` (which logs
in with `:login true`). Each configured server's tools are also kernel
functions, `(server/tool :argument value)`. `(api-help "mcp-list")` prints
the reference.

## Inventory: what can I use?

```janet
# The supported catalog, one bounded page; more pages while :nextCursor is a string.
(def page (mcp-list :kind "catalog" :connection-status "not_connected" :limit 50))
(def found (mcp-list :kind "catalog" :search "notion"))
# The user's configured servers; :connectionId is the server name everywhere below.
(def connections (mcp-list :kind "connections"))
```

A catalog card carries `:connectionStatus` (`connected`, `not_connected`,
`setup_required`, `disabled`), `:connectable`, `:connectionIds` (the server
names to call when connected), and may carry `:setupHint` (why it is not
connectable yet) and `:unverified` (an entry not vetted). A `setup_required`
service needs an API key or an install first: say so honestly instead of
promising one-click.

## Recommend, never connect

If a task would benefit from an unconnected service, name the real catalog
entry ("Connecting Notion would let me search your workspace directly") and
tell the user to run `/mcp login <service>`. Catalog lookups never install
anything, open a browser or use credentials. When a server needs the user to
sign in, `(mcp-reload "server" :login true)` starts their login and waits.

## Discover, then call

```janet
(mcp-list "notion" :search "search workspace documents")
(def tool (mcp-list "notion" :tool "notion-search"))   # {:name :description :inputSchema}
(mcp-list "notion")                                    # every tool with its schema
(mcp-call "notion" "notion-search" {:query "roadmap"})
(notion/notion-search :query "roadmap")                # the same, as a function
```

- Read the `:inputSchema` before calling: don't assume tool names or
  arguments. An argument a closed schema does not list is refused before
  anything is sent.
- `mcp-list` returns the complete inventory or raises, never a partial list.
- `(mcp-list :search query)` without a server searches at most 8 configured
  servers and reports `:searched`, `:unavailable` and `:truncated`.
- Prefer narrow searches over paging the whole catalog or printing every
  schema.
- A server mounted or changed later is announced by an `[mcp]` line in a
  cell's output; the line names its functions.

## Large or integrity-critical payloads

Arguments go from the kernel straight to the server and never pass through
model output; results enter context only if you print them. For bulk writes
or data that must stay exact, keep the payload in code:

```janet
# /tmp/updates.json was written by a program, never typed by the model.
(def args (json/decode (fs-read "/tmp/updates.json")))
(def result (mcp-call "sheets" "update_spreadsheet" args))
(fs-write "/tmp/updates.result.json" (json/encode result))
(print (length (args :requests)))
```

- Build or load arguments with code (a file a script wrote, a loop). Never
  paste a payload into a cell or ask the model to retype one.
- Write results to a file and check them (counts, a readback compared field
  by field). Print the summary, not the payload.
- Each call
  times out after 60 s by default (`callTimeoutMs` in the server's
`mcpServers` entry raises it).

## Errors

Every failure raises an error naming the function; catch one with
`(try ... ([err] err))` to read it.

- A tool excluded by the user's `enabledTools`/`disabledTools`: don't retry;
  tell the user.
- A tool or server that does not exist: check `mcp-list` again; tools change.
- Credentials not available: ask the user to run `/mcp login <server>`,
  never to set environment variables.
- A call the server flagged as an error: surface the message; don't blindly
  retry a write that may already have happened.

Credentials never appear in inventories, schemas or errors.
