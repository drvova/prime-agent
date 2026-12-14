# runtime_daemon_e2e's agents-view controls against the Janet daemon:
# acp_calls.rs's queue clear bouncing the agent messages to their senders
# (a bounce that fails never fails the clear), agent_controls.rs's clear
# (agent messages only, the client's prompts stay, nothing bounced)
# and its depth bound (status, a chat override kept as a row, a global one
# written to the settings, a refused maxDepth), and spawn_gates.rs's read of
# a child's system prompt (`session.system_prompt`).
(use ./harness)
(use ./daemon_bed)
(import ../src/std/json :as json)
(import ../src/runtime/agent_controls :as agent-controls)

(defn publish [call sid text &opt kind]
  (call "publish" {:topic (string "agent/" sid "/input") :data {:text text :kind (or kind "prompt")}}))

(defn create [call work script &opt env]
  ((call "session.create" {:cwd work :model "faux" :script script :env (or env {})}) :id))

(defn held
  "A session in work dir `work` whose first turn holds in its cell (until <work>/go), its cell seen running."
  [c call work script]
  (def sid (create call work script))
  (call "subscribe" {:topic (string "agent/" sid "/stream")})
  (publish call sid "wait")
  (frames-until c |(= "toolcall_end" (stream-type $)))
  sid)

(deftest a-queue-clear-bounces-the-agent-messages-to-their-senders
  (with-daemon [c call dir "bounce"]
    (def work (fresh-dir "bounce-work"))
    (def sender (create call (fresh-dir "bounce-sender") [{:text "bounce seen"}]))
    (def receiver (held c call work [{:code hold} {:text "released"}]))
    (def sent (call "session.send" {:id receiver :from sender :message "dropped"}))
    (publish call receiver "queued prompt")
    (def cleared (call "session.clear_queue" {:id receiver}))
    # The bounce wakes the idle sender: its turn runs over the notice.
    (wait-for |(index-of "bounce seen" (map last (conversation call sender))) "the bounce's turn")
    (is= ["queued" {:steering [(string "[message from agent " sender "]\ndropped")] :followUp ["queued prompt"]}
          ["user" (string "Your agent message was cleared from " receiver "'s queue before delivery: dropped")]]
         [(sent :deliveryStatus) cleared (first (conversation call sender))])
    (spit (string work "/go") "")))

(deftest a-bounce-that-fails-leaves-the-queue-clear-answered
  # A paused sender refuses its bounce: the clear still answers, the
  # failure only logged (clear_and_bounce_agent_messages).
  (with-daemon [c call dir "bounce-refused"]
    (def work (fresh-dir "bounce-refused-work"))
    (def sender (create call (fresh-dir "bounce-refused-sender") [{:text "unused"}]))
    (def receiver (held c call work [{:code hold} {:text "released"}]))
    (call "session.send" {:id receiver :from sender :message "dropped"})
    (call "agent_messages.pause" {:id sender})
    (is= {:steering [(string "[message from agent " sender "]\ndropped")] :followUp []}
         (call "session.clear_queue" {:id receiver}))
    (spit (string work "/go") "")))

(deftest an-agent-message-clear-takes-only-the-agent-messages
  (with-daemon [c call dir "clear"]
    (def work (fresh-dir "clear-work"))
    (def sid (held c call work [{:code hold} {:text "held"}]))
    (publish call sid "client follow-up" "follow-up")
    # The message an open session sent is taken too, and not bounced to it
    # (only a queue clear bounces).
    (def sender (create call (fresh-dir "clear-sender") [{:text "a bounce turn"}]))
    (def sent (call "session.send" {:id sid :from sender :message "behind the turn"}))
    (is= ["queued" {:steering [(string "[message from agent " sender "]\nbehind the turn")] :followUp []}
          {:steering [] :followUp ["client follow-up"] :running true :parked false}
          {:steering [] :followUp [] :running false :parked false}]
         [(sent :deliveryStatus) (call "agent_messages.clear" {:id sid}) (call "session.queue" {:id sid})
          (call "session.queue" {:id sender})])
    (spit (string work "/go") "")
    (call "session.wait_idle" {:id sid :timeout 20})
    (is= @[] (conversation call sender))
    (is= {:steering [] :followUp []} (call "agent_messages.clear" {:id sid}))))

(deftest the-depth-bound-answers-is-kept-and-written-globally
  (with-daemon [c call dir "depth"]
    (def work (fresh-dir "depth-work"))
    (def sid (create call work [{:text "unused"}]))
    (def answers @[(call "session.rlm_max_depth" {:id sid})
                   (call "session.set_rlm_max_depth" {:id sid :maxDepth 2})
                   (call "session.rlm_max_depth" {:id sid})
                   (call "session.set_rlm_max_depth" {:id sid :maxDepth 4 :global true})
                   (call "session.rlm_max_depth" {:id sid})])
    (def refused (try (call "session.set_rlm_max_depth" {:id sid :maxDepth -1}) ([e] e)))
    (is= @[{:maxDepth 3 :source "default"}
           {:maxDepth 2 :source "chat" :globalSaved false}
           {:maxDepth 2 :source "chat"}
           {:maxDepth 4 :source "chat" :globalSaved true}
           {:maxDepth 4 :source "chat"}]
         answers)
    (is (string/find agent-controls/depth-refusal (string refused)) refused)
    (is= 4 ((json/decode (slurp (string dir "/settings.json"))) :rlmMaxDepth))
    # The chat override is the session's row: opened again, it holds.
    (call "session.stop" {:id sid})
    (call "session.open" {:id sid})
    (is= {:maxDepth 4 :source "chat"} (call "session.rlm_max_depth" {:id sid}))
    # A new session reads the global setting.
    (def other (create call work [{:text "unused"}]))
    (is= {:maxDepth 4 :source "global"} (call "session.rlm_max_depth" {:id other}))))

(deftest a-depth-bound-of-one-refuses-a-grandchild
  # The child inherits its parent's bound, so its own spawn is refused.
  (with-daemon [c call dir "depth-one"]
    (def work (fresh-dir "depth-one-work"))
    (def sid (create call work [{:code `(rlm-spawn "go deeper" :name "kid")`} {:text "done"}]
                     {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:code `(rlm-spawn "deeper still")`} {:text "kid done"}])}))
    (call "session.set_rlm_max_depth" {:id sid :maxDepth 1})
    (call "task.wait" {:id ((publish call sid "spawn") :task) :timeout 20})
    (def kid ((first (call "session.children" {:id sid})) :id))
    (is= [{:maxDepth 1 :source "inherited"} "error: rlm-spawn: sub-agents may nest at most 1 deep"]
         [(call "session.rlm_max_depth" {:id kid})
          (get (find |(string/has-prefix? "error:" (get $ :text "")) (call "session.messages" {:id kid})) :text)])))

(deftest a-childs-system-prompt-is-read-from-its-session
  # spawn_gates.rs: a child started in a directory of its own has that
  # directory's project context in its system prompt, not its parent's.
  (with-daemon [c call dir "system-prompt"]
    (def root (fresh-dir "system-prompt-work"))
    (each [d text] [["main" "SPAWN_CWD_PARENT_CONTEXT"] ["project" "SPAWN_CWD_CONTEXT"]]
      (os/mkdir (string root "/" d))
      (spit (string root "/" d "/AGENTS.md") text))
    (def sid (create call (string root "/main")
                     [{:code `(rlm-spawn "ship the lane" :name "worker-cwd" :cwd "../project")`} {:text "ok"}]
                     {"PRIME_AGENT_FAUX_CHILD_SCRIPT" (json/encode-string [{:text "child answer"}])}))
    (call "task.wait" {:id ((publish call sid "delegate") :task) :timeout 20})
    (def kid ((first (call "session.children" {:id sid})) :id))
    (def prompt ((call "session.system_prompt" {:id kid}) :systemPrompt))
    (is= [true false] [(truthy? (string/find "SPAWN_CWD_CONTEXT" prompt))
                       (truthy? (string/find "SPAWN_CWD_PARENT_CONTEXT" prompt))])))

(remove-root)
(report)
