(use ./harness)
(import ../src/auth :as auth)
(import ../src/events :as events)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/runtime/runtime :as runtime)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-events-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def deploy-schema {:type "object" :properties {:env {:type "string" :enum ["prod" "staging"]} :n {:type "integer"}}
                    :required ["env"] :additionalProperties false})

(deftest payloads-are-checked-against-their-schema
  (is= @[] (events/validate deploy-schema {:env "prod" :n 2}))
  (is= @["payload.env is required" "payload.n must be an integer"] (events/validate deploy-schema {:n "x"}))
  (is= @["payload.env must be one of [\"prod\",\"staging\"]" "payload.x is not allowed"]
       (events/validate deploy-schema {:env "dev" :x 1}))
  (throws (events/check-schema {:type "string"}) "must be a JSON object schema")
  (throws (events/check-schema {:type "object" :properties {:a {:type "date"}}}) "payload.a has an unknown type"))

(def store (log/open (string tmp "/events.wal")))
(def delivered @[])
(def reg (events/make-registry store nil (fn [sid text mode &] (array/push delivered [sid text mode]) true)))
(def scope (types/make-scope :cwd tmp))
(defn call [sid name p] (events/handle reg sid scope name p))
(defn settle [n] (ev/with-deadline 5 (while (< (length delivered) n) (ev/sleep 0.005))))

(deftest a-published-event-reaches-each-matching-subscription-but-its-own
  (def src (call "a" "event.define" {:name "deploy.done" :schema deploy-schema :description "a deploy ended"}))
  (is= ["deploy.done" "a" 0] [(src :name) (src :owner) (src :published-count)])
  (def sub-b (call "b" "event.define" {:name "deploy.done" :kind "subscription" :prompt "check it" :filter {:env "prod"}}))
  (call "a" "event.define" {:name "deploy.done" :kind "subscription" :prompt "mine"})
  (def r (call "a" "event.publish" {:source "deploy.done" :payload {:env "prod" :n 1}}))
  (is= 1 (r :matched))
  (settle 1)
  (is= [["b" (string "[agent-message from event deploy.done] " (r :event-id) "\ncheck it\n{\"env\":\"prod\",\"n\":1}") "follow_up"]]
       (tuple/slice delivered))
  (is= 0 ((call "a" "event.publish" {:source "deploy.done" :payload {:env "staging"}}) :matched))
  (throws (call "a" "event.publish" {:source "deploy.done" :payload {:env "dev"}}) "does not match the source's schema: payload.env must be one of")
  (throws (call "b" "event.publish" {:source "deploy.done" :payload {:env "prod"}}) "belongs to another session")
  (throws (call "b" "event.define" {:name "deploy.done" :kind "subscription" :prompt "x" :filter {:who "me"}})
          ":filter names :who, which the source's schema does not declare")
  (is= {:id (sub-b :id) :delivered-count 1}
       (let [s (find |(= ($ :id) (sub-b :id)) ((call "b" "event.list" {}) :subscriptions))]
         {:id (s :id) :delivered-count (s :delivered-count)})))

(deftest sources-and-subscriptions-outlive-the-registry
  (def again (events/make-registry store nil (fn [&] true)))
  (is= [@["deploy.done"] 2] [(map |($ :name) (values (again :sources))) (length (again :subs))]))

(deftest a-rust-buss-subscription-joins-the-running-registry
  # The boot imports agent.db's event bus after the runtime's registry
  # started: an imported subscription is delivered to at once.
  (def st (log/open (string tmp "/rust-bus.wal")))
  (def got @[])
  (def running (events/make-registry st nil (fn [sid text mode &] (array/push got [sid mode]) true)))
  (is= @[] (events/import-rust-bus st [{:name "deploys" :description "" :schema {:type "object"} :ownerSessionId "r1"
                                         :ownerName "r1" :definedAt 1 :publishedCount 0}]
                                   [{:id "sub-1" :source "deploys" :filter {} :prompt "check" :deliveryMode "steer"
                                     :sessionId "r2" :cwd "/w" :createdAt 2 :deliveredCount 0}]
                                   :registry running))
  (is= 1 ((events/handle running "r1" scope "event.publish" {:source "deploys" :payload {}}) :matched))
  (ev/with-deadline 5 (while (empty? got) (ev/sleep 0.005)))
  (is= @[["r2" "steer"]] got)
  (log/close st))

(deftest names-ownership-and-removal
  (throws (call "a" "event.define" {:name "Bad Name" :schema deploy-schema}) "a source name is 1 to 64 lowercase")
  (throws (call "b" "event.define" {:name "deploy.done" :schema deploy-schema}) "belongs to another session")
  (throws (call "b" "event.define" {:name "deploy.done" :remove true}) "belongs to another session")
  (def mine (first ((call "a" "event.list" {}) :subscriptions)))
  (is= {:removed (mine :id)} (call "a" "event.define" {:name (mine :id) :kind "subscription" :remove true}))
  (is= {:removed "deploy.done" :subscriptions-removed 1} (call "a" "event.define" {:name "deploy.done" :remove true}))
  (is= {:sources @[] :subscriptions @[]} (call "b" "event.list" {})))

(deftest a-webhook-keeps-its-token-in-auth-json-and-takes-a-new-port-when-its-own-is-taken
  (def dir (string tmp "/hooks"))
  (os/mkdir dir)
  (def hooks (events/make-registry store nil (fn [&] true) :dir dir))
  (throws (call "a" "event.define" {:name "ci" :webhook {:path "/ci"}}) "a webhook needs the daemon")
  (def defined (events/handle hooks "a" scope "event.define" {:name "ci" :webhook {:path "/ci"}}))
  (def entry (get (auth/load (auth/auth-path dir)) "webhook:ci"))
  (is= {"type" "webhook_secret" "token" (defined :token)} entry)
  (is (nil? (get-in hooks [:sources "ci" :token])))
  (def port (get-in hooks [:sources "ci" :webhook :port]))
  # Started again while its port is held, it listens on a new one, recorded.
  (events/stop-all hooks)
  (def holder (net/listen "127.0.0.1" (string port)))
  (defer (:close holder)
    (def again (events/make-registry store nil (fn [&] true) :dir dir))
    (events/start-all again)
    (def moved (get-in again [:sources "ci" :webhook]))
    (is (not= port (moved :port)))
    (is= (string "http://127.0.0.1:" (moved :port) "/ci") (moved :url))
    (is= {:removed "ci" :subscriptions-removed 0} (events/handle again "a" scope "event.define" {:name "ci" :remove true}))
    (is= nil (get (auth/load (auth/auth-path dir)) "webhook:ci"))
    (events/stop-all again)))

# ------------------------------------------------------------------
# Through the runtime: kernels define, subscribe and publish

(defn wait-for-text [rt id text]
  (ev/with-deadline 10
    (while (not (find |(string/find text (get $ :text "")) (runtime/messages rt id))) (ev/sleep 0.02))))

(deftest a-subscribed-session-gets-a-turn-for-each-event
  (def dir (string tmp "/rt1"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defer (runtime/shutdown rt)
    (runtime/open-session rt "pub" {:create true :cwd tmp :model "faux"
                                    :script @[{:code "(event-define \"build\" :schema {:type \"object\" :properties {:ok {:type \"boolean\"}}})"}
                                              {:text "defined"}
                                              {:code "(event-publish \"build\" {:ok true})"}
                                              {:text "published"}]})
    (runtime/open-session rt "sub" {:create true :cwd tmp :model "faux"
                                    :script @[{:code "(event-define \"build\" :kind \"subscription\" :prompt \"look at the build\")"}
                                              {:text "subscribed"}
                                              {:text "reacted"}]})
    (runtime/wait-task rt ((runtime/prompt rt "pub" "define") :id) 10)
    (runtime/wait-task rt ((runtime/prompt rt "sub" "subscribe") :id) 10)
    (runtime/wait-task rt ((runtime/prompt rt "pub" "publish") :id) 10)
    (wait-for-text rt "sub" "reacted")
    (def woke (find |(string/find "[agent-message from event build]" (get $ :text "")) (runtime/messages rt "sub")))
    (is (string/find "look at the build\n{\"ok\":true}" (woke :text)))))

(deftest a-fired-at-timer-stays-done-after-a-restart
  (def kept (log/open (string tmp "/at-timer.wal")))
  (def first-run (events/make-registry kept nil (fn [&] true)))
  (events/handle first-run "a" scope "event.define" {:name "once" :timer {:at "2020-01-01T00:00:00Z"}})
  (ev/with-deadline 5 (while (nil? (get (log/get-key kept "events/source/once") :last-fired-ms)) (ev/sleep 0.005)))
  (events/stop-all first-run)
  (def heard @[])
  (def again (events/make-registry kept nil (fn [sid text &] (array/push heard (first (string/split "]" text))) true)))
  (events/handle again "b" scope "event.define" {:name "once" :kind "subscription" :prompt "rang"})
  (events/handle again "a" scope "event.define" {:name "ping" :schema {:type "object"}})
  (events/handle again "b" scope "event.define" {:name "ping" :kind "subscription" :prompt "pong"})
  (events/start-all again)
  # The timer's fiber was queued before the ping's delivery: a fire would land first.
  (events/handle again "a" scope "event.publish" {:source "ping" :payload {}})
  (ev/with-deadline 5 (while (empty? heard) (ev/sleep 0.005)))
  (events/stop-all again)
  (is= @["[agent-message from event ping"] heard))

(deftest a-timer-source-fires-into-its-subscribers
  (def dir (string tmp "/rt2"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defer (runtime/shutdown rt)
    (runtime/open-session rt "t" {:create true :cwd tmp :model "faux"
                                  :script @[{:code "(event-define \"tick\" :timer {:every \"1s\"}) (event-define \"tick\" :kind \"subscription\" :prompt \"tock\")"}
                                            {:text "armed"}
                                            {:text "ticked"}]})
    (runtime/wait-task rt ((runtime/prompt rt "t" "arm") :id) 10)
    (wait-for-text rt "t" "ticked")
    (is (find |(string/find "[agent-message from event tick]" (get $ :text "")) (runtime/messages rt "t")))
    (is= @["tick"] (map |($ :name) (values (get-in rt [:events :sources]))))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
