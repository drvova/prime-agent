# The reuse ledger (ported from pa-core reuse's tests): what each entry's
# creating, offering and using sessions did, and the harness calls that
# record them.
(use ./harness)
(import ../src/log :as log)
(import ../src/reuse :as reuse)
(import ../src/continual :as continual)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-reuse-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (log/open (string tmp "/s" (++ n) ".wal")))

(def key "skill/deploy-notes")

(deftest concurrent-sessions-recording-at-once-lose-nothing
  (def st (fresh))
  (reuse/record st :created [key] "session-a" "/project")
  (def done (ev/chan 2))
  (each session ["session-b" "session-c"]
    (ev/spawn
      (repeat 50
        (reuse/record st :offered [key] session "/project")
        (reuse/record st :used [key] session "/project"))
      (ev/give done session)))
  (ev/take done)
  (ev/take done)
  (def r (reuse/record-of st key))
  (is= [2 2 100 100 2 @[["session-b" true 50] ["session-c" true 50]]]
       [(r :offeredSessions) (r :offeredElsewhere) (r :uses) (r :usesElsewhere) (r :usedElsewhere)
        (sorted (map |[($ :session) ($ :offered) ($ :uses)] (r :recent)))]))

(deftest an-entry-only-its-creator-used-turns-unused-after-later-sessions-pass-it-by
  (def st (fresh))
  (def k "harness/memory/dev_port")
  (reuse/record st :created [k] "session-a" "/project")
  (reuse/record st :offered [k] "session-a" "/project")
  (reuse/record st :used [k] "session-a" "/project")
  (def standings @[(reuse/standing (reuse/record-of st k))])
  (each session ["session-b" "session-c" "session-d"]
    (reuse/record st :offered [k] session "/elsewhere")
    (array/push standings (reuse/standing (reuse/record-of st k))))
  (is= @["new" "new" "new" "unused"] standings))

(deftest a-second-session-using-it-twice-makes-it-used-once-then-reused
  (def st (fresh))
  (reuse/record st :offered [key] "first" "/p" "2026-01-01T00:00:00.000Z")
  (def r1 (reuse/record-of st key))
  (reuse/record st :used [key] "second" "/p")
  (reuse/record st :used [key] "second" "/p")
  (def r2 (reuse/record-of st key))
  (reuse/record st :used [key] "third" "/q")
  (is= [{:session "first" :project (reuse/project-id "/p") :at "2026-01-01T00:00:00.000Z" :observed "first-seen"}
        "used-once" 2 "reused"]
       [(r1 :created) (reuse/standing r2) (r2 :usesElsewhere) (reuse/standing (reuse/record-of st key))]))

(deftest keys-parse-to-their-parts
  (is= @[[:skill "a"] [:harness "memory" "x/y"] nil nil nil nil]
       (map reuse/parse-key ["skill/a" "harness/memory/x/y" "skill/" "harness/bogus/x" "harness/memory/" "other"])))

(deftest the-ledger-is-bounded-in-entries-and-recent-sessions
  (def st (fresh))
  (def stamp |(string/format "2026-01-01T00:%02d:%02d.000Z" (div $ 60) (mod $ 60)))
  (for i 0 (inc reuse/max-entries)
    (reuse/record st :offered [(string "skill/s" i)] "s" "/p" (stamp i)))
  (def table (reuse/entries st))
  (each i (range 0 (+ 2 reuse/max-recent-sessions))
    (reuse/record st :offered ["skill/s5"] (string "x" i) "/p" (stamp (+ 1000 i))))
  (is= [reuse/max-entries nil reuse/max-recent-sessions "x2"]
       [(length table) (table "skill/s0") (length ((reuse/record-of st "skill/s5") :recent))
        (get-in (reuse/record-of st "skill/s5") [:recent 0 :session])]))

(deftest a-rust-ledger-file-is-imported-once
  (def st (fresh))
  (def path (string tmp "/ledger.json"))
  (spit path (json/encode-string
               {:schema 1 :entries {"skill/a" {:created {:session "s" :project "p" :at "2026-01-01T00:00:00.000Z" :observed "created"}
                                               :offeredSessions 1 :offeredElsewhere 0 :uses 0 :usesElsewhere 0
                                               :usedElsewhere 0 :recent [{:session "s" :project "p" :offered true :uses 0 :lastAt "2026-01-01T00:00:00.000Z"}]}}}))
  (def first-import (reuse/import-file st path))
  (reuse/record st :used ["skill/a"] "t" "/p")
  (is= [1 0 "used-once"] [first-import (reuse/import-file st path) (reuse/standing (reuse/record-of st "skill/a"))]))

(deftest agent-dbs-partition-wins-over-the-file-a-session-open-read-first
  # A session's open can read the stale ledger file before the boot imports
  # agent.db's `reuse:` partition; the partition is the newer, and once it
  # is in, nothing replaces it.
  (def st (fresh))
  (def path (string tmp "/stale-ledger.json"))
  (defn ledger [key] {:schema 1 :entries {key {:offeredSessions 1 :offeredElsewhere 0 :uses 0 :usesElsewhere 0
                                               :usedElsewhere 0 :recent []}}})
  (spit path (json/encode-string (ledger "skill/stale")))
  (reuse/import-file st path)
  (is= [1 0] [(reuse/import-ledger st (ledger "skill/newer") :over-file true)
              (reuse/import-ledger st (ledger "skill/later") :over-file true)])
  (is= @[false true false] (map |(truthy? (reuse/record-of st $)) ["skill/stale" "skill/newer" "skill/later"])))

(deftest the-harness-calls-record-creation-use-and-forgetting
  (def st (fresh))
  (defn note-of [session] (fn [event keys] (if (= event :forget) (reuse/forget st keys) (reuse/record st event keys session "/p"))))
  (continual/handle st "harness.put" {:kind "memory" :name "port" :text "dev port 8080" :global true} (note-of "a") "a")
  (continual/handle st "harness.query" {:kind "memory" :global true} (note-of "b") "b")
  (continual/handle st "harness.get" {:kind "memory" :name "port" :global true} (note-of "b") "b")
  (def rows (continual/handle st "harness.query" {:view "reuse"} (note-of "b") "b"))
  (def k "harness/memory/port")
  (def before (reuse/record-of st k))
  (continual/handle st "harness.delete" {:kind "memory" :name "port" :global true} (note-of "a") "a")
  (is= [@[{:key k :kind "memory" :name "port" :standing "used-once" :creator_known true :created_here false
           :offered_sessions 0 :used_sessions 1 :uses 2 :own_uses 0 :prompt_bytes 13 :prompt_tokens 4}]
        2 nil]
       [(map |(table/to-struct (put (put (merge $) :created_at nil) :last_used_at nil)) rows)
        (before :uses) (reuse/record-of st k)]))

(report)
