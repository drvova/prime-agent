# The agents view's session controls on the daemon (pa-runtime's
# `daemon/handlers/agent_controls.rs` and `subagents/controls.rs`, pa-core's
# `session_engine::agent_controls`):
#
#   agent_messages {id}          {:paused}: whether agent messages reach it
#   agent_messages.pause {id}    {:paused true}: every agent message
#     delivered to the session (`session.send`) is refused with "Agent
#     messaging is paused" until it resumes
#   agent_messages.resume {id}   {:paused false}
#   agent_messages.clear {id}    takes the agent messages queued for the
#     session out (client prompts stay): {:steering [prompt] :followUp
#     [prompt]}, each in queue order; nothing is bounced
#   session.clear_queue {id}     the whole queue: the client's queued input
#     and the agent messages, {:steering :followUp} with the client's
#     prompts first in each; each agent message a session the runtime runs
#     sent is bounced to it as a steer (`bounce-text`), a bounce that fails
#     logged, never the call's failure (pa-runtime's
#     `clear_and_bounce_agent_messages`)
#   session.rlm_max_depth {id}   {:maxDepth :source}: how deep the
#     session's sub-agents may nest and where that comes from ("chat",
#     "inherited", "global", "env" or "default"; src/session.janet `open`)
#   session.set_rlm_max_depth {id maxDepth global?}  the session's bound
#     becomes maxDepth, kept as its rlm_max_depth_state row (a chat
#     override, read again when it opens); with global, the `rlmMaxDepth`
#     setting too. {:maxDepth :source "chat" :globalSaved} and :globalError
#     when the settings write failed (never the call's failure)
#   session.cancel_child {id childId}  the child's roster row once it is
#     cancelled (its cells and its own children too); a settled child is
#     answered as it is
#   session.delete_child {id childId}  deletes a settled direct child: its
#     name is free again among the session's children, its ledger row goes
#     and its display file reads "deleted". {:deleted true}; {:deleted false
#     :reason "running"} for one with live work; {:deleted false} for no
#     such child
#
# The pause is the open session's, in memory: a session opened again starts
# unpaused.

(import ../engine/family :as family)
(import ../session :as session)
(import ../settings :as settings)
(import ../catalog :as catalog)
(import ../boot_import :as boot-import)
(import ../types :as types)
(import ./entries :as entries)
(import ./lanes :as lanes)
(import ./runtime :as runtime)

(def paused-refusal "The refusal a paused session's deliveries get." "Agent messaging is paused")

(def depth-refusal "set_rlm_max_depth's refusal of a maxDepth that is not a count." "RLM max depth must be a non-negative integer.")

(def message-max-chars "The most characters a bounce notice holds (pa-core's DEFAULT_AGENT_MESSAGE_MAX_CHARS)." 16384)

(defn- entry-of [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (or (entries/live rt id) (errorf "no open session %s" id)))

(defn paused?
  "Whether agent messages to open session `id` are paused."
  [rt id]
  (truthy? (get-in rt [:sessions id :messages-paused])))

(defn deliver
  ```Deliver `message` to saved session `id` as a task of `kind` ("steer" or
  "follow-up"), opening (waking) it when it is not open; refused while its
  agent messages are paused. With :from (the sending session) the task is an
  agent message (lanes/submit), bounced to it if a queue clear takes it.
  Returns {:task :busy :woken}.```
  [rt id message kind &named from env]
  (boot-import/await (rt :boot-import) id)
  (unless (session/record (rt :store) id) (errorf "Unknown active session: %s" id))
  (when (paused? rt id) (error paused-refusal))
  (def woken (nil? (get-in rt [:sessions id])))
  (def lane ((runtime/open-session rt id {:env (or env {})}) :lane))
  (def busy (truthy? (or (lane :running) (not (empty? (lane :queue))))))
  (def text (if from (string "[message from agent " from "]\n" message) message))
  {:task (runtime/prompt rt id text kind :agent-message {:from from :message message})
   :busy busy :woken woken})

(defn bounce-text
  ```The notice a sender gets for its agent message `message` a queue clear
  of session `receiver` (its name or id) took out (pa-core's
  `cleared_agent_message_bounce_text`): the receiver cut to leave room for
  the notice, the message to fit message-max-chars.```
  [receiver message]
  (def opening "Your agent message was cleared from ")
  (def ending "'s queue before delivery: ")
  (def prefix (string opening (string/slice receiver 0 (min (length receiver)
                                                            (max 0 (- message-max-chars (length opening) (length ending)))))
                      ending))
  (string prefix (string/slice message 0 (min (length message) (max 0 (- message-max-chars (length prefix)))))))

(defn- cleared
  ```Take session `id`'s queued tasks that satisfy `take?` out; with
  `bounce` each agent message an open session sent goes back to it.
  {:steering :followUp} of their prompts, the client's input before the
  agent messages in each.```
  [rt id take? &named bounce]
  (def entry (entries/live rt id))
  (def taken (lanes/withdraw-all (entry :lane) take?))
  (when bounce
    (def receiver (or (get (catalog/info (rt :store) id) :name) id))
    (each t taken
      (when-let [from (get-in t [:agent-message :from])
                 _ (get-in rt [:sessions from])]
        (def [ok err] (protect (deliver rt from (bounce-text receiver (get-in t [:agent-message :message])) "steer")))
        (unless ok
          (types/scope-log (get-in entry [:session :scope]) :error
                           (string "a cleared agent message's bounce to " from " failed: " err))))))
  (def ordered [;(filter |(nil? ($ :agent-message)) taken) ;(filter |($ :agent-message) taken)])
  {:steering (map |($ :text) (filter |(= ($ :kind) "steer") ordered))
   :followUp (map |($ :text) (filter |(not= ($ :kind) "steer") ordered))})

(def methods
  "The agents view's control methods."
  @{"agent_messages" (fn [rt conn p] {:paused (paused? rt ((entry-of rt p) :id))})
    "agent_messages.pause" (fn [rt conn p] (put (entry-of rt p) :messages-paused true) {:paused true})
    "agent_messages.resume" (fn [rt conn p] (put (entry-of rt p) :messages-paused false) {:paused false})
    "agent_messages.clear" (fn [rt conn p] (cleared rt ((entry-of rt p) :id) |($ :agent-message)))
    "session.clear_queue" (fn [rt conn p] (cleared rt ((entry-of rt p) :id) nil :bounce true))
    "session.rlm_max_depth"
    (fn [rt conn p]
      (def s ((entry-of rt p) :session))
      {:maxDepth (get-in s [:family :max-depth]) :source (s :depth-source)})
    "session.set_rlm_max_depth"
    (fn [rt conn p]
      (def depth (p :maxDepth))
      (unless (nat? depth) (error depth-refusal))
      (def s ((entry-of rt p) :session))
      (put (s :family) :max-depth depth)
      (put s :depth-source "chat")
      (array/push (s :custom-entries) {:customType session/rlm-depth-type :data {:maxDepth depth}})
      (session/save-new-messages (rt :store) s)
      (def global (when (p :global)
                    (protect (settings/set-global (settings/open (rt :dir) :cwd ((s :scope) :cwd)) "rlmMaxDepth" depth))))
      (merge {:maxDepth depth :source "chat" :globalSaved (truthy? (and global (global 0)))}
             (if (and global (not (global 0))) {:globalError (string (global 1))} {})))
    "session.cancel_child"
    (fn [rt conn p]
      (def fam (get-in (entry-of rt p) [:session :family]))
      (def child (or (p :childId) (error "childId is required")))
      (def r (family/family-call nil fam nil nil "agent.cancel" {:id child}))
      (merge r {:status (string (r :status))}))
    "session.delete_child"
    (fn [rt conn p]
      (family/family-call nil (get-in (entry-of rt p) [:session :family]) nil nil "agent.delete"
                          {:id (or (p :childId) (error "childId is required"))}))})
