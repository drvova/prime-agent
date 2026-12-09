# The TUI's remaining items, pure: reconnecting after the daemon's death.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/chat :as chat)
(import ../src/tui/reconnect :as reconnect)
(import ../src/tui/layout :as layout)
(import ../src/tui/screens :as screens)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-rest-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- attached [&opt info]
  (def a (app/make (merge {:cwd tmp :model "faux" :env {}} (or info {}))))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  a)
(defn- notices [a] (seq [e :in (get-in a [:chat :entries]) :when (= (e :kind) :notice)] [(e :text) (e :role)]))

# ------------------------------------------------------------------
# Reconnecting

(deftest a-recovery-backs-off-doubling-to-its-cap-and-asks-for-a-daemon-once
  (def r (reconnect/start 100 5000))
  (is= [101 1] [(r :next) (r :delay)])
  (def steps (seq [_ :range [0 5]] (reconnect/back-off r 200) (r :delay)))
  (is= @[2 4 8 10 10] steps)
  (is= [true nil] [(reconnect/launch? r) (reconnect/launch? r)])
  (is= [false true] [(reconnect/expired? r 700) (reconnect/expired? r 701)]))

(deftest the-reconnect-banner-is-version-honest
  (is= @[["Daemon reconnected" :text]
         ["Daemon restarted (v1.2.3) - reconnected" :text]
         ["Daemon restarted (v1.3.0), this window still runs v1.2.3 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.3), this window still runs v1.2.3-beta.1 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.3-beta.2), this window still runs v1.2.3-beta.1 - restart the window to pick up the update." :warning]
         ["Daemon restarted (v1.2.2), this window runs v1.2.3." :text]
         ["Daemon restarted (v1.2.3-beta.1), this window runs v1.2.3." :text]]
       (map |(reconnect/banner ;$) [[nil "1.2.3"] ["1.2.3" "1.2.3"] ["1.3.0" "1.2.3"] ["1.2.3" "1.2.3-beta.1"]
                                    ["1.2.3-beta.2" "1.2.3-beta.1"] ["1.2.2" "1.2.3"] ["1.2.3-beta.1" "1.2.3"]])))

(deftest a-reconnect-reports-only-the-session-fault-it-follows
  (def crash {:at 1000 :kind "daemon_restart" :error "The daemon hosting this session stopped"})
  (is= @[["Session interrupted by a daemon restart: The daemon hosting this session stopped" :warning] nil nil]
       @[(reconnect/crash-row crash 1000 1010)
         # Recorded before the connection was lost: shown when it happened.
         (reconnect/crash-row crash 1005 1010)
         # Older than the report window.
         (reconnect/crash-row crash 1000 (+ 1001 reconnect/last-crash-window))]))

(deftest a-lost-window-keeps-its-editor-and-runs-what-was-typed-once-reattached
  (def a (attached))
  (app/stream-event a {:event "backfilled" :sub "faults/crashed" :through_seq 7})
  (app/lose-connection a)
  (is= ["the daemon connection closed — reconnecting…" :warning] (last (notices a)))
  (press a "h" "i" "enter")
  (is= @[] (app/take-effects a))
  (app/reattach a "s1" {:model "faux" :messages [] :lastEventSequence 3
                        :lastCrash {:at 1000 :kind "daemon_restart" :error "The daemon hosting this session stopped"}}
                {:version "0.1.0" :lastDeath {:at 0 :exitCode 137 :consecutive 1 :gaveUp false}} "0.1.0" 1000 1001)
  (def effects (app/take-effects a))
  # The stored fault topics are replayed after the last stored event seen.
  (is= @[[:call "subscribe" {:topic "agent/s1/crashed" :sub "faults/crashed" :since {:after 7}} :silent]
         [:call "subscribe" {:topic "agent/s1/recovered" :sub "faults/recovered" :since {:after 7}} :silent]
         [:call "subscribe" {:topic "agent/s1/failed" :sub "faults/failed" :since {:after 7}} :silent]]
       (filter |(and (= ($ 1) "subscribe") (string/find "faults" (get-in $ [2 :sub] ""))) effects))
  (is (find |(= $ [:prompt "hi"]) effects))
  (is= @[["Daemon restarted (v0.1.0) - reconnected" :text]
         ["The Prime Agent daemon was killed by signal 9 (SIGKILL) at 1970-01-01T00:00:00.000Z. It was restarted automatically; a turn that was running is reported in its session." :warning]
         ["Session interrupted by a daemon restart: The daemon hosting this session stopped" :warning]]
       (notices a))
  # A replayed fault is its row; after the marker, the live copy is the stream's.
  (app/stream-event a {:event "agent/s1/crashed" :sub "faults/crashed" :seq 8 :data {:kind "kernel" :error "boom"}})
  (app/stream-event a {:event "backfilled" :sub "faults/crashed" :through_seq 8})
  (app/stream-event a {:event "agent/s1/crashed" :sub "faults/crashed" :seq 9 :data {:kind "kernel" :error "again"}})
  (is= ["Session crashed (kernel): boom — the session is being rebuilt from its transcript." :error] (last (notices a)))
  (is= 9 (a :last-seq)))

# ------------------------------------------------------------------
# The question panel

(defn- frame-text [a cols rows]
  (def scr (layout/frame a cols rows))
  (string/join (map (fn [row] (string/trimr (string/join (map first row)))) (scr :cells)) "\n"))

(deftest a-question-open-before-the-attach-is-shown-from-its-answer
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (def [_ method params tag] (find |(= ($ 1) "session.attach") (app/take-effects a)))
  (app/reply a tag true {:openQuestion "q3" :question {:questionId "q3" :question "Keep going?" :choices ["yes" "no"]}})
  (is= ["q3" "question"] [(get-in a [:question :questionId]) ((screens/top a) :name)]))

(deftest a-timed-question-counts-down-to-its-deadline
  (def a (attached))
  (app/event a {:type "question_open" :questionId "q1" :question "Ship?" :choices ["yes" "no"] :default "no"
                :timeout 30 :expiresAt 100000})
  (put a :now-ms 88500)
  (is (string/find "Continues with no in 12s" (frame-text a 80 24)))
  (put a :now-ms 99999)
  (is (string/find "Continues with no in 1s" (frame-text a 80 24))))

(report)
