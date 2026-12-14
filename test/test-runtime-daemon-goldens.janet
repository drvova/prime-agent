# runtime_daemon_e2e's goldens.rs against the Janet daemon: pa-tui's five
# inbound recordings (crates/pa-tui/tests/goldens/inbound, driven again from
# crates/pa-cli/tests/fixtures/inbound_goldens/<name>.json: its faux script,
# its steps and its seed) run on a real daemon, and what the daemon sends
# over the connection drives the Janet TUI as a connected window does: the
# app attaches from `session.snapshot`, its prompts and commands go out as
# its effects ask, and every frame the daemon sends is folded in. The
# scripts are the recordings' in the Janet kernel's forms (the eval cell is
# Janet; the subagent's is `rlm-spawn`, which waits for the child). The frame the
# app ends on, 100 x 30 with times of day read `##:##`, must hold the
# conversation pa-tui's frame shows and match the committed frame under
# test/goldens/daemon-inbound/ (BLESS=1 rewrites them); where the daemon and
# the recordings' replay (test-tui-goldens) put a frame differently, the two
# committed frames show it.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/json :as json)
(import ../src/tui/app :as app)
(import ../src/tui/editor :as editor)
(import ../src/tui/layout :as layout)

(def- frames "test/goldens/daemon-inbound")

(defn- perform
  "Run the app's effects on the daemon connection, as the TUI's run loop does, until none is left."
  [a call sid]
  (while (def es (let [es (app/take-effects a)] (unless (empty? es) es)))
    (each e es
      (match e
        [:call method params tag] (let [[ok r] (protect (call method (merge {:id sid} params)))] (app/reply a tag ok r))
        [:prompt text kind] (call "session.prompt" {:id sid :text text :kind kind})
        [:prompt text] (call "session.prompt" {:id sid :text text})
        _ nil))))

(defn- pump
  "Fold the daemon's frames into the app until one satisfies `done?`."
  [a c call sid done?]
  (each f (frames-until c done?)
    (app/stream-event a f)
    (perform a call sid)))

(defn- typed
  "Type `text` into the app's editor and submit it."
  [a call sid text]
  (editor/set-text (a :editor) text)
  (app/submit a)
  (perform a call sid))

(defn- attached
  ```A window on session `sid`: its stream followed, then attached from its
  snapshot, with the older pages a window scrolled back reads ahead of its
  rows (transcript.page).```
  [c call sid]
  (def a (app/make {:cwd "/tmp/pa-golden/project" :model "faux-1" :env {}}))
  (call "subscribe" {:topic (string "agent/" sid "/stream")})
  (def snap (call "session.snapshot" {:id sid :shape "attach"}))
  (var older @[])
  (var more (snap :hasMore))
  (while more
    (def pg (call "transcript.page" {:id sid :before (get-in (or (first older) (first (snap :messages))) [:entryId]) :limit 100}))
    (set older (array/concat @[] (pg :messages) older))
    (set more (pg :hasMore)))
  (app/attach a sid (merge snap {:messages [;older ;(snap :messages)]}))
  (perform a call sid)
  a)

(defn- turn-end? [f] (= "agent_end" (stream-type f)))

(defn- frame-text
  ```App `a`'s frame at 100 x 30 as text, times of day as ##:##, and the
  context reading's and the run summary's tenths of a thousand as # (the system prompt names the
  built-in skills by their path, so the estimate moves with the checkout's
  location).```
  [a]
  (def scr (layout/frame a 100 30))
  (def text (string/join (map (fn [row] (string/trimr (string/join (map first row)))) (scr :cells)) "\n"))
  (string (peg/replace-all ~(* (range "02") (range "09") ":" (range "05") (range "09"))
                           "##:##"
                           (peg/replace-all ~(* (<- (* (? "~") (some (range "09")) ".")) (range "09") (<- (+ "k/" "k tokens"))) (fn [_ a b] (string a "#" b)) text))))

(defn- seed
  ```goldens.rs's attach_paging seed: the recording's header and `turns`
  question and answer pairs (u0001/a0001, ...), under agent dir `dir`'s
  sessions.```
  [dir cwd id turns]
  (def created "2026-11-25T00:20:06.103Z")
  (def rows @[{:type "session" :version 3 :id id :timestamp created :cwd cwd}
              {:type "model_change" :id "seedmodl" :parentId :null :timestamp created :provider "faux" :modelId "faux"}
              {:type "thinking_level_change" :id "seedthnk" :parentId "seedmodl" :timestamp created :thinkingLevel "off"}])
  (var parent "seedthnk")
  (var ms 1795566006212)
  (for turn 1 (inc turns)
    (def [u r] [(string/format "u%04d" turn) (string/format "a%04d" turn)])
    (array/push rows {:type "message" :id u :parentId parent :timestamp created
                      :message {:role "user" :content [{:type "text" :text (string/format "q%03d asked" turn)}] :timestamp ms}})
    (array/push rows {:type "message" :id r :parentId u :timestamp created
                      :message {:role "assistant" :content [{:type "text" :text (string/format "answer %03d" turn)}]
                                :api "faux" :provider "faux" :model "faux" :stopReason "stop" :timestamp (inc ms)
                                :usage {:input 1 :output 1 :cacheRead 0 :cacheWrite 0 :totalTokens 2
                                        :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0 :total 0}}}})
    (set parent r)
    (+= ms 2))
  (os/mkdir (string dir "/sessions"))
  (spit (string dir "/sessions/" id ".jsonl") (string (string/join (map json/encode rows) "\n") "\n")))

(def- scenarios
  ```Each recording's run on the daemon (fn [c call dir] app), and the lines
  of pa-tui's frame the Janet frame holds too.```
  {"prompt_stream"
   [(fn [c call dir]
      (def sid ((call "session.create" {:cwd root :model "faux"
                                        :script [{:text "Hello! I stream this answer in small pieces so the client sees several message updates before the turn ends."}]}) :id))
      (def a (attached c call sid))
      (typed a call sid "hello")
      (pump a c call sid turn-end?)
      a)
    ["hello" "Hello! I stream this answer in small pieces so the client sees several message updates"]]
   "eval_cell"
   [(fn [c call dir]
      (def sid ((call "session.create" {:cwd root :model "faux"
                                        :script [{:code "(def answer (+ 40 2))\n(print answer)\nanswer"}
                                                 {:text "The cell computed 42."}]}) :id))
      (def a (attached c call sid))
      (typed a call sid "compute it")
      (pump a c call sid turn-end?)
      a)
    ["compute it" "The cell computed 42."]]
   "compaction"
   [(fn [c call dir]
      (spit (string dir "/settings.json") (json/encode {:compaction {:keepRecentTokens 1} :enableBuiltinSkills false}))
      (def sid ((call "session.create" {:cwd root :model "faux"
                                        :script [{:text "First answer, long enough to be worth compacting later on."}
                                                 {:text "Second answer, so the history has an older turn to summarize."}
                                                 {:text "## Summary\nThe user greeted the agent and got a first answer."}]}) :id))
      (def a (attached c call sid))
      (typed a call sid "hi")
      (pump a c call sid turn-end?)
      (typed a call sid "and again")
      (pump a c call sid turn-end?)
      (typed a call sid "/compact")
      a)
    ["and again" "compacted"]]
   "attach_paging"
   [(fn [c call dir]
      (def sid "01a21012-ef57-724d-ac04-3e4bd2df1794")
      (seed dir root sid 260)
      (call "sessions.import" {})
      (call "session.open" {:id sid})
      (def a (attached c call sid))
      (app/key a "alt+shift+up")
      a)
    ["answer 003" "q004 asked"]]
   "subagent_roster"
   [(fn [c call dir]
      (def sid ((call "session.create" {:cwd root :model "faux"
                                        :env {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode [{:text "hello from alpha"}])}
                                        :script [{:code `(rlm-spawn "say hello" :name "alpha")`}
                                                 {:text "alpha reported back."}
                                                 {:text "noted"}]}) :id))
      (def a (attached c call sid))
      (typed a call sid "spawn a helper")
      (pump a c call sid turn-end?)
      a)
    ["spawn a helper" "alpha reported back."]]})

(eachp [name [run lines]] scenarios
  (deftest (string "the-" name "-recording-replays-on-the-daemon-to-its-frame")
    (with-daemon [c call dir (string "golden-" name)]
      # The built-in skills are listed in the prompt by their paths under the
      # checkout, so the context estimate a frame shows would depend on where
      # the checkout is: the recordings run without them.
      (spit (string dir "/settings.json") (json/encode {:enableBuiltinSkills false}))
      (def text (frame-text (run c call dir)))
      (each l lines (is (string/find l text) (string name " lacks " l ":\n" text)))
      (def path (string frames "/" name ".frame.txt"))
      (if (os/getenv "BLESS")
        (do (os/mkdir frames) (spit path (string text "\n")))
        (is= (string/trimr (slurp path)) text)))))

(remove-root)
(report)
