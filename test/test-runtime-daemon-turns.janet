# runtime_daemon_e2e's turns.rs against the Janet daemon: steers a running
# cell parks co-deliver, follow-ups run one turn each, an abort settles a
# cell at once and parks the lane with the unread steers at its front, an
# abort that sends the queue runs them next, and withdrawn input comes back
# in order and steers the turn when restored.
(use ./harness)
(use ./daemon_bed)

(defn publish [call sid text &opt kind]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text :kind (or kind "prompt")}}))

(defn status-of [call reply] ((call "task.wait" {:id (reply :task) :timeout 20}) :status))

(defn texts-from
  "The conversation's texts from the first row reading `text`."
  [call sid text]
  (def texts (map last (conversation call sid)))
  (array/slice texts (or (index-of text texts) (length texts))))

(def wedge
  ```A cell that would run for minutes: the abort tests' first reply, then
  the replies of the turns after the abort.```
  [{:text "Running the wedge cell." :code `(bash "touch wedge-started; sleep 300; touch wedge-finished")`}
   {:text "batch reply to the steers"}
   {:text "follow-up reply"}])

(defn started
  "Create a session in a fresh work dir running `script`, subscribe to its stream, publish `text` and wait for its first cell."
  [c call name script text]
  (def work (fresh-dir name))
  (def sid ((call "session.create" {:cwd work :model "faux" :script script}) :id))
  (call "subscribe" {:topic (string "agent/" sid "/stream")})
  (def first-task (publish call sid text))
  (frames-until c |(= "toolcall_end" (stream-type $)))
  [sid work first-task])

(deftest steers-parked-mid-cell-co-deliver-and-follow-ups-run-one-turn-each
  (with-daemon [c call dir "co"]
    (def [sid work first-task]
      (started c call "co-work" [{:code hold} {:text "batch reply for all three steers"}
                                  {:text "follow one reply"} {:text "follow two reply"} {:text "follow three reply"}]
               "run the cell"))
    (def replies (seq [[text kind] :in [["steer one" "steer"] ["steer two" "steer"] ["steer three" "steer"]
                                        ["follow one" "follow-up"] ["follow two" "follow-up"] ["follow three" "follow-up"]]]
                   (publish call sid text kind)))
    (spit (string work "/go") "")
    (is= @["done" "done" "done" "done" "done" "done"] (map |(status-of call $) replies))
    (is= @["steered" "steered" "steered" "queued" "queued" "queued"] (map |($ :admission) replies))
    (is= @["run the cell" "steer one" "steer two" "steer three" "batch reply for all three steers"
           "follow one" "follow one reply" "follow two" "follow two reply" "follow three" "follow three reply"]
         (texts-from call sid "run the cell"))))

(deftest abort-settles-a-cell-at-once-and-parks-the-queue-until-it-is-resumed
  (with-daemon [c call dir "abort"]
    (def [sid work first-task] (started c call "abort-work" wedge "run the wedge cell"))
    (def steer (publish call sid "steer A" "steer"))
    (publish call sid "steer B" "steer")
    (def follow-up (publish call sid "follow F" "follow-up"))
    (def at (os/clock :monotonic))
    (call "session.abort" {:id sid})
    (is= "aborted" (status-of call first-task))
    (is (< (- (os/clock :monotonic) at) 5) "the aborted turn settled at once")
    (is= {:steering ["steer A" "steer B"] :followUp ["follow F"] :running false :parked true}
         (call "session.queue" {:id sid}))
    (call "session.resume" {:id sid})
    (is= ["done" "done"] [(status-of call steer) (status-of call follow-up)])
    # The unread steers ran together as one turn, then the follow-up.
    (is= @["steer A" "steer B" "batch reply to the steers" "follow F" "follow-up reply"]
         (texts-from call sid "steer A"))
    (is (os/stat (string work "/wedge-started")))
    (is (not (os/stat (string work "/wedge-finished"))))))

(deftest abort-and-send-queued-runs-the-unread-steers-as-the-next-turn
  (with-daemon [c call dir "send-queued"]
    (def [sid work first-task] (started c call "send-queued-work" wedge "run the wedge cell"))
    (def steer (publish call sid "steer A" "steer"))
    (publish call sid "steer B" "steer")
    (is= {:parked false} (call "session.abort_and_send_queued" {:id sid}))
    (is= ["aborted" "done"] [(status-of call first-task) (status-of call steer)])
    (is= @["steer A" "steer B" "batch reply to the steers"] (texts-from call sid "steer A"))))

(deftest withdrawn-input-comes-back-in-order-and-restored-input-steers-the-turn
  (with-daemon [c call dir "withdraw"]
    (def [sid work first-task]
      (started c call "withdraw-work" [{:text "Running the cell." :code hold} {:text "reply to the restored input"}]
               "run the cell"))
    (def follow-x (publish call sid "follow X" "follow-up"))
    (publish call sid "follow Y" "follow-up")
    (def withdrawn (call "session.withdraw" {:id sid}))
    # A withdrawn task ends, as a client waiting on it waits for.
    (is= "aborted" (status-of call follow-x))
    (def texts (map |($ :text) (withdrawn :withdrawn)))
    (is= @["follow X" "follow Y"] texts)
    (def restored (call "session.restore_input" {:id sid :messages texts}))
    (is= @["steered" "steered"] (map |($ :admission) (restored :tasks)))
    (spit (string work "/go") "")
    (is= "done" (status-of call first-task))
    (is= {:steering [] :followUp [] :running false :parked false} (call "session.queue" {:id sid}))
    (is= @["run the cell" "Running the cell." "follow X" "follow Y" "reply to the restored input"]
         (texts-from call sid "run the cell"))))

(deftest a-compaction-the-client-asks-for-runs-in-the-lane-after-the-running-turn
  (with-daemon [c call dir "compact"]
    # Everything but the newest exchange may be cut.
    (spit (string dir "/settings.json") `{"compactionKeepTokens": 1}`)
    (def work (fresh-dir "compact-work"))
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:text "first reply"} {:code hold} {:text "held reply"} {:text "the summary"}]}) :id))
    (status-of call (publish call sid "one"))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def held (publish call sid "two"))
    (frames-until c |(= "toolcall_end" (stream-type $)))
    (def compacted (ev/chan 1))
    (ev/go (fn [] (ev/give compacted (call "session.compact" {:id sid}))))
    (call "subscribe" {:topic (string "agent/" sid "/tasks") :since {:after 0}})
    (frames-until c |(and (= "compact" (get-in $ [:data :kind])) (= "queued" (get-in $ [:data :status]))))
    # Queued behind the turn: no queue row shows it, and nothing is cut yet.
    (is= {:steering [] :followUp [] :running true :parked false} (call "session.queue" {:id sid}))
    (spit (string work "/go") "")
    (def answer (ev/take compacted))
    (is= "done" (status-of call held))
    (is (pos? (answer :replaced)) (string/format "%j" answer))
    (is (string/find "the summary" (get (first (call "session.messages" {:id sid})) :text "")))))

(deftest an-aborted-compaction-is-cancelled-and-cuts-nothing
  # queue_edit.rs's abort_compaction: the summary request waits, the abort
  # ends it, the compaction answers "Compaction cancelled" and is recorded
  # as cancelled (its end event :aborted), nothing is cut, and the lane goes on.
  (with-daemon [c call dir "abort-compact"]
    (spit (string dir "/settings.json") `{"compactionKeepTokens": 1}`)
    (def work (fresh-dir "abort-compact-work"))
    (def sid ((call "session.create" {:cwd work :model "faux"
                                      :script [{:text "first reply"} {:text "second reply"}
                                               {:text "a summary" :delayMs 600000} {:text "after the abort"}]}) :id))
    (status-of call (publish call sid "one"))
    (status-of call (publish call sid "two"))
    (call "subscribe" {:topic (string "agent/" sid "/stream")})
    (def compacted (ev/chan 1))
    (ev/go (fn [] (ev/give compacted (try (call "session.compact" {:id sid}) ([e] e)))))
    (frames-until c |(and (= "compaction" (stream-type $)) (= "start" (get-in $ [:data :phase]))))
    (def aborted (call "session.abort_compaction" {:id sid}))
    (def answer (ev/take compacted))
    (def ended (last (frames-until c |(and (= "compaction" (stream-type $)) (= "end" (get-in $ [:data :phase]))))))
    (is= [{:aborted true} true true]
         [aborted (truthy? (string/find "Compaction cancelled" (string answer))) (get-in ended [:data :aborted])])
    (is= "done" (status-of call (publish call sid "three")))
    (is= @["one" "first reply" "two" "second reply" "three" "after the abort"] (map last (conversation call sid)))
    (is= {:aborted false} (call "session.abort_compaction" {:id sid}))))

(remove-root)
(report)
