# Prompt-cache prefix breaks on a session's model requests (pa-core
# session_engine/cache_prefix). A provider's prompt cache reuses a request's
# leading bytes only while they are byte-identical to what was sent before;
# a request that changes anything inside the previous request's prefix
# re-sends everything from that point as uncached input.
#
# A request is its ordered units (the system prompt, then each message of
# its view), each a fingerprint and a serialized size; `broken-bytes` says
# how much of the previous request the next one did not keep. The run's
# metrics count those requests (`cache_prefix_break_count` on `agent run
# completed`); compaction is one of them by design, and nothing else in an
# append-only session is. Pure CPU over the view the turn built: it never
# waits.

(defn- unit [text] [(hash text) (length text)])

(defn units
  "Request `system` prompt and `messages` (the request's view) as their ordered units."
  [system messages]
  [(unit (string (or system ""))) ;(map |(unit (string/format "%j" $)) messages)])

(defn broken-bytes
  ```The serialized bytes of `previous` (units) that `next` does not repeat
  as its own prefix: nil when `next` keeps all of `previous` (it only
  appends, or repeats it) or is itself a prefix of it (a retried or forked
  request), else the size of the units from the first changed one to
  `previous`'s end.```
  [previous next]
  (def n (min (length previous) (length next)))
  (var shared 0)
  (while (and (< shared n) (= (previous shared) (next shared))) (++ shared))
  (when (< shared n)
    (sum (map |($ 1) (slice previous shared)))))
