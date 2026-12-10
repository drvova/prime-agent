(use ./harness)
(import ../src/log :as log)
(import ../src/runtime/bus :as bus)
(import ../src/runtime/wire :as wire)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/lanes :as lanes)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/snapshot :as snapshot)
(import ../src/runtime/daemon :as daemon)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-wire-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

(defn frames-until
  "Frames from channel `ch` up to and including the first that satisfies `done?`."
  [ch done?]
  (ev/with-deadline 10
    (def out @[])
    (while (not (and (not (empty? out)) (done? (last out)))) (array/push out (ev/take ch)))
    out))

(defn test-conn [& capacity]
  (def ch (ev/chan 1000))
  (merge (rpc/make-conn |(ev/give ch $) "test") {:frames ch :capacity (first capacity)}))

(deftest topic-patterns
  (is (bus/matches? "agent/+/input" "agent/s1/input"))
  (is (not (bus/matches? "agent/+/input" "agent/s1/x/input")))
  (is (bus/matches? "agent/*" "agent/s1/tasks"))
  (is (bus/live-only? "agent/s1/stream"))
  (is (not (bus/live-only? "agent/s1/tasks"))))

(deftest a-subscribe-replays-then-goes-live-without-gap-or-duplicate
  (def rt @{:bus (bus/make-bus (log/open (string tmp "/w1.wal")))})
  (def b (rt :bus))
  (bus/publish b "agent/a/tasks" {:n 1} :durable true)
  (bus/publish b "agent/b/tasks" {:n 2} :durable true)
  (bus/publish b "agent/a/tasks" {:n 3} :durable true)
  # A live-only topic is never stored, even when asked to be.
  (is= 0 ((bus/publish b "agent/a/stream" {:n 0} :durable true) :seq))
  (is= 3 (bus/last-seq b))
  (def c (test-conn))
  (is= {:sub "s" :through_seq 3} (wire/subscribe rt c "agent/a/*" {:after 1} "s"))
  # Published after the subscribe answered: live, once.
  (bus/publish b "agent/a/tasks" {:n 4} :durable true)
  (bus/publish b "agent/a/stream" {:n 5})
  (def got (frames-until (c :frames) |(= 5 (get-in $ [:data :n]))))
  (is= @[[3 "agent/a/tasks" 3] ["backfilled" nil 3] [4 "agent/a/tasks" 4] [0 "agent/a/stream" 5]]
       (map |(if (= ($ :event) "backfilled") ["backfilled" nil ($ :through_seq)] [($ :seq) ($ :event) (get-in $ [:data :n])])
            got))
  # A tail replays the newest matching events; "now" replays nothing.
  (def c2 (test-conn))
  (wire/subscribe rt c2 "agent/+/tasks" {:tail 2} "t")
  (is= @[3 4 "backfilled"]
       (map |(if (= ($ :event) "backfilled") "backfilled" ($ :seq)) (frames-until (c2 :frames) |(= ($ :event) "backfilled"))))
  (def c3 (test-conn))
  (wire/subscribe rt c3 "agent/+/tasks" "now" "n")
  (is= "backfilled" ((ev/take (c3 :frames)) :event))
  # A subscribe with an id in use restarts it: the old one hears nothing more.
  (wire/subscribe rt c3 "agent/b/*" "now" "n")
  (is= "backfilled" ((ev/take (c3 :frames)) :event))
  (bus/publish b "agent/a/tasks" {:n 6} :durable true)
  (bus/publish b "agent/b/tasks" {:n 7} :durable true)
  (is= 7 (get-in (ev/take (c3 :frames)) [:data :n]))
  (wire/close rt c) (wire/close rt c2) (wire/close rt c3)
  (is (empty? (b :subs))))

(deftest the-store-keeps-a-window-and-sequences-go-on
  (def path (string tmp "/w-trim.wal"))
  (def b (bus/make-bus (log/open path)))
  (put b :max-kept 3)
  # Six events trim the older half once the stream holds twice the window.
  (for i 1 8 (bus/publish b (if (odd? i) "a/x" "b/x") {:n i} :durable true))
  (is= 7 (bus/last-seq b))
  (is= @[[4 4] [5 5] [6 6] [7 7]] (map |[($ :seq) (get-in $ [:data :n])] (bus/replay b "*" 0)))
  (is= @[[5 5] [7 7]] (map |[($ :seq) (get-in $ [:data :n])] (bus/tail b "a/*" 10)))
  # Reopened, and compacted, the store numbers on from where it was.
  (log/close (b :store))
  (def st (log/open path))
  (log/compact st)
  (log/close st)
  (def b2 (bus/make-bus (log/open path)))
  (is= 7 (bus/last-seq b2))
  (is= 8 ((bus/publish b2 "a/x" {:n 8} :durable true) :seq))
  (is= @[[6 6] [7 7] [8 8]] (map |[($ :seq) (get-in $ [:data :n])] (bus/replay b2 "*" 5)))
  # A tail longer than one read window finds the oldest matches too.
  (put b2 :max-kept 1000)
  (for i 9 610 (bus/publish b2 (if (= i 9) "c/x" "d/x") {:n i} :durable true))
  (is= @[9] (map |(get-in $ [:data :n]) (bus/tail b2 "c/*" 5)))
  (log/close (b2 :store)))

(deftest every-stream-event-is-numbered-by-its-sessions-counter
  # Events on a session's stream are numbered whoever publishes them (the
  # interaction hub and the switches publish on the bus directly).
  (def b (bus/make-bus nil))
  (def sub (bus/subscribe b "agent/s1/stream"))
  (bus/publish b "agent/s1/stream" {:type "question_open"})
  (bus/publish b "agent/s2/stream" {:type "text"})
  (bus/publish b "agent/s1/stream" {:type "model_changed"})
  (is= @[1 2] (map |(get-in $ [:data :sequence]) [(ev/take (sub :chan)) (ev/take (sub :chan))]))
  (is= 2 ((bus/stream-counter b "s1") :n)))

(deftest a-connection-that-falls-behind-catches-up-from-the-store
  (def rt @{:bus (bus/make-bus (log/open (string tmp "/w2.wal")))})
  (def b (rt :bus))
  # A bus channel of two: the connection's reader is not running while ten
  # events are published, so the bus drops most of them for it.
  (def c (test-conn 2))
  (wire/subscribe rt c "x/*" "now" "s")
  (for i 1 11 (bus/publish b "x/y" {:n i} :durable true))
  (def got (frames-until (c :frames) |(= 10 (get-in $ [:data :n]))))
  (is= (range 1 11) (map |(get-in $ [:data :n]) (filter |(not= ($ :event) "backfilled") got))))

(deftest a-client-publishes-only-on-an-input-topic
  (def rt (runtime/make-runtime (fresh-dir "p1")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux" :script @[{:text "heard"}]})
  (throws (wire/publish rt "agent/s1/stream" {:text "x"} "c") "a client publishes only on agent/<id>/input")
  (def r (wire/publish rt "agent/s1/input" {:text "hello"} "tester"))
  (is= "queued" (r :admission))
  (is= "done" ((runtime/wait-task rt (r :task) 10) :status))
  (def stored (last (bus/replay (rt :bus) "agent/s1/input")))
  (is= [(r :seq) {:text "hello" :kind "prompt"} :owner "tester"]
       [(stored :seq) (stored :data) (stored :trust) (stored :source)])
  (runtime/shutdown rt))

(deftest an-attach-snapshot-holds-the-transcript-and-the-stream-sequence
  (def rt (runtime/make-runtime (fresh-dir "snap")))
  (runtime/open-session rt "s1" {:create true :cwd tmp :model "faux"
                                 :script @[{:text "a" :code "(+ 1 1)"} {:text "one"} {:text "two"}]})
  (def sub (bus/subscribe (rt :bus) "agent/s1/stream"))
  (runtime/wait-task rt ((runtime/prompt rt "s1" "first") :id) 10)
  (runtime/wait-task rt ((runtime/prompt rt "s1" "second") :id) 10)
  (def snap (snapshot/snapshot rt "s1" "attach"))
  (is= @["user" "assistant" "toolResult" "assistant" "user" "assistant"]
       (map |(get-in $ [:message :role]) (snap :messages)))
  (is (all |(string? ($ :entryId)) (snap :messages)))
  (is= [false false {:steering [] :followUp [] :running false :parked false}]
       [(snap :hasMore) (snap :isStreaming) (snap :queue)])
  # Every stream event so far is numbered at or below the snapshot's sequence.
  (var newest 0)
  (while (pos? (ev/count (sub :chan))) (set newest (get-in (ev/take (sub :chan)) [:data :sequence])))
  (is= newest (snap :lastEventSequence))
  # Older pages: the rows before an entry, cut where a page may start.
  (def second-user ((snap :messages) 4))
  (def page (snapshot/transcript-page rt "s1" (second-user :entryId) 2))
  # Two rows back would start at a tool result: the page starts at its call.
  (is= [@["assistant" "toolResult" "assistant"] true]
       [(map |(get-in $ [:message :role]) (page :messages)) (page :hasMore)])
  (is= (get (snapshot/snapshot rt "s1" "state") :sessionId) "s1")
  (throws (snapshot/snapshot rt "s1" "bogus") "unknown shape")
  (runtime/shutdown rt))

(deftest the-saved-catalog-pages-and-streams-its-rows
  # saved.rs: sessions.list {shape "saved"} answers the catalog's page and
  # streams each row, then its progress, on runtime/session_list/<stream>.
  (def rt (runtime/make-runtime (fresh-dir "saved")))
  (def other (fresh-dir "saved-other"))
  (each [id cwd] [["a" tmp] ["b" other] ["c" tmp]]
    (runtime/open-session rt id {:create true :cwd cwd :model "faux" :script @[]}))
  (def sub (bus/subscribe (rt :bus) "runtime/session_list/req1"))
  (defn call [p] ((rpc/dispatch rt (test-conn) {:id 1 :method "sessions.list" :params (merge {:shape "saved"} p)}) :result))
  (def first-page (call {:limit 2 :stream "req1"}))
  (def walked (map |($ :data) (frames-until (sub :chan) |(= 2 (get-in $ [:data :loaded])))))
  (is= [2 1 true] [(length (first-page :sessions)) (first-page :remaining) (string? (first-page :nextCursor))])
  (is= (map |($ :id) (first-page :sessions)) (keep |(get-in $ [:session :id]) walked))
  (is= @[[1 2] [2 2]] (keep |(when ($ :loaded) [($ :loaded) ($ :total)]) walked))
  (def rest (call {:cursor (first-page :nextCursor)}))
  (is= [0 nil] [(rest :remaining) (rest :nextCursor)])
  (is= @["a" "b" "c"] (sort (map |($ :id) (array/concat @[] (first-page :sessions) (rest :sessions)))))
  # Scope "current": the rows of one working directory.
  (is= @["a" "c"] (sort (map |($ :id) ((call {:scope "current" :cwd tmp}) :sessions))))
  (runtime/shutdown rt))

(deftest the-queue-view-edits-and-steers
  (def st (log/open (string tmp "/q.wal")))
  (def gate (ev/chan))
  (def views @[])
  (def lane (lanes/make-lane st "s1" (fn [t] (ev/take gate) :ok) nil |(array/push views $)))
  (lanes/start lane)
  (lanes/submit lane "prompt" "run")
  (ev/sleep 0)
  (while (not (lane :running)) (ev/sleep 0.005))
  (lanes/submit lane "follow-up" "f1")
  (lanes/submit lane "follow-up" "f2")
  (def s1 (lanes/submit lane "steer" "s1"))
  (is= "steered" (lanes/admission lane s1))
  (lanes/submit lane "steer" "s2" :trust :untrusted)
  (is= {:steering ["s1" "s2"] :followUp ["f1" "f2"] :running true :parked false} (lanes/view lane))
  # An edit that finds another row there is rejected.
  (is= "rejected" (lanes/edit lane "followUp" 0 "f2" {:action "delete"}))
  (is= "applied" (lanes/edit lane "followUp" 0 "f1" {:action "move" :direction 1}))
  (is= ["f2" "f1"] ((lanes/view lane) :followUp))
  (is= "applied" (lanes/edit lane "followUp" 1 "f1" {:action "replace" :text "f1b" :list "steering"}))
  (is= "applied" (lanes/edit lane "followUp" 0 "f2" {:action "delete"}))
  (is= {:steering ["s1" "s2" "f1b"] :followUp [] :running true :parked false} (lanes/view lane))
  # The running owner's turn takes the owner's steers, never an untrusted one.
  (is= @["s1" "f1b"] (lanes/take-steers lane))
  (is= ["s2"] ((lanes/view lane) :steering))
  (is= "done" ((log/get-key st (string "task/" (s1 :id))) :status))
  (is= (lanes/view lane) (last views))
  (lanes/stop lane))

(deftest a-running-turn-reads-the-steers-queued-behind-it
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp)
                              :script @[{:code "(+ 1 2)"} {:text "done"}]}))
  (defer (agent/close-session s)
    (var given false)
    (put s :take-steers (fn [] (if given @[] (do (set given true) @["also check the tests"]))))
    (agent/run-turn s "go")
    (is= @["go" "also check the tests"]
         (map |($ :text) (filter |(= ($ :role) :user) (s :messages))))))

(deftest the-daemon-welcomes-with-the-newest-sequence
  (def dir (fresh-dir "d1"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    (def {:id sid} (call "session.create" {:cwd tmp :model "faux" :script [{:text "ok"}]}))
    (call "subscribe" {:topic (string "agent/" sid "/tasks") :since {:after 0}})
    (def r (call "publish" {:topic (string "agent/" sid "/input") :data {:text "hi"}}))
    (is= "done" ((call "task.wait" {:id (r :task) :timeout 10}) :status))
    (def statuses (map |(get-in $ [:data :status])
                       (frames-until (c :events) |(= "done" (get-in $ [:data :status])))))
    (is= @[nil "queued" "running" "done"] statuses)
    ((c :close))
    (def c2 (daemon/connect dir))
    (is= (bus/last-seq (get-in d [:runtime :bus])) (get-in c2 [:welcome :lastSeq]))
    (is (pos? (get-in c2 [:welcome :lastSeq])))
    ((c2 :close))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
