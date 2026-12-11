---
name: websearch
description: Search the web with the search provider whose key the session has (Serper, Brave, or a SearXNG instance). Takes one query and returns titles, URLs and snippets; read a result with web-read.
---

# Web Search

`(web-search query)` searches the web with the provider whose key the
session's environment or auth.json holds: Serper (`SERPER_API_KEY`), Brave
(`BRAVE_API_KEY`) or a SearXNG instance (`SEARXNG_ENDPOINT`).

## Setup

A provider's key is needed. If web search reports a missing key, tell the
user which provider to get a key from (for example Serper:
https://serper.dev) and to store it with Prime Agent (`/mcp`, its web search
row); don't ask them to edit environment variables by hand.

## Usage

```janet
(def found (web-search "latest Prime Agent release"))
(each r found (print (r :title) " " (r :url)))

# At most :count results (1-50, default 10).
(web-search "janet ev/thread marshal" :count 5)

# Read a result as markdown: {:title :text :outline :links ...}.
(print ((web-read ((first found) :url)) :text))
```

Each result is `{:title :url :snippet}`. `web-read` narrows a long page with
`:section` (a heading's anchor) and `:max-chars`; `web-crawl` follows links
breadth first. `(api-help "web-read")` prints the full reference.
