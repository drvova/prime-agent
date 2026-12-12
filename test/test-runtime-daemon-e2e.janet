# runtime_daemon_e2e's scenarios against the Janet daemon: every step goes
# over the daemon's wire (a token hello on loopback), as a client does.
# This file: turns.rs and main.rs (steers, follow-ups, queue edits, abort
# and resume, reconnect replay, the death handed on).
(use ./harness)
(use ./daemon_bed)
(import ../src/runtime/daemon :as daemon)

(def tmp root)

(deftest steers-follow-ups-queue-edits-abort-and-resume
  (def dir (fresh-dir "a"))
  (def work (fresh-dir "a-work"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    (def {:id sid} (call "session.create" {:cwd work :model "faux"
                                           :script [{:code hold} {:text "first done"}
                                                    {:text "f2 answered"}
                                                    {:code hold}
                                                    {:text "f3 answered"}]}))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def input (string "agent/" sid "/input"))
    (def t1 (call "publish" {:topic input :data {:text "run"}}))
    (frames-until c |(= "toolcall_end" (stream-type $)))
    # Behind the running turn: two follow-ups and a steer.
    (is= "queued" ((call "publish" {:topic input :data {:text "f1" :kind "follow-up"}}) :admission))
    (def f2 (call "publish" {:topic input :data {:text "f2" :kind "follow-up"}}))
    (is= "steered" ((call "publish" {:topic input :data {:text "also this" :kind "steer"}}) :admission))
    (is= {:steering ["also this"] :followUp ["f1" "f2"] :running true :parked false}
         (call "session.queue" {:id sid}))
    # An edit addressed by the row the client saw; a stale one is rejected.
    (is= {:status "rejected"} (call "session.mutate_queued_message"
                                    {:id sid :list "followUp" :index 0 :expected "f2" :edit {:action "delete"}}))
    (is= {:status "applied"} (call "session.mutate_queued_message"
                                   {:id sid :list "followUp" :index 0 :expected "f1" :edit {:action "delete"}}))
    (spit (string work "/go") "")
    (is= "done" ((call "task.wait" {:id (t1 :task) :timeout 20}) :status))
    # The running turn read the steer before its next model call; the
    # follow-up ran as its own turn.
    (is= "done" ((call "task.wait" {:id (f2 :task) :timeout 20}) :status))
    (is= @[["user" "run"] ["user" "also this"] ["assistant" "first done"] ["user" "f2"] ["assistant" "f2 answered"]]
         (map |[($ :role) ($ :text)]
              (filter |(and (index-of ($ :role) ["user" "assistant"]) (not (empty? (get $ :text ""))))
                      (call "session.messages" {:id sid}))))
    # An abort parks the lane with what was queued kept; a resume runs it.
    (os/rm (string work "/go"))
    (call "publish" {:topic input :data {:text "hold again"}})
    (frames-until c |(= "toolcall_end" (stream-type $)))
    (def f3 (call "publish" {:topic input :data {:text "f3" :kind "follow-up"}}))
    (call "session.abort" {:id sid})
    (is= {:steering [] :followUp ["f3"] :running false :parked true} (call "session.queue" {:id sid}))
    (call "session.resume" {:id sid})
    (is= "done" ((call "task.wait" {:id (f3 :task) :timeout 20}) :status))
    (is= "f3 answered" (get (last (call "session.messages" {:id sid})) :text))
    (is= {:steering [] :followUp [] :running false :parked false} (call "session.queue" {:id sid}))
    ((c :close))))

(deftest a-reconnecting-client-attaches-and-replays-what-it-missed
  (def dir (fresh-dir "b"))
  (def d (daemon/start dir))
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (def call (c :call))
    (def {:id sid} (call "session.create" {:cwd tmp :model "faux" :script [{:text "one"} {:text "two"}]}))
    (def t1 (call "publish" {:topic (string "agent/" sid "/input") :data {:text "first"}}))
    (call "task.wait" {:id (t1 :task) :timeout 10})
    ((c :close))
    (def probe (daemon/connect dir))
    (def seen (get-in probe [:welcome :lastSeq]))
    ((probe :close))
    # Work happens while no client is connected.
    (def c2 (daemon/connect dir))
    (def t2 ((c2 :call) "publish" {:topic (string "agent/" sid "/input") :data {:text "second"}}))
    ((c2 :call) "task.wait" {:id (t2 :task) :timeout 10})
    ((c2 :close))
    (def c3 (daemon/connect dir))
    (def call3 (c3 :call))
    (def snap (call3 "session.snapshot" {:id sid :shape "attach"}))
    (is= @["user" "assistant" "user" "assistant"] (map |(get-in $ [:message :role]) (snap :messages)))
    # The replay after the sequence the client last saw: the second input's
    # task, from queued to done, then the backfilled marker.
    (call3 "subscribe" {:topic (string "agent/" sid "/tasks") :since {:after seen}})
    (def frames (frames-until c3 |(= "backfilled" ($ :event))))
    (is= @["queued" "running" "done"] (filter identity (map |(get-in $ [:data :status]) frames)))
    ((c3 :close))))

(deftest a-restarted-daemon-names-the-death-it-follows
  (def dir (fresh-dir "c"))
  (def death `{"at":1,"pid":4242,"exitCode":137,"consecutive":1,"gaveUp":false}`)
  (def d (daemon/start dir :launch-env {"PRIME_AGENT_DAEMON_DEATH" death}))
  (defer ((d :stop))
    (def c (daemon/connect dir))
    (is= {:at 1 :pid 4242 :exitCode 137 :consecutive 1 :gaveUp false} (get-in c [:welcome :lastDeath]))
    ((c :close))))

(deftest follow-ups-queued-behind-a-turn-run-as-one-turn-under-the-mode-all
  (with-daemon [c call dir "all"]
    (def work (fresh-dir "all-work"))
    (def {:id sid} (call "session.create" {:cwd work :model "faux"
                                           :script [{:code hold} {:text "first done"} {:text "both answered"}]}))
    (call "session.set_follow_up_mode" {:id sid :mode "all"})
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def input (string "agent/" sid "/input"))
    (def t1 (call "publish" {:topic input :data {:text "run"}}))
    (frames-until c |(= "toolcall_end" (stream-type $)))
    (def f1 (call "publish" {:topic input :data {:text "f1" :kind "follow-up"}}))
    (def f2 (call "publish" {:topic input :data {:text "f2" :kind "follow-up"}}))
    (spit (string work "/go") "")
    (is= @["done" "done" "done"] (map |((call "task.wait" {:id ($ :task) :timeout 20}) :status) [t1 f1 f2]))
    # Both follow-ups are rows of the one turn that answered them.
    (is= @[["user" "run"] ["assistant" "first done"] ["user" "f1"] ["user" "f2"] ["assistant" "both answered"]]
         (conversation call sid))
    (is= ((call "task.get" {:id (f1 :task)}) :result) ((call "task.get" {:id (f2 :task)}) :result))))

(remove-root)
(report)
