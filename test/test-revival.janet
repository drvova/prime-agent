# Revival after a daemon died under a turn (pa-core `revival.rs` tests): the
# transcript says how far the turn got, a turn whose prompt was saved
# continues behind one notice with its calls answered as of unknown
# outcome, and one whose answer was saved is over.
(use ./harness)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/revival :as revival)
(import ../src/types :as types)
(import ../src/runtime/lanes :as lanes)
(import ../src/runtime/runtime :as runtime)
(import ../src/telemetry :as tm)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-revival-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def picked-up (transcript/iso-ms "2026-01-01T00:00:05.000Z"))

(defn- message [at role stop &opt extra]
  {:type "message" :timestamp at :message (merge {:role role :stopReason stop} (or extra {}))})

(deftest the-transcript-says-how-far-a-redelivered-turn-got
  (def earlier [(message "2026-01-01T00:00:01.000Z" "user" "")
                (message "2026-01-01T00:00:02.000Z" "assistant" "stop")])
  (is= :unstarted (revival/transcript-evidence earlier picked-up))
  (is= :interrupted (revival/transcript-evidence [;earlier (message "2026-01-01T00:00:06.000Z" "user" "")] picked-up))
  (is= :interrupted (revival/transcript-evidence [;earlier (message "2026-01-01T00:00:06.000Z" "user" "")
                                                  (message "2026-01-01T00:00:07.000Z" "assistant" "toolUse")
                                                  (message "2026-01-01T00:00:08.000Z" "toolResult" "")]
                                                 picked-up))
  (is= :answered (revival/transcript-evidence [;earlier (message "2026-01-01T00:00:06.000Z" "user" "")
                                               (message "2026-01-01T00:00:07.000Z" "assistant" "stop")]
                                              picked-up))
  # An injected prompt is told apart by its custom type.
  (def injected {:type "custom_message" :customType "agent_message" :timestamp "2026-01-01T00:00:06.000Z"})
  (is= :unstarted (revival/transcript-evidence [;earlier injected] picked-up))
  (is= :interrupted (revival/transcript-evidence [;earlier injected] picked-up "agent_message")))

(deftest a-second-death-in-a-row-settles-the-turn
  (is= :replay ((revival/host-death :interrupted 0) 1))
  (is= :replay ((revival/host-death :answered 3) 1))
  (is= :settle ((revival/host-death :interrupted 1) 1))
  (is= :settle ((revival/host-death nil 1) 1)))

(defn- tool-use [id at code]
  {:type "message" :id id :timestamp at
   :message {:role "assistant" :stopReason "toolUse"
             :content [{:type "toolCall" :id (string "call-" id) :name "eval" :arguments {:code code}}]}})

(deftest only-the-calls-of-the-last-turn-without-a-result-are-answered
  (def branch [(tool-use "a" "2026-01-01T00:00:06.000Z" `(bash "make deploy") (fs-write "out.txt" "x")`)])
  (def [results counts] (revival/interrupted-call-results branch :daemon-restart 2 1000))
  (is= @[{:role "toolResult" :toolCallId "call-a" :toolName "eval" :details {:outcome "unknown"} :isError true :timestamp 1000
          :content [{:type "text"
                     :text (string "[outcome-unknown] The daemon hosting this session stopped while this `eval` call ran, so its outcome is unknown: it may have run in part, in full or not at all, and its result was lost. It was not run again: check its effects before you run it again.\n\nWhat is known:\n"
                                   "- it runs `bash`: a command it started may have done part of its work; 2 programs the session's commands left running were stopped with the session\n"
                                   "- it writes files (`fs-write` or `fs-edit`): each write replaces its file whole, so a file it wrote holds its old text or its new, never part of either; read the files to see which writes landed")}]}]
       results)
  (is= @{"outcome_unknown" 1 "program" 1 "file" 1} counts)
  # Answered already, or moved on from: nothing to answer.
  (is= [@[] @{}] (revival/interrupted-call-results
                   [;branch {:type "message" :message {:role "toolResult" :toolCallId "call-a"}}] :crashed 0 1000))
  (is= [@[] @{}] (revival/interrupted-call-results
                   [;branch {:type "message" :message {:role "user" :content "never mind"}}] :crashed 0 1000)))

(deftest a-call-that-only-reads-files-is-run-again
  # Literal reads run again outside the kernel (a failed one ends its cell
  # there); code that is not only literal reads (a name as an argument too), or a read the session's
  # policy refuses, stays of unknown outcome.
  (def dir (string tmp "/rerun"))
  (os/mkdir dir)
  (spit (string dir "/notes.txt") "hello")
  (def calls [["a" `(fs-read "notes.txt")`]
              ["b" `(fs-read "notes.txt") (fs-read "gone.txt") (fs-read "notes.txt")`]
              ["c" `(def x 1) (fs-read "notes.txt")`]
              ["d" `(fs-read "/etc/hostname")`]
              # A name is not a literal: the cell read what it was bound to.
              ["e" `(fs-read notes)`]])
  (def branch [{:type "message" :id "m" :timestamp "2026-01-01T00:00:06.000Z"
                :message {:role "assistant" :stopReason "toolUse"
                          :content (map (fn [[id code]] {:type "toolCall" :id id :name "eval" :arguments {:code code}}) calls)}}])
  (def rerun (revival/read-only-rerun (types/make-scope :cwd dir) {:trust :untrusted :cwd dir}))
  (def [results counts] (revival/interrupted-call-results branch :daemon-restart 0 1000 :rerun rerun))
  (def lead "[rerun] The daemon hosting this session stopped while this `eval` call ran and its result was lost. Its code only reads files, so it was run again after the restart, outside the kernel (whose definitions are gone); what it read:\n\n")
  (is= @[["a" "rerun" false (string lead "hello")]
        ["b" "rerun" true (string lead "hello\n\nfs-read failed: fs-read: cannot read gone.txt")]
        ["c" "unknown" true]
        ["d" "unknown" true]
        ["e" "unknown" true]]
       (map |(if (= "rerun" (get-in $ [:details :outcome]))
               [($ :toolCallId) "rerun" ($ :isError) (get-in $ [:content 0 :text])]
               [($ :toolCallId) (get-in $ [:details :outcome]) ($ :isError)])
            results))
  (is= @{"rerun" 2 "outcome_unknown" 3} counts))

(deftest a-revived-session-reruns-only-what-an-untrusted-turn-could-read
  # The interrupted turn's trust is unknown: a read under the session's
  # directory runs again, one outside it stays of unknown outcome.
  (def dir (string tmp "/reopen"))
  (def work (string dir "/work"))
  (os/mkdir dir)
  (os/mkdir work)
  (spit (string work "/notes.txt") "inside")
  (spit (string dir "/secret.txt") "outside")
  (def st (log/open (string dir "/agent.wal")))
  (session/close (session/open st "s" {:dir dir :create true :cwd work :model "faux" :script @[]}))
  (session/append-line st "s" (transcript/line {:type "message" :id "m1" :parentId (transcript/leaf (session/transcript-rows st "s"))
                                                 :timestamp "2026-01-01T00:00:06.000Z"
                                                 :message {:role "assistant" :stopReason "toolUse"
                                                           :content [{:type "toolCall" :id "in" :name "eval" :arguments {:code `(fs-read "notes.txt")`}}
                                                                     {:type "toolCall" :id "out" :name "eval"
                                                                      :arguments {:code (string/format "(fs-read %j)" (string dir "/secret.txt"))}}]}}))
  (session/close (session/open st "s" {:dir dir :model "faux" :script @[] :interrupted-end :daemon-restart}))
  (is= @[["in" "rerun"] ["out" "unknown"]]
       (keep |(when (= (get-in $ [:message :role]) "toolResult")
                [(get-in $ [:message :toolCallId]) (get-in $ [:message :details :outcome])])
             (session/transcript-rows st "s")))
  (log/close st))

(deftest a-turn-saves-its-rows-as-it-goes
  # By the first step's end the prompt and the model's call are saved, so a
  # daemon that dies in the cell leaves the evidence revival reads.
  (def dir (string tmp "/steps"))
  (os/mkdir dir)
  (def st (log/open (string dir "/agent.wal")))
  (def seen @[])
  (def s (session/open st "s" {:dir dir :create true :cwd tmp :model "faux"
                              :script @[{:code "1"} {:text "Done."}]
                              :on-event |(when (= ($ :type) :context-usage)
                                           (array/push seen (map |(get-in $ [:message :role])
                                                                 (filter |(= ($ :type) "message") (session/transcript-rows st "s")))))}))
  (session/turn st s "go")
  (session/close s)
  (is= @[@["user" "assistant"] @["user" "assistant" "toolResult" "assistant"]] seen)
  (log/close st))

(deftest a-revived-daemon-continues-an-interrupted-turn-and-settles-an-answered-one
  (def dir (string tmp "/daemon"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (def started (transcript/now-ms))
  (each [id rows] [["s1" [{:role "user" :content "deploy it"}
                          {:role "assistant" :stopReason "toolUse" :content [{:type "toolCall" :id "call-1" :name "eval" :arguments {:code `(bash "make deploy")`}}]}]]
                   ["s2" [{:role "user" :content "say hi"}
                          {:role "assistant" :stopReason "stop" :content [{:type "text" :text "hi"}]}]]]
    (def e (runtime/open-session rt id {:create true :cwd tmp :model "faux" :script @[]}))
    # What the dead daemon saved of the turn it was running, after picking it up.
    (var parent (transcript/leaf (session/transcript-rows (rt :store) id)))
    (eachp [i m] rows
      (def entry (string id "-" i))
      (session/append-line (rt :store) id (transcript/line {:type "message" :id entry :parentId parent
                                                            :timestamp (transcript/iso-time (inc started)) :message m}))
      (set parent entry))
    (log/put-key (rt :store) (string "task/t-" id) {:id (string "t-" id) :session id :kind "prompt" :text (get-in rows [0 :content])
                                                    :status "running" :attempts 1 :at (os/time) :pickedUpMs started})
    (lanes/stop (e :lane))
    (session/close (e :session)))
  (tm/shutdown (rt :telemetry))
  (log/close (rt :store))
  (def rt2 (runtime/make-runtime dir))
  (defer (runtime/shutdown rt2)
    (is= @["s1"] (runtime/revive rt2 {:model "faux" :script @[{:text "Deployed."}]}))
    # The answered turn is over and nothing of it ran again.
    (is= "done" ((runtime/task rt2 "t-s2") :status))
    # The interrupted one: its call answered, then the notice, then the model's answer.
    (is= ["done" "Deployed."] (let [t (runtime/wait-task rt2 "t-s1" 30)] [(t :status) (get-in t [:result :text])]))
    (def rows (session/transcript-rows (rt2 :store) "s1"))
    (def texts (keep |(when (= ($ :type) "message")
                        [(get-in $ [:message :role]) (transcript/content-text (get-in $ [:message :content]))])
                     rows))
    (is= 1 (length (filter |(= $ ["user" "deploy it"]) texts)))
    (def result (find |(= (get-in $ [:message :role]) "toolResult") rows))
    (is= ["call-1" {:outcome "unknown"} "s1-1"]
         [(get-in result [:message :toolCallId]) (get-in result [:message :details]) (result :parentId)])
    (is (index-of ["user" revival/turn-interrupted-notice] texts))
    (is= ["assistant" "Deployed."] (last texts))
    # Each death is in the crash log.
    (is= (sort @["the daemon stopped while this session's turn was running; the session was rebuilt from its transcript and the turn continues from what was saved"
                 "the daemon stopped as this session's turn was ending; its answer was already saved, so the session was rebuilt from its transcript and the turn was not started again"])
         (sort (map |($ :error) (filter |(= ($ :kind) "daemon_restart") (log/read-stream (rt2 :store) "crashes")))))))

(deftest a-second-death-under-a-turn-settles-it-and-still-answers-its-calls
  # The turn was picked up twice (a daemon died under it once already).
  (def dir (string tmp "/again"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (def started (transcript/now-ms))
  (each [id rows] [["s3" [{:role "user" :content "deploy it"}
                          {:role "assistant" :stopReason "toolUse" :content [{:type "toolCall" :id "call-3" :name "eval" :arguments {:code `(bash "make deploy")`}}]}]]
                   ["s4" [{:role "user" :content "say hi"}
                          {:role "assistant" :stopReason "stop" :content [{:type "text" :text "hi"}]}]]]
    (def e (runtime/open-session rt id {:create true :cwd tmp :model "faux" :script @[]}))
    (var parent (transcript/leaf (session/transcript-rows (rt :store) id)))
    (eachp [i m] rows
      (def entry (string id "-" i))
      (session/append-line (rt :store) id (transcript/line {:type "message" :id entry :parentId parent
                                                            :timestamp (transcript/iso-time (inc started)) :message m}))
      (set parent entry))
    (log/put-key (rt :store) (string "task/t-" id) {:id (string "t-" id) :session id :kind "prompt" :text "x"
                                                    :status "running" :attempts 2 :at (os/time) :pickedUpMs started})
    (lanes/stop (e :lane))
    (session/close (e :session)))
  (tm/shutdown (rt :telemetry))
  (log/close (rt :store))
  (def rt2 (runtime/make-runtime dir))
  (defer (runtime/shutdown rt2)
    (def again "the daemon stopped again while this session's turn was running; the session was rebuilt from its transcript and the turn was not started again")
    # Rebuilt, not run again: the interrupted turn fails with the death's reason.
    (is= @["s3"] (runtime/revive rt2 {:model "faux" :script @[]}))
    (is= {:status "failed" :error again} (let [t (runtime/task rt2 "t-s3")] {:status (t :status) :error (t :error)}))
    # An answered turn is over whatever came before.
    (is= "done" ((runtime/task rt2 "t-s4") :status))
    (def result (find |(= (get-in $ [:message :role]) "toolResult") (session/transcript-rows (rt2 :store) "s3")))
    (is= ["call-3" {:outcome "unknown"}] [(get-in result [:message :toolCallId]) (get-in result [:message :details])])
    (is (index-of again (map |($ :error) (log/read-stream (rt2 :store) "crashes"))))))

(deftest a-revival-of-imported-rust-tasks-leaves-the-serving-daemons-own-work-alone
  # The Rust daemon's tasks come in while this daemon already serves
  # (runtime/revive's `only`): its own sessions' tasks, a sub-agent's
  # included, are live work, never a dead daemon's.
  (def dir (string tmp "/imported"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (each id ["own" "rust"]
    (def e (runtime/open-session rt id {:create true :cwd tmp :model "faux" :script @[]}))
    (lanes/stop (e :lane))
    (session/close (e :session)))
  (tm/shutdown (rt :telemetry))
  (log/close (rt :store))
  (def rt2 (runtime/make-runtime dir))
  (defer (runtime/shutdown rt2)
    (def st (rt2 :store))
    (log/put-key st "session/kid" (merge (session/record st "own") {:id "kid" :subagentOf "own"}))
    (each t [{:id "t-own" :session "own" :status "running" :pickedUpMs (transcript/now-ms)}
             {:id "t-kid" :session "kid" :status "queued"}
             {:id "t-rust" :session "rust" :status "queued" :source "rust-daemon"}]
      (log/put-key st (string "task/" (t :id)) (merge {:kind "prompt" :text "go" :attempts 0 :at (os/time)} t)))
    (is= @["rust"] (runtime/revive rt2 {:model "faux" :script @[{:text "ok"}]} @["own" "rust"]))
    (is= ["running" "queued" "done"]
         [((runtime/task rt2 "t-own") :status) ((runtime/task rt2 "t-kid") :status)
          ((runtime/wait-task rt2 "t-rust" 30) :status)])
    (is= @[] (log/read-stream st "crashes"))))

(deftest a-revived-rust-notice-turn-counts-the-programs-the-import-reaped
  # A Rust notice turn (an empty prompt: its inbox row starts it) died under
  # a call; the import stopped one program the Rust daemon's journal listed.
  (def dir (string tmp "/rust-open"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defer (runtime/shutdown rt)
    (def st (rt :store))
    (def started (transcript/now-ms))
    (runtime/open-session rt "r1" {:create true :cwd tmp :model "faux" :script @[]})
    (runtime/stop-session rt "r1")
    (var parent (transcript/leaf (session/transcript-rows st "r1")))
    (eachp [i row] [{:type "custom_message" :customType revival/rust-notice-type :content "hold on" :display true}
                    {:type "message" :message {:role "assistant" :stopReason "toolUse"
                                               :content [{:type "toolCall" :id "call-r" :name "eval" :arguments {:code `(bash "/bin/sleep 600 &")`}}]}}]
      (def entry (string "r1-" i))
      (session/append-line st "r1" (transcript/line (merge row {:id entry :parentId parent :timestamp (transcript/iso-time (inc started))})))
      (set parent entry))
    (log/put-key st "task/t-r1" {:id "t-r1" :session "r1" :kind "steer" :text "" :status "running" :attempts 1
                                 :at (os/time) :pickedUpMs started :source "rust-daemon"})
    (log/put-key st (revival/rust-reaped-key "r1") {:count 1})
    (is= @["r1"] (runtime/revive rt {:model "faux" :script @[{:text "Picked up."}]} @["r1"]))
    (is= ["done" "Picked up."] (let [t (runtime/wait-task rt "t-r1" 30)] [(t :status) (get-in t [:result :text])]))
    (def result (find |(= (get-in $ [:message :role]) "toolResult") (session/transcript-rows st "r1")))
    (is= ["call-r" "r1-1" true]
         [(get-in result [:message :toolCallId]) (result :parentId)
          (truthy? (string/find "1 program the session's commands left running was stopped with the session"
                                (transcript/content-text (get-in result [:message :content]))))])
    (is= nil (log/get-key st (revival/rust-reaped-key "r1")))))

(deftest a-rust-reaped-count-no-turn-continues-is-not-left-for-a-later-revival
  # The Rust notice turn's inbox row was not saved: the turn is failed and
  # no session opens, so the import's count names nothing now and must not
  # be added to a later death's notice.
  (def dir (string tmp "/rust-unstarted"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir))
  (defer (runtime/shutdown rt)
    (def st (rt :store))
    (runtime/open-session rt "r2" {:create true :cwd tmp :model "faux" :script @[]})
    (runtime/stop-session rt "r2")
    (log/put-key st "task/t-r2" {:id "t-r2" :session "r2" :kind "steer" :text "" :status "running" :attempts 1
                                 :at (os/time) :pickedUpMs (transcript/now-ms) :source "rust-daemon"})
    (log/put-key st (revival/rust-reaped-key "r2") {:count 2})
    (is= @[] (runtime/revive rt {:model "faux" :script @[]} @["r2"]))
    (is= ["failed" nil] [((runtime/task rt "t-r2") :status) (log/get-key st (revival/rust-reaped-key "r2"))])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
