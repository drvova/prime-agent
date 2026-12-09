# Telemetry (pa-telemetry's client, catalog, sinks, installation id and
# switch tests, ported): the delivery worker's contract, the adjust layer,
# the local mirror and the analytics wire, and the opt-outs.
(use ./harness)
(import ../src/telemetry :as tm)
(import ../src/telemetry/catalog :as catalog)
(import ../src/telemetry/sinks :as sinks)
(import ../src/telemetry/install_id :as install-id)
(import ../src/telemetry/switch :as switch)
(import ../src/telemetry/platform :as platform)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-telemetry-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn wait-until
  "Wait (at most 5 s) until (f) is truthy; its value."
  [f]
  (def deadline (+ (os/clock :monotonic) 5))
  (var v (f))
  (while (and (not v) (< (os/clock :monotonic) deadline))
    (ev/sleep 0.005)
    (set v (f)))
  v)

(defn mock-sink
  "A sink that records each batch; :failing true refuses every batch."
  [&named failing]
  (def batches @[])
  {:name "mock" :batches batches
   :send (fn [id events]
           (if failing
             :dropped
             (do (array/push batches {:install-id id :events events}) :sent)))})

(defn names [sink] (tuple/slice (mapcat (fn [b] (map |($ :name) (b :events))) (sink :batches))))
(defn events [sink] (mapcat |($ :events) (sink :batches)))
(defn worker-drained? [c] (empty? (c :inbox)))

(deftest a-full-batch-flushes-and-a-partial-one-waits
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "install-1" :batch-size 3 :flush-interval 60))
  (tm/track c "event 0")
  (tm/track c "event 1")
  (is (wait-until |(and (worker-drained? c) (= 2 (length (get-in c [:channels 0 :queue]))))))
  (is= 0 (length (m :batches)))
  (tm/track c "event 2")
  (is (wait-until |(= 3 (length (names m)))))
  (is= ["event 0" "event 1" "event 2"] (names m))
  (tm/shutdown c))

(deftest an-explicit-flush-drains-a-partial-batch
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "install-1" :batch-size 10 :flush-interval 60))
  (tm/track c "solo")
  (is (tm/flush c))
  (is= ["solo"] (names m))
  (is= "install-1" (get-in m [:batches 0 :install-id]))
  (tm/shutdown c))

(deftest the-interval-flushes-without-a-full-batch
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 100 :flush-interval 0.03))
  (tm/track c "timer event")
  (is (wait-until |(= ["timer event"] (names m))))
  (tm/shutdown c))

(deftest shutdown-delivers-then-drops-what-comes-after
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 100 :flush-interval 60))
  (tm/track c "last")
  (tm/shutdown c)
  (is= ["last"] (names m))
  (is (not (tm/track c "after shutdown")))
  (is= 1 (tm/dropped c))
  (is= ["last"] (names m)))

(deftest the-platform-properties-merge-under-the-events-own
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 1 :flush-interval 60
                    :base {"version" "0.1.0" "shared" "base"}))
  (tm/track c "merged" {:shared "event" :extra 1})
  (is (wait-until |(= 1 (length (names m)))))
  (is= {"version" "0.1.0" "shared" "event" "extra" 1} (table/to-struct (get-in (events m) [0 :properties])))
  (tm/shutdown c))

(deftest properties-are-primitives-only
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 1 :flush-interval 60))
  (tm/track c "shapes" {:s "v" :n 42 :b true :f false :null :null :buffer @"text" :list [1] :deep {:a {:b 1}}
                        :map {:daemon_ready 120}})
  (is (wait-until |(= 1 (length (names m)))))
  (is= {"s" "v" "n" 42 "b" true "f" false "null" :null "map" {"daemon_ready" 120}}
       (table/to-struct (get-in (events m) [0 :properties])))
  (tm/shutdown c))

(deftest a-number-with-no-json-form-is-null-and-the-worker-goes-on
  # Regression: a NaN or an infinity once killed the worker as it sized the
  # batch (no JDN or JSON form), silently dropping every later event.
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 1 :flush-interval 60))
  (tm/track c "odd numbers" {:nan math/nan :inf math/inf :map {:neg math/-inf}})
  (tm/track c "after")
  (is (wait-until |(= ["odd numbers" "after"] (names m))))
  (is= {"nan" :null "inf" :null "map" {"neg" :null}} (table/to-struct (get-in (events m) [0 :properties])))
  (tm/shutdown c))

(deftest the-queue-cap-drops-the-oldest-per-sink
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 1000 :flush-interval 60 :queue-capacity 4))
  (for i 0 10 (tm/track c (string "e" i)))
  (is (wait-until |(and (worker-drained? c) (= 6 (tm/dropped c)))))
  (tm/flush c)
  (is= ["e6" "e7" "e8" "e9"] (names m))
  (tm/shutdown c))

(deftest every-sink-gets-every-event
  (def a (mock-sink))
  (def b (mock-sink))
  (def c (tm/client :sinks [a b] :install-id "i" :batch-size 1 :flush-interval 60))
  (tm/track c "fanned")
  (is (wait-until |(and (= ["fanned"] (names a)) (= ["fanned"] (names b)))))
  (tm/shutdown c))

(deftest the-live-switch-drops-while-off-and-resumes-when-on
  (def m (mock-sink))
  (def on @{:v false})
  (def c (tm/client :sinks [m] :install-id "i" :flush-interval 60 :enabled (fn [] (on :v))))
  (tm/track c "while off")
  (is (wait-until |(= 1 (tm/dropped c))))
  (put on :v true)
  (tm/track c "back on")
  (tm/flush c)
  (is= ["back on"] (names m))
  (is= 1 (tm/dropped c))
  (tm/shutdown c))

(deftest a-failing-sink-never-reaches-the-caller-or-its-sibling
  (def healthy (mock-sink))
  (def broken {:name "broken" :send (fn [_ _] (error "sink exploded"))})
  (def c (tm/client :sinks [broken healthy] :install-id "i" :batch-size 1 :flush-interval 60))
  (is (tm/track c "survives"))
  (is (wait-until |(= ["survives"] (names healthy))))
  (tm/shutdown c))

(deftest a-failed-batch-is-retried-after-a-backoff-and-delivered-once
  (def m (mock-sink))
  (var failures 2)
  (def flaky {:name "flaky" :send (fn [id evs] (if (pos? failures) (do (-- failures) :dropped) ((m :send) id evs)))})
  (def c (tm/client :sinks [flaky] :install-id "i" :batch-size 10 :flush-interval 0.01))
  (tm/track c "offline event")
  (is (wait-until |(= ["offline event"] (names m))))
  (is= 0 failures)
  (is= 0 (tm/dropped c))
  (tm/shutdown c)
  (is= ["offline event"] (names m)))

(deftest a-sink-that-always-fails-expires-its-entry-without-duplicating-its-sibling
  (def healthy (mock-sink))
  (def c (tm/client :sinks [(mock-sink :failing true) healthy] :install-id "i" :batch-size 10
                    :flush-interval 0.01 :max-backoff 0.05))
  (tm/track c "survives")
  (is (wait-until |(>= (tm/dropped c) 1)))
  (is= ["survives"] (names healthy))
  (tm/shutdown c))

(deftest the-byte-cap-splits-batches
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 20 :flush-interval 60 :max-batch-bytes 1000))
  (for i 0 3 (tm/track c (string "fat " i) {:padding (string/repeat "x" 600)}))
  (tm/flush c)
  (is= 3 (length (m :batches)))
  (is= ["fat 0" "fat 1" "fat 2"] (names m))
  (tm/shutdown c))

(deftest aged-entries-and-spent-attempts-expire
  (def m (mock-sink))
  (def old (tm/client :sinks [m] :install-id "i" :flush-interval 60 :max-age 0))
  (tm/track old "stale")
  (tm/flush old)
  (is= [] (names m))
  (is= 1 (tm/dropped old))
  (tm/shutdown old)
  (def spent (tm/client :sinks [(mock-sink :failing true)] :install-id "i" :batch-size 1
                        :flush-interval 0.01 :max-attempts 1))
  (tm/track spent "exhausted")
  (is (wait-until |(= 1 (tm/dropped spent))))
  (is (empty? (get-in spent [:channels 0 :queue])))
  (tm/shutdown spent))

(deftest a-flush-sanitizes-events-against-the-catalog
  (def m (mock-sink))
  (def c (tm/client :sinks [m] :install-id "i" :batch-size 1 :flush-interval 60))
  (tm/track c "agent run completed" {:session_id "0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a"
                                     :trigger "spontaneous" :secret_path "/home/user/project"})
  (is (wait-until |(= 1 (length (names m)))))
  (def props (get-in (events m) [0 :properties]))
  (is= "unknown" (props "trigger"))
  (is (nil? (props "secret_path")))
  (tm/shutdown c))

(deftest a-hanging-sink-never-delays-a-caller-and-the-worker-bounds-it
  # Red-first guard: a sink that never returns must not delay `track`, and
  # the worker's own timeout bounds its wait so delivery goes on.
  (def hang {:name "hang" :send (fn [_ _] (ev/sleep 1e9))})
  (def c (tm/client :sinks [hang] :install-id "i" :batch-size 1 :flush-interval 60
                    :queue-capacity 4 :sink-timeout 0.05))
  (def t0 (os/clock :monotonic))
  (for i 0 100 (tm/track c "kernel deprecated alias used" {:alias "x"}))
  (is (< (- (os/clock :monotonic) t0) 0.05) "track waited on the sink")
  (is (> (tm/dropped c) 0))
  (def t1 (os/clock :monotonic))
  (is (tm/flush c 5))
  (is (< (- (os/clock :monotonic) t1) 2) "the worker waited past its sink timeout")
  (def t2 (os/clock :monotonic))
  (tm/shutdown c 0.2)
  (is (< (- (os/clock :monotonic) t2) 1) "shutdown waited on the hanging sink"))

# ------------------------------------------------------------------
# The catalog

(deftest the-catalog-is-the-low-frequency-set
  (is= 2 catalog/schema-version)
  (def all-names (map |($ :name) catalog/catalog))
  (is= 121 (length all-names))
  (is= (length all-names) (length (distinct all-names)))
  (each n ["agent started" "agent run completed" "agent session ended" "agent command used"
           "onboarding completed" "onboarding stage" "agent startup stage" "agent installation stage"
           "session archived" "startup" "daemon event" "model refused" "update completed" "tui exit"]
    (is (catalog/lookup n) n))
  (each n ["agent run started" "agent error" "agent timing" "agent tool summary" "agent feature outcome"
           "agent input stage" "tool executed" "skill used" "mcp connector used"
           "rlm child usage attributed" "kernel bootstrap" "tui scroll used"]
    (is (nil? (catalog/lookup n)) n)))

(deftest every-key-passes-the-backend-pattern
  (def key-ok (peg/compile ~(* (range "az" "AZ") (any (+ (range "az" "AZ" "09") "_")) -1)))
  (def name-ok (peg/compile ~(* (some (+ (range "az") " " "_")) -1)))
  (each r catalog/catalog
    (is (<= (+ (length (r :properties)) (length catalog/base-properties)) 128) (r :name))
    (is (peg/match name-ok (r :name)) (r :name))
    (each [k _] [;(r :properties) ;catalog/base-properties]
      (is (and (<= (length k) 64) (peg/match key-ok k)) (string (r :name) ": " k)))))

(deftest counter-keys-cover-the-fixed-vocabularies
  (is= "feature_goal_completed_count" (catalog/feature-outcome-key "goal" "completed"))
  (is (nil? (catalog/feature-outcome-key "goal" "exploded")))
  (is= "input_queued" (catalog/input-stage-key "queued"))
  (is (nil? (catalog/input-stage-key "nope")))
  (def ended ((catalog/lookup "agent session ended") :by-key))
  (def exit ((catalog/lookup "tui exit") :by-key))
  (each f catalog/feature-names
    (each o catalog/feature-outcomes
      (def k (catalog/feature-outcome-key f o))
      (is (and (ended k) (exit k)) k)))
  (each s catalog/input-stages
    (each suffix ["count" "max_ms"]
      (is (exit (string (catalog/input-stage-key s) "_" suffix))))))

(def uuid "0197d0a0-8f5c-7f2a-b0e3-2d7e0d2b3b1a")

(deftest sanitize-drops-unknown-keys-and-falls-back-enums
  (def [props adjusted] (catalog/sanitize "agent run completed"
                                          {"session_id" uuid "outcome" "success" "duration_ms" 5
                                           "trigger" "spontaneous" "tool_bash_call_count" 3
                                           "tool_name" "private_tool"}))
  (is= {"session_id" uuid "outcome" "success" "duration_ms" 5 "trigger" "unknown" "tool_bash_call_count" 3} props)
  (is= 2 adjusted))

(deftest sanitize-clamps-numbers-caps-strings-and-keeps-null-only-where-nullable
  (def [props _] (catalog/sanitize "agent run completed"
                                   {"session_id" uuid "outcome" "error" "duration_ms" 120
                                    "turn_count" 1e18 "retry_count" 3.5 "tool_read_call_count" -1
                                    "error_category" :null "compaction_count" :null
                                    "cache_hit_percent" 250.5}))
  (is= {"session_id" uuid "outcome" "error" "duration_ms" 120 "turn_count" 1000000
        "error_category" :null "cache_hit_percent" 100}
       props)
  (def [named _] (catalog/sanitize "kernel deprecated alias used" {"alias" (string/repeat "é" 40)}))
  (is= 64 (length (named "alias")))
  (is= [{"anything" "kept"} 0] (catalog/sanitize "a future event" {"anything" "kept"})))

(deftest sanitize-keeps-a-false-boolean
  # Regression: a false boolean read as "no value" and was dropped.
  (is= [{"exit_reason" "ctrl_d" "turn_active" false} 0]
       (catalog/sanitize "tui exit" {"exit_reason" "ctrl_d" "turn_active" false})))

(deftest uuid-shape-string-caps-and-primitive-maps
  (is (catalog/uuid? uuid))
  (is (not (catalog/uuid? "not-a-uuid")))
  (is (not (catalog/uuid? (string/slice uuid 0 35))))
  (is= "abc" (catalog/cap-string "abcdef" 3))
  (is= "private" (catalog/cap-string "private tool text" 7))
  (is= "a" (catalog/cap-string "aé" 2))
  (def [props _] (catalog/sanitize "startup" {"duration_ms" 200 "phase_timings" {"daemon_ready" 120}
                                              "execution_mode" "interactive"}))
  (is= {"daemon_ready" 120} (props "phase_timings"))
  (is (nil? ((first (catalog/sanitize "startup" {"phase_timings" {"x" [1]}})) "phase_timings"))))

# ------------------------------------------------------------------
# Switch, identity, platform

(deftest the-switch-follows-the-precedence
  (is= {:enabled true :source :default} (switch/resolve {} nil))
  (is= {:enabled false :source :settings} (switch/resolve {} false))
  (is= {:enabled true :source :env :var "PRIME_AGENT_TELEMETRY"}
       (switch/resolve {"PRIME_AGENT_TELEMETRY" "1"} false))
  (is= {:enabled false :source :env :var "DO_NOT_TRACK"}
       (switch/resolve {"PRIME_AGENT_TELEMETRY" "1" "DO_NOT_TRACK" "1"} nil))
  (is= "forced off by PI_OFFLINE" (switch/reason (switch/resolve {"PI_OFFLINE" "true"} true)))
  (is= "forced off by PRIME_AGENT_TELEMETRY=0" (switch/reason (switch/resolve {"PRIME_AGENT_TELEMETRY" "0"} nil)))
  (is= {:enabled true :source :default} (switch/resolve {"DO_NOT_TRACK" "0"} nil))
  (is= [true true true false false nil nil] (tuple/slice (map switch/parse-bool-override ["1" " True " "ON" "off" "0" "" "maybe"]))))

(deftest the-switch-reads-the-settings-live
  (def dir (fresh-dir "switch"))
  (is= "on by default" (switch/reason (switch/live dir {})))
  (spit (string dir "/settings.json") `{"telemetry": {"enabled": false}}`)
  (is= {:enabled false :source :settings} (switch/live dir {}))
  (def text (switch/status-text dir {}))
  (is (string/has-prefix? "Telemetry is off (turned off in settings).\nEndpoint: nowhere (development build)\n" text) text)
  (is (string/has-suffix? "Installation id: not created yet" text) text))

(deftest the-installation-id-is-created-once-validated-and-private
  (def dir (fresh-dir "install"))
  (is (nil? (install-id/existing-install-id dir)))
  (def id (install-id/install-id dir))
  (is (catalog/uuid? id))
  (is= id (install-id/install-id dir))
  (is= id (install-id/existing-install-id dir))
  (is= 8r600 (band 8r777 ((os/stat (string dir "/telemetry.json")) :int-permissions)))
  (is= {:version 1 :installationId id} (json/decode (slurp (string dir "/telemetry.json"))))
  (spit (string dir "/telemetry.json") "{not json")
  (def replaced (install-id/install-id dir))
  (is (and (catalog/uuid? replaced) (not= id replaced)))
  (spit (string dir "/telemetry.json") (json/encode {:version 2 :installationId id}))
  (is (nil? (install-id/existing-install-id dir)) "a state of another version is not valid")
  (is (not= id (install-id/install-id dir)))
  (def ids (seq [_ :range [0 20]] (install-id/uuid-v4)))
  (is= 20 (length (distinct ids)))
  (is (all catalog/uuid? ids)))

(deftest concurrent-creates-converge-on-one-id
  (def dir (fresh-dir "race"))
  (def ch (ev/thread-chan 8))
  (for _ 0 8 (ev/spawn-thread (ev/give ch (install-id/install-id dir))))
  (def ids (seq [_ :range [0 8]] (ev/take ch)))
  (is= 1 (length (distinct ids))))

(deftest the-platform-properties-pass-their-own-rules
  (def base (platform/base-properties "interactive" {}))
  (is= "interactive" (base "workload_origin"))
  (is= "test" ((platform/base-properties "daemon" {"PRIME_AGENT_TELEMETRY_ORIGIN" "test"}) "workload_origin"))
  (is= "automated" ((platform/base-properties "print" {}) "workload_origin"))
  (is= [base 0] (catalog/sanitize "startup" base)))

(deftest the-libc-version-is-the-loaded-glibcs-banner
  (is= "2.39" (platform/glibc-banner-version "\0GNU C Library (Ubuntu GLIBC 2.39-0ubuntu8.4) stable release version 2.39.\n\0"))
  (is= nil (platform/glibc-banner-version "no banner here"))
  (def base (platform/base-properties "daemon" {}))
  (when (= "glibc" (base "libc"))
    (is (string/has-prefix? "2." (base "libc_version")) (string "the running glibc: " (base "libc_version")))))

# ------------------------------------------------------------------
# Sinks

(deftest the-local-mirror-appends-private-lines-and-rotates
  (def dir (fresh-dir "mirror"))
  (def path (string dir "/telemetry.jsonl"))
  (def ev {:id uuid :name "agent started" :timestamp-ms 1700000000123 :properties {"session_id" uuid}})
  (is= :sent (((sinks/file-sink path) :send) "install-1" [ev]))
  (is= {:id uuid :name "agent started" :timestamp "2023-11-14T22:13:20.123Z"
        :properties {:session_id uuid} :distinct_id "install-1"}
       (json/decode (string/trim (slurp path))))
  (is= 8r600 (band 8r777 ((os/stat path) :int-permissions)))
  # A mirror that rotates at three lines' size.
  (def sink (sinks/file-sink path :max-bytes (* 3 ((os/stat path) :size))))
  ((sink :send) "install-1" [ev ev])
  (is= 3 (length (string/split "\n" (string/trim (slurp path)))))
  ((sink :send) "install-1" [ev])
  (is= 1 (length (string/split "\n" (string/trim (slurp path)))))
  (is= 3 (length (string/split "\n" (string/trim (slurp (string path ".1")))))))

(deftest the-analytics-sink-posts-the-wire-batch
  (def got (ev/chan 4))
  (def answer @{:body `{"accepted": 1}` :status 200})
  (def server (http/serve "127.0.0.1" "0" (fn [req] (ev/give got req) {:status (answer :status) :body (answer :body)})))
  (def url (string "http://127.0.0.1:" (in (net/localname server) 1) "/events"))
  (def sink (sinks/analytics-sink url))
  (def ev {:id uuid :name "startup" :timestamp-ms 1700000000123 :properties {"duration_ms" 5}})
  (is= :sent ((sink :send) "install-1" [ev]))
  (def req (ev/take got))
  (is= "POST" (req :method))
  (is= "application/json" (get-in req [:headers "content-type"]))
  (is= (string "prime-agent/" platform/version) (get-in req [:headers "user-agent"]))
  (is= {:installation_id "install-1"
        :events [{:id uuid :name "startup" :timestamp "2023-11-14T22:13:20.123Z" :properties {:duration_ms 5}}]}
       (json/decode (req :body)))
  (put answer :body `{"accepted": 0}`)
  (is= :dropped ((sink :send) "install-1" [ev]))
  (ev/take got)
  (put answer :status 500)
  (is= :dropped ((sink :send) "install-1" [ev]))
  (ev/take got)
  (:close server))

(os/execute ["rm" "-rf" tmp] :p)
(report)
