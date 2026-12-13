# The /usage page (src/usage_report.janet), ported from
# crates/pa-core/src/usage_report/tests.rs: the spend history over saved
# transcripts and the plan quota cards.
(use ./harness)
(import ../src/ai/admission :as admission)
(import ../src/usage_report :as usage-report)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/std/json :as json)
(import ../src/std/http :as http)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-usage-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(def day-ms 86400000)

(defn local-noon
  "Local noon of the day holding `base`: the fixture rows sit hours from it, never across a local midnight."
  [base]
  (def d (os/date (math/floor (/ base 1000)) true))
  (- base (* (- (d :hours) 12) 3600000) (* (d :minutes) 60000) (* (d :seconds) 1000)))

(defn plain
  "`x` as structs and tuples all the way down, to compare whole."
  [x]
  (cond
    (dictionary? x) (table/to-struct (tabseq [[k v] :pairs x] k (plain v)))
    (indexed? x) (tuple/slice (map plain x))
    x))

(defn assistant [id at-ms model input output cost &opt billing provider]
  {:type "message" :id id :timestamp (transcript/iso-time at-ms)
   :message {:role "assistant" :provider (or provider "anthropic") :model model :stopReason "stop" :timestamp at-ms
             :usage {:input input :output output :cacheRead 0 :cacheWrite 0 :totalTokens (+ input output)
                     :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0 :total cost}
                     :billing billing}}})

(defn store-with
  "A store holding a saved session per element of `sessions` (each a list of rows or raw lines)."
  [dir sessions]
  (def store (log/open (string dir "/agent.wal")))
  (each rows sessions
    (def id ((session/create store :cwd "/home/dev/project") :id))
    (each r rows (session/append-line store id (if (string? r) (string r "\n") (transcript/line r)))))
  store)

(defn totals [input output cost requests]
  # The fixture rows carry no billing mode: every call reads unclassified.
  {:inputTokens input :outputTokens output :cacheReadTokens 0 :cacheWriteTokens 0 :cost cost :requests requests
   :billing {:payAsYouGo {:calls 0 :cost 0} :plan {:calls 0 :cost 0} :flatRate {:calls 0 :cost 0}
             :free {:calls 0 :cost 0} :unknown {:calls 0 :cost 0} :unclassified {:calls requests :cost cost}}})

(def none (totals 0 0 0 0))

(deftest the-spend-history-aggregates-days-spans-models-and-rate-limits
  # Today, ten days back and forty days back land in their spans; a rewritten
  # assistant row counts once at its last write; a child attribution adds
  # nothing (the child's own transcript bills it); a compaction's call bills;
  # a 429 shows its reset; a torn line is skipped.
  (def noon (local-noon 1795003200000))
  (def now (+ noon 3600000))
  (def parent
    [(assistant "a1" (- noon (* 2 3600000)) "claude-opus" 100 10 0.25)
     (assistant "a1" (- noon (* 2 3600000)) "claude-opus" 120 12 0.5)
     {:type "child_usage_attributed" :id "c1" :targetId "a1" :timestamp (transcript/iso-time (- noon 3600000))
      :childUsage {:input 999 :output 999 :cost {:total 9}} :aggregateUsage {:input 1119 :output 1011 :cost {:total 9.5}}}
     {:type "compaction" :id "k1" :summary "..." :firstKeptEntryId "a1"
      :timestamp (transcript/iso-time (- noon (* 10 day-ms))) :provider "anthropic" :modelId "claude-haiku"
      :usage {:input 50 :output 5 :cost {:total 0.125}}}
     (assistant "a2" (- noon (* 40 day-ms)) "claude-opus" 1000 100 2)
     {:type "message" :id "e1" :timestamp (transcript/iso-time (- noon 3600000))
      :message {:role "assistant" :provider "openai-codex" :model "gpt-5" :stopReason "error" :timestamp (- noon 3600000)
                :diagnostics [{:type "provider_stream_failure" :details {:status 429 :retryAfterMs 5400000}}]
                :usage {:input 0 :output 0 :cost {:total 0}}}}
     "{torn tail"])
  (def child [(assistant "b1" (- noon 3600000) "claude-sonnet" 999 999 9)])
  (def store (store-with (fresh-dir "spans") [parent child]))
  (def today (totals (+ 120 999) (+ 12 999) 9.5 2))
  (is= (plain {:today today
        :last7Days today
        :last30Days (totals (+ 120 999 50) (+ 12 999 5) 9.625 3)
        :allTime (totals (+ 120 999 50 1000) (+ 12 999 5 100) 11.625 4)
        :daily (seq [back :down-to [29 0]]
                 {:date (usage-report/date-key (- noon (* back day-ms)))
                  :totals (case back 0 today 10 (totals 50 5 0.125 1) none)})
        :models [{:provider "anthropic" :model "claude-sonnet" :today (totals 999 999 9 1) :last7Days (totals 999 999 9 1)
                  :last30Days (totals 999 999 9 1) :allTime (totals 999 999 9 1)}
                 {:provider "anthropic" :model "claude-opus" :today (totals 120 12 0.5 1) :last7Days (totals 120 12 0.5 1)
                  :last30Days (totals 120 12 0.5 1) :allTime (totals 1120 112 2.5 2)}
                 {:provider "anthropic" :model "claude-haiku" :today none :last7Days none
                  :last30Days (totals 50 5 0.125 1) :allTime (totals 50 5 0.125 1)}]
        :rateLimits [{:provider "openai-codex" :observedAtMs (- noon 3600000) :resetsAtMs (+ (- noon 3600000) 5400000)}]
        :sessions 2})
       (plain (usage-report/spend-history store now))))

(deftest the-spend-history-splits-spend-by-billing-mode-and-folds-only-what-grew
  # Each call's mode lands in its span's split and a model row carries its
  # latest call's mode; a transcript that grew is folded again.
  (def noon (local-noon 1795003200000))
  (defn row [id provider model cost billing] (assistant id noon model 10 1 cost billing provider))
  (def store (store-with (fresh-dir "modes")
                         [[(row "p1" "anthropic" "claude-opus" 1.5 {:mode "plan" :providerQuota true})
                           (row "g1" "openrouter" "glm" 0.25 {:mode "pay_as_you_go" :source "provider_reported"})
                           (row "f1" "ollama" "qwen" 0 {:mode "free"})]]))
  (defn split [history] (get-in history [:allTime :billing]))
  (def first-read (usage-report/spend-history store (+ noon 3600000)))
  (is= {:payAsYouGo {:calls 1 :cost 0.25} :plan {:calls 1 :cost 1.5} :flatRate {:calls 0 :cost 0}
        :free {:calls 1 :cost 0} :unknown {:calls 0 :cost 0} :unclassified {:calls 0 :cost 0}}
       (plain (split first-read)))
  (is= [["anthropic" "claude-opus" {:mode "plan" :providerQuota true}]
        ["openrouter" "glm" {:mode "pay_as_you_go" :source "provider_reported"}]
        ["ollama" "qwen" {:mode "free"}]]
       (plain (map |[($ :provider) ($ :model) ($ :mode)] (first-read :models))))
  (def id ((first (session/list-sessions store)) :id))
  (session/append-line store id (transcript/line (row "p2" "anthropic" "claude-opus" 0.5 {:mode "plan" :providerQuota true})))
  (is= {:calls 2 :cost 2} (plain (get-in (usage-report/spend-history store (+ noon 3600000)) [:allTime :billing :plan]))))

(defn quota-server
  ```A loopback server for every provider's usage route: Anthropic's never
  answers; Synthetic's and Copilot's answer their recorded shapes. Returns
  [server base requests].```
  []
  (def seen @[])
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (array/push seen (req :target))
                  (if (string/has-prefix? "/api/oauth/usage" (req :target))
                    (do (ev/sleep 3600) {:status 500 :body ""})
                    {:status 200 :headers {"content-type" "application/json"}
                     :body (if (string/has-prefix? "/v2/quotas" (req :target))
                             `{"subscription":{"limit":135,"requests":135,"renewsAt":"2026-12-01T00:00:00Z"}}`
                             `{"copilot_plan":"business","quota_reset_date":"2026-12-01","quota_snapshots":{"premium_interactions":{"entitlement":300,"remaining":0,"unlimited":false}}}`)}))))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1)) seen])

(defn write-auth [dir]
  (spit (string dir "/auth.json")
        (json/encode {"anthropic" {"type" "oauth" "access" "oat" "refresh" "r" "expires" 9999999999999}
                      "github-copilot" {"type" "oauth" "access" "copilot-api" "refresh" "gho_x" "expires" 9999999999999}
                      "prime-inference" {"type" "api_key" "key" "pi-key"}
                      # A plan sold on an API key reads its usage with the key.
                      "synthetic" {"type" "api_key" "key" "syn-key"}
                      # A token-exchange sign-in has no usage endpoint: no card, no request.
                      "openai-codex" {"type" "token_exchange" "refresh" "rt" "access" "at"}})))

(def now-ms 1795003200000)
(def copilot-card {:provider "github-copilot" :plan "business" :source "provider" :fetchedAtMs now-ms
                   :state {:kind "windows" :windows [{:label "Premium requests" :used 300 :limit 300 :unit :requests
                                                      :resets-at-ms 1796083200000}]}})
(def synthetic-card {:provider "synthetic" :source "provider" :fetchedAtMs now-ms
                     :state {:kind "windows" :windows [{:label "Subscription" :used 135 :limit 135 :unit :requests
                                                        :resets-at-ms 1796083200000}]}})

(deftest a-hung-provider-fails-its-own-card-within-the-bound
  (def dir (fresh-dir "quotas"))
  (write-auth dir)
  (def [server base seen] (quota-server))
  (defer (:close server)
    (def scope (types/make-scope :cwd dir :env {"PRIME_AGENT_QUOTA_BASE_URL" base}))
    (def started (os/clock :monotonic))
    (def report (usage-report/quota-report dir scope now-ms :timeout 0.3))
    (is (< (- (os/clock :monotonic) started) 3))
    (is= {:providers [{:provider "anthropic" :source "provider" :fetchedAtMs now-ms
                       :state {:kind "failed" :error "the usage endpoint did not answer in time"}}
                      copilot-card synthetic-card]}
         (plain report))
    # Within the cache time the good cards serve from the cache and the
    # failed one is retried; the page's refresh key fetches every card.
    (array/clear seen)
    (usage-report/quota-report dir scope (+ now-ms 60000) :timeout 0.3)
    (is= @["/api/oauth/usage"] seen)
    (array/clear seen)
    (usage-report/quota-report dir scope (+ now-ms 60000) :timeout 0.3 :refresh true)
    (is= 3 (length seen))))

(deftest a-scope-with-another-key-or-origin-reads-its-own-card
  (def dir (fresh-dir "scoped"))
  (def [server base seen] (quota-server))
  (def [server2 base2 seen2] (quota-server))
  (defer (do (:close server) (:close server2))
    # Synthetic's key from each scope's own environment.
    (defn report [env] (usage-report/quota-report dir (types/make-scope :cwd dir :env env) now-ms :timeout 2))
    (report {"PRIME_AGENT_QUOTA_BASE_URL" base "SYNTHETIC_API_KEY" "syn-a"})
    (report {"PRIME_AGENT_QUOTA_BASE_URL" base "SYNTHETIC_API_KEY" "syn-b"})
    (report {"PRIME_AGENT_QUOTA_BASE_URL" base2 "SYNTHETIC_API_KEY" "syn-a"})
    # The same scope again serves from the cache.
    (report {"PRIME_AGENT_QUOTA_BASE_URL" base "SYNTHETIC_API_KEY" "syn-a"})
    (is= [2 1] [(length seen) (length seen2)])))

(deftest the-daemons-usage-method-answers-both-halves
  (def dir (fresh-dir "daemon"))
  # Only the providers that answer: the method's own bound is the transport's.
  (spit (string dir "/auth.json")
        (json/encode {"github-copilot" {"type" "oauth" "access" "copilot-api" "refresh" "gho_x" "expires" 9999999999999}
                      "synthetic" {"type" "api_key" "key" "syn-key"}}))
  (def [server base seen] (quota-server))
  (defer (:close server)
    (def rt (runtime/make-runtime dir :launch-env {"PRIME_AGENT_QUOTA_BASE_URL" base "DO_NOT_TRACK" "1"}))
    (defer (runtime/shutdown rt)
      (runtime/open-session rt "s1" {:create true :cwd dir :model "faux" :script @[]})
      (def r ((rpc/dispatch rt nil {:id 1 :method "usage" :params {}}) :result))
      (is= 1 (get-in r [:spend :sessions]))
      (is= ["windows" "windows"] (plain (map |(get-in $ [:state :kind]) (get-in r [:quotas :providers]))))
      # The quota half carries this process's request pacing.
      (is= (admission/pacing admission/local-pool) (get-in r [:quotas :pacing])))))

(deftest each-named-credential-gets-its-own-quota-card
  (def dir (fresh-dir "named"))
  (spit (string dir "/auth.json") (json/encode {"synthetic" {"type" "api_key" "key" "syn-default"}}))
  (spit (string dir "/" usage-report/accounts-file)
        (json/encode {"version" 1
                      "providers" {"synthetic" [{"id" "c_work" "label" "work" "addedAt" 0
                                                 "credential" {"type" "api_key" "key" "syn-work"}}]
                                   # An expired named sign-in fails its own card; its refresh is the pinned session's.
                                   "anthropic" [{"id" "c_old" "label" "old" "addedAt" 0
                                                 "credential" {"type" "oauth" "access" "a" "refresh" "r" "expires" 1}}]}}))
  (def [server base seen] (quota-server))
  (defer (:close server)
    (def scope (types/make-scope :cwd dir :env {"PRIME_AGENT_QUOTA_BASE_URL" base}))
    (is= {:providers [{:provider "anthropic" :account "old" :source "provider" :fetchedAtMs now-ms
                       :state {:kind "failed" :error "the stored sign-in has expired; a session pinned to it refreshes it"}}
                      (plain (merge synthetic-card {:account "default"}))
                      (plain (merge synthetic-card {:account "work"}))]}
         (plain (usage-report/quota-report dir scope now-ms :timeout 2)))
    # Each credential's own key reads its own card.
    (is= 2 (length seen))))

(deftest the-day-ledger-counts-every-sessions-spend-today-and-the-live-calls
  (def dir (fresh-dir "ledger"))
  (def now (math/floor (* 1000 (os/clock :realtime))))
  (def store (store-with dir [[(assistant "a1" (- now (* 2 day-ms)) "claude-opus" 10 1 5)
                               (assistant "a2" now "claude-opus" 10 1 3)]]))
  (def ledger (usage-report/day-ledger store))
  # The first read starts the day's scan and answers at once with what it has.
  (is= 0 ((ledger :spent-today)))
  (def deadline (+ (os/clock :monotonic) 10))
  (while (and (not= 3 ((ledger :spent-today))) (< (os/clock :monotonic) deadline)) (ev/sleep 0.01))
  ((ledger :record) 1)
  (is= 4 ((ledger :spent-today)))
  (is= ledger (usage-report/day-ledger store)))

(deftest a-runtime-sessions-per-day-cap-counts-the-agent-dirs-saved-spend
  # Another session of the agent dir billed $3 today: a new session under a
  # $1 per-day cap is refused once the day's scan has landed.
  (def dir (fresh-dir "perday"))
  (spit (string dir "/settings.json") `{"costLimits": {"perDay": 1}}`)
  (def rt (runtime/make-runtime dir :launch-env {"DO_NOT_TRACK" "1"}))
  (defer (runtime/shutdown rt)
    (def other ((session/create (rt :store) :cwd dir) :id))
    (session/append-line (rt :store) other
                         (transcript/line (assistant "a1" (math/floor (* 1000 (os/clock :realtime))) "claude-opus" 10 1 3)))
    (runtime/open-session rt "p1" {:create true :cwd dir :model "faux" :script @[{:text "one"} {:text "two"}]})
    (def ledger ((usage-report/day-ledger (rt :store)) :day))
    # The first read starts the scan; the session's first request is admitted meanwhile.
    (runtime/wait-task rt ((runtime/prompt rt "p1" "first") :id) 10)
    (def deadline (+ (os/clock :monotonic) 10))
    (while (and (not= 3 (ledger :scanned)) (< (os/clock :monotonic) deadline)) (ev/sleep 0.01))
    (def t (runtime/wait-task rt ((runtime/prompt rt "p1" "second") :id) 10))
    (is= "failed" (t :status))
    (is (string/find "Spending limit reached: $3.00 of $1.00 per day (costLimits.perDay)" (string (t :error)))
        (string/format "%j" t))))

(deftest a-sessions-spend-adds-its-subagents-attributed-spend
  (def dir (fresh-dir "subagents"))
  (def store (log/open (string dir "/agent.wal")))
  (defer (log/close store)
    (def id ((session/create store :cwd dir) :id))
    (def child {:input 4 :output 2 :cacheRead 0 :cacheWrite 1 :totalTokens 7 :cost {:total 0.25}})
    (each row [(assistant "a1" 1000 "claude-opus" 10 1 1)
               {:type "child_usage_attributed" :id "c1" :targetId "a1" :childUsage child
                :aggregateUsage {:input 14 :output 3 :cost {:total 1.25}}}
               # The same row appended again counts once.
               {:type "child_usage_attributed" :id "c1" :targetId "a1" :childUsage child
                :aggregateUsage {:input 14 :output 3 :cost {:total 1.25}}}]
      (session/append-line store id (transcript/line row)))
    (def spend (usage-report/session-spend store id))
    (is= [1 1 {:inputTokens 4 :outputTokens 2 :cacheReadTokens 0 :cacheWriteTokens 1 :cost 0.25} 1.25]
         [(spend :requests) (spend :cost) (spend :subagents) (spend :totalCost)])))

(deftest a-cell-reads-its-sessions-spend-and-the-quota-cards
  (def dir (fresh-dir "kernel"))
  (spit (string dir "/auth.json") (json/encode {"synthetic" {"type" "api_key" "key" "syn-key"}}))
  (def [server base seen] (quota-server))
  (defer (:close server)
    (def rt (runtime/make-runtime dir :launch-env {"DO_NOT_TRACK" "1"}))
    (defer (runtime/shutdown rt)
      (def script @[{:text "hi" :usage {:input 5 :output 1}} {:code `(def u (session-info "usage")) [(get-in u [:session :requests]) (get-in u [:quotas :providers 0 :provider])]`}
                    {:text "done"}])
      # The quotas are read under the session's own launch environment, not the daemon's.
      (runtime/open-session rt "k1" {:create true :cwd dir :model "faux" :script script
                                     :env {"PRIME_AGENT_QUOTA_BASE_URL" base "DO_NOT_TRACK" "1"}})
      (runtime/wait-task rt ((runtime/prompt rt "k1" "first") :id) 10)
      (runtime/wait-task rt ((runtime/prompt rt "k1" "second") :id) 10)
      (def row (find |(= ($ :role) :tool) (reverse (get-in rt [:sessions "k1" :session :messages]))))
      # The first reply's scripted usage and the faux estimate of the cell's own request.
      (is= `(2 "synthetic")` (row :text))
      (is= @["/v2/quotas"] seen))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
