# The agent state besides transcripts a Rust install leaves (pa-core
# `agent_state` tests): agent.db's partitions (through a stand-in for the
# sqlite3 program) and the files they have not replaced, imported once, and
# written back out by export-jsonl in the files a Rust build reads.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/agent_db :as agent-db)
(import ../src/agent_state :as agent-state)
(import ../src/session_files :as files)
(import ../src/reuse :as reuse)
(import ../src/cron/store :as cron-store)
(import ../src/refinement :as refinement)
(import ../src/continual :as continual)
(import ./sqlite3_standin :as standin)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-state-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- job [id updated &opt prompt]
  {:id id :status "active" :schedule {:kind "every" :everyMs 60000} :prompt (or prompt "check the build")
   :activeSessionId "s1" :createdAt "2026-09-01T00:00:00.000Z" :updatedAt updated :runCount 2})

(def harness-doc
  {:schema 1 :refinements []
   :entries {:memory {:m1 {:id "m1" :kind "memory" :title "m1" :content "The build needs make janet-native first."
                           :updated_at "2026-10-01T00:00:00.000Z"}}
             :prompt {:p1 {:id "p1" :kind "prompt" :title "p1" :content "Answer briefly." :updated_at "2026-10-01T00:00:00.000Z"}}
             :skill {:s1 {:id "s1" :kind "skill" :title "s1" :content "(define (f) 1)" :updated_at "2026-10-01T00:00:00.000Z"}}
             :subagent {}}})

# A sub-agent's own store, which Rust keeps under its parent's tree.
(def child-event {:id "refine_1" :trigger "Keep the reviewer" :changes ["create subagent:reviewer"]
                  :evidence "asked twice" :outcome "reused" :created_at "2026-10-01T00:00:00.000Z"})
(def child-doc
  {:schema 1 :refinements [child-event]
   :entries {:subagent {:reviewer {:id "reviewer" :kind "subagent" :title "Reviewer" :content "Review a diff for missed tests."
                                   :updated_at "2026-10-01T00:00:00.000Z"}}}})

(def crash-db {:sessionId "s1" :kind "panic" :message "boom" :location "a.rs:1:1" :thread "t" :at "2026-10-01T00:00:10.000Z"
               :failures 1 :reapedPrograms 0})
(def crash-file {:sessionId "s2" :kind "stuck" :message "stuck cell" :location "" :thread "t" :at "2026-10-01T00:00:20.000Z"})

# An event bus as pa-core's store_event_bus_in keeps it (agent_state tests'
# the_event_bus_imports_its_sources_and_subscriptions), with a worker
# subscription the Janet bus cannot run.
(def bus-source {:name "deploys" :description "Finished deploys" :schema {:type "object"} :ownerSessionId "s-owner"
                 :ownerName "owner" :definedAt 1 :publishedCount 3})
(def bus-subscription {:id "sub-1" :source "deploys" :filter {} :prompt "Check the deploy" :deliveryMode "follow_up"
                       :sessionId "s-listener" :cwd "/w" :createdAt 2 :deliveredCount 1})

(def child-harness
  ```Where a Rust build keeps the own harness store of s1's sub-agent c1 (its
  transcript in session-artifacts/s1/sub-<n>/): under its parent's tree.```
  "/session-artifacts/s1/session-artifacts/c1/harness/harness_state.json")

(defn- install
  "An agent dir as a Rust install leaves it once its state moved into agent.db."
  [name]
  (def dir (string tmp "/" name))
  (each d [dir (string dir "/runtime-daemon") (string dir "/harness")] (os/mkdir d))
  (spit (string dir "/agent.db") "SQLite format 3\0")
  # The originals agent.db replaced (left read-only, stale) and a crash log it never held.
  (spit (string dir "/runtime-daemon/session-crashes.jsonl") (string (json/encode {:sessionId "stale"}) "\n"))
  (spit (string dir "/harness/harness_state.json") (json/encode {:schema 1 :entries {:memory {:stale {:content "stale"}}}}))
  (spit (string dir "/session-crashes.jsonl") (string (json/encode crash-file) "\n" `{"sessionId":"torn`))
  (def jobs-path (string dir "/scheduled-jobs.json"))
  (standin/install
    (string dir "/bin")
    [[agent-db/tables-query (standin/json-output ["name"] (map tuple ["crashes" "kv" "partitions" "sources" "subscriptions" "transcripts"]))]
     [agent-db/partitions-query
      (standin/json-output ["scope"] (map tuple [(string "cron:" jobs-path)
                                                 (string "crashes:" dir "/runtime-daemon/session-crashes.jsonl")
                                                 (string "event-bus:" dir "/event-bus.json")
                                                 (string "harness:" dir "/harness/harness_state.json")
                                                 (string "harness:" dir "/session-artifacts/s1/harness/harness_state.json")
                                                 (string "harness:" dir child-harness)
                                                 (string "reuse:" dir "/reuse/ledger.json")
                                                 "runtime-daemon"]))]
     [agent-db/sources-query
      (standin/json-output ["scope" "id" "kind" "spec" "claim"]
                           [[(string "cron:" jobs-path) "job-1" "timer" (json/encode-string (job "job-1" "2026-10-02T00:00:00.000Z" "newer"))
                             (json/encode-string {:id "d1" :jobId "job-1" :claimedAt "2026-10-02T00:00:00.000Z" :scheduledFor "2026-10-02T00:00:00.000Z"})]
                            [(string "cron:" jobs-path) "job-2" "timer" (json/encode-string (job "job-2" "2026-10-02T00:00:00.000Z")) nil]
                            [(string "event-bus:" dir "/event-bus.json") "deploys" "bus" (json/encode-string bus-source) nil]])]
     [agent-db/subscriptions-query
      (standin/json-output ["scope" "id" "source" "spec"]
                           [[(string "event-bus:" dir "/event-bus.json") "sub-1" "deploys" (json/encode-string bus-subscription)]
                            [(string "event-bus:" dir "/event-bus.json") "sub-2" "deploys"
                             (json/encode-string (merge bus-subscription {:id "sub-2" :worker {:brief "triage" :reach "local"}}))]])]
     [agent-db/kv-query
      (standin/json-output ["scope" "key" "value"]
                           [[(string "harness:" dir "/harness/harness_state.json") "document" (json/encode-string harness-doc)]
                            [(string "harness:" dir "/session-artifacts/s1/harness/harness_state.json") "document" (json/encode-string harness-doc)]
                            [(string "harness:" dir child-harness) "document" (json/encode-string child-doc)]
                            [(string "reuse:" dir "/reuse/ledger.json") "document"
                             (json/encode-string {:schema 1 :entries {"harness/memory/m1" {:createdAt "2026-10-01T00:00:00.000Z" :recent []}}})]
                            # The Rust runtime daemon's own partition: a scope with no path.
                            ["runtime-daemon" "sessions" (json/encode-string {"s1" {:path (string dir "/sessions/s1.jsonl")}})]])]
     [agent-db/crashes-query
      (standin/json-output ["scope" "record"] [[(string "crashes:" dir "/runtime-daemon/session-crashes.jsonl") (json/encode-string crash-db)]])]])
  dir)

(deftest the-partitions-and-the-files-they-did-not-replace-come-in-once
  (def dir (install "once"))
  (def st (log/open (string dir "/agent.wal")))
  (def env {"PATH" (string dir "/bin")})
  # The store already holds job-1 as the stale file had it.
  (def cron (cron-store/make-store st))
  (cron-store/import-state cron {:jobs [(job "job-1" "2026-10-01T00:00:00.000Z" "older")]})
  (def scope |(string $0 ":" dir $1))
  (is= {:imported @[(scope "crashes" "/runtime-daemon/session-crashes.jsonl") (scope "cron" "/scheduled-jobs.json")
                    (scope "event-bus" "/event-bus.json")
                    (scope "harness" "/harness/harness_state.json")
                    (scope "harness" "/session-artifacts/s1/harness/harness_state.json") (scope "harness" child-harness)
                    (scope "reuse" "/reuse/ledger.json") "runtime-daemon" (string dir "/session-crashes.jsonl")]
        :kept @[[(scope "event-bus" "/event-bus.json")
                 "not Janet: subscription sub-2: a worker subscription (the Janet bus runs no event workers)"]
                [(string dir "/harness/harness_state.json") "not Janet: harness/skill/s1"]
                [(string dir "/session-artifacts/s1/harness/harness_state.json") "not Janet: harness-local/s1/harness/skill/s1"]]
        :skipped @[] :failed @[] :revive @[]}
       (agent-state/import-all st dir :env env :cron-store cron))
  # A job updated later in the database takes the stale copy's place, claim and all.
  (is= {:jobs [(job "job-1" "2026-10-02T00:00:00.000Z" "newer") (job "job-2" "2026-10-02T00:00:00.000Z")]
        :dispatches [{:id "d1" :jobId "job-1" :claimedAt "2026-10-02T00:00:00.000Z" :scheduledFor "2026-10-02T00:00:00.000Z"}]}
       (cron-store/state cron))
  # Each entry keeps its title.
  (def m1 {:kind "memory" :name "m1" :title "m1" :text "The build needs make janet-native first." :at 1790812800
           :updated_at "2026-10-01T00:00:00.000Z"})
  (def p1 {:kind "prompt" :name "p1" :title "p1" :text "Answer briefly." :at 1790812800 :updated_at "2026-10-01T00:00:00.000Z"})
  (is= @[m1 p1] (map |(log/get-key st $) (sort (log/keys-with-prefix st "harness/"))))
  # A session's own store is that session's.
  (is= @[(table/to-struct (merge m1 {:scope "local"})) (table/to-struct (merge p1 {:scope "local"}))]
       (map |(log/get-key st $) (sort (log/keys-with-prefix st "harness-local/s1/"))))
  # A sub-agent's own store, kept under its parent's, is the sub-agent's.
  (is= @[{:kind "refinement" :name "refine_1" :at 1790812800 :scope "local" :event child-event
          :text "Keep the reviewer (create subagent:reviewer)\nEvidence: asked twice\nExpected outcome: reused"}
         {:kind "subagent" :name "reviewer" :title "Reviewer" :text "Review a diff for missed tests." :at 1790812800
          :updated_at "2026-10-01T00:00:00.000Z" :scope "local"}]
       (map |(log/get-key st $) (sort (log/keys-with-prefix st "harness-local/c1/"))))
  (is= "2026-10-01T00:00:00.000Z" ((reuse/record-of st "harness/memory/m1") :createdAt))
  # The database's crash records, then the file's (its torn last line left out).
  (is= @[(merge crash-db {:session "s1" :error "boom" :at 1790812810})
        (merge crash-file {:session "s2" :error "stuck cell" :at 1790812820})]
       (map |(merge $) (log/read-stream st "crashes")))
  # The event bus's source and subscription are the Janet registry's.
  (is= [{:name "deploys" :description "Finished deploys" :schema {:type "object"} :owner "s-owner" :defined-at 1
         :published-count 3}
        {:id "sub-1" :source "deploys" :prompt "Check the deploy" :delivery-mode "follow_up" :session "s-listener"
         :created-at 2 :delivered-count 1}]
       [(log/get-key st "events/source/deploys") (log/get-key st "events/sub/sub-1")])
  (is= nil (log/get-key st "events/sub/sub-2"))
  # Once: everything is marked.
  (def again (agent-state/import-all st dir :env env :cron-store cron))
  (is= [@[] @[] @[]] [(again :imported) (again :kept) (again :failed)])
  (is= 9 (length (again :skipped)))
  (log/close st))

(defn- transcript-text
  "A Rust v3 transcript of session `id`: its header (with `header`'s fields) and `rows`."
  [id header & rows]
  (string/join (map |(string (json/encode $) "\n")
                    [(merge {:type "session" :version 3 :id id :timestamp "2026-10-01T00:00:00.000Z" :cwd tmp} header)
                     ;rows])))

(defn- rust-entry [id content version]
  {:id id :kind "memory" :title "Port" :content content :path "general" :reference {} :arguments {} :metadata {}
   :source "refine" :created_at "2026-10-01T00:00:00.000Z" :updated_at "2026-10-01T00:00:00.000Z" :version version})

(deftest an-imported-rust-pass-rolls-back-where-rust-can-roll-it-back
  # A Rust pass's result (pa-core RefinementResult) is kept where Rust's
  # rollback reads it: a cross-session pass's in harness/refinement_history.jsonl,
  # a session's own pass's in that session's transcript (a
  # prime-agent.refinement row). The store's event carries no edits.
  (def dir (install "rollback"))
  (def st (log/open (string dir "/agent.wal")))
  (def global-pass {:id "refine_20261001000000000" :summary "Keep the port" :rationale "said so" :expectedOutcome "recall"
                    :harnessStatePath (string dir "/harness/harness_state.json") :scope "global"
                    :appliedEdits [{:action "update" :kind "memory" :id "m1" :title "Port" :content "The build needs make janet-native first."
                                    :applied true :before (rust-entry "m1" "make first" 1)
                                    :after (rust-entry "m1" "The build needs make janet-native first." 2)}]})
  (def local-pass {:id "refine_20261001000000100" :summary "Note the port" :rationale "said so" :expectedOutcome "recall"
                   :harnessStatePath (string dir "/session-artifacts/s1/harness/harness_state.json")
                   :appliedEdits [{:action "create" :kind "prompt" :id "p1" :title "Port" :content "Answer briefly."
                                   :applied true :after (merge (rust-entry "p1" "Answer briefly." 1) {:kind "prompt" :scope "local"})}]})
  (spit (string dir "/harness/refinement_history.jsonl") (string (json/encode global-pass) "\n" `{"id":"torn` "\n"))
  (files/import-transcript st (string dir "/sessions/s1.jsonl")
                           (transcript-text "s1" {}
                                            {:type "custom" :customType "prime-agent.refinement" :data local-pass :id "a1"
                                             :parentId nil :timestamp "2026-10-01T00:00:00.000Z"}))
  (agent-state/import-all st dir :env {"PATH" (string dir "/bin")})
  (def model {:context 200000 :max-output 4096})
  # The cross-session pass: m1's content as it was before it.
  (refinement/run st [] model nil :rollback (global-pass :id))
  (is= ["make first" "global"] [((log/get-key st "harness/memory/m1") :text)
                                ((last (refinement/history st)) :scope)])
  # The session's own pass: the entry it created is gone from its store only.
  (def local (continual/local-prefix "s1"))
  (refinement/run st [] model nil :rollback (local-pass :id) :local local)
  (is= [nil "Answer briefly."] [(log/get-key st (string local "harness/prompt/p1")) ((log/get-key st "harness/prompt/p1") :text)])
  (log/close st))

(deftest export-jsonl-writes-the-state-as-the-files-a-rust-build-reads
  (def dir (install "export"))
  (def st (log/open (string dir "/agent.wal")))
  # c1 is s1's sub-agent, its transcript in s1's artifact dir as Rust keeps
  # it, imported with no spawn ledger row: its store goes back under s1's tree.
  (files/import-transcript st (string dir "/session-artifacts/s1/sub-1/c1.jsonl")
                           (transcript-text "c1" {:parentSession (string dir "/sessions/s1.jsonl")}))
  (agent-state/import-all st dir :env {"PATH" (string dir "/bin")})
  # A pass of the Janet build's own, in the cross-session store.
  (def pass (refinement/apply-proposal st "harness/" {:summary "Keep the port" :rationale "said so" :expectedOutcome "recall"
                                                       :edits [{:action "create" :kind "memory" :id "port" :title "Port" :content "8080"}
                                                               {:action "delete" :kind "memory" :id "missing"}]}
                                       "refine_2"))
  (def out (string tmp "/export-out"))
  (def report (files/export-jsonl st out :base dir))
  (is= @[(string out "/session-artifacts/s1/sub-1/c1.jsonl")
         (string out "/scheduled-jobs.json") (string out "/reuse/ledger.json") (string out "/harness/harness_state.json")
         (string out child-harness) (string out "/session-artifacts/s1/harness/harness_state.json")
         (string out "/runtime-daemon/session-crashes.jsonl")]
       (report :written))
  (is= (json/decode (json/encode {:jobs [(job "job-1" "2026-10-02T00:00:00.000Z" "newer") (job "job-2" "2026-10-02T00:00:00.000Z")]
                                  :dispatches [{:id "d1" :jobId "job-1" :claimedAt "2026-10-02T00:00:00.000Z"
                                                :scheduledFor "2026-10-02T00:00:00.000Z"}]}))
       (json/decode (slurp (string out "/scheduled-jobs.json"))))
  (is= {:id "m1" :kind "memory" :title "m1" :content "The build needs make janet-native first." :path ""
        :reference {} :arguments {} :metadata {} :source "janet"
        :created_at "2026-10-01T00:00:00.000Z" :updated_at "2026-10-01T00:00:00.000Z" :version 1}
       (get-in (json/decode (slurp (string out "/harness/harness_state.json"))) [:entries :memory :m1]))
  # A pass is the Rust store's refinement event.
  (is= [{:id "refine_2" :trigger "Keep the port" :changes ["create memory:port"] :evidence "said so" :outcome "recall"
         :created_at (pass :created_at)}]
       ((json/decode (slurp (string out "/harness/harness_state.json"))) :refinements))
  # The sub-agent's refinement event goes back as it came.
  (is= [child-event]
       ((json/decode (slurp (string out "/session-artifacts/s1/session-artifacts/c1/harness/harness_state.json"))) :refinements))
  # The crash records as a Rust build's crash log keeps them, one per line.
  (is= @[crash-db crash-file]
       (map json/decode (string/split "\n" (string/trimr (slurp (string out "/runtime-daemon/session-crashes.jsonl"))))))
  (log/close st))

(os/execute ["rm" "-rf" tmp] :p)
(report)
