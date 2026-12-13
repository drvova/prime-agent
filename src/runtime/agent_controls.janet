# The agents view's session controls on the daemon (pa-runtime's
# `daemon/handlers/agent_controls.rs` and `subagents/controls.rs`, pa-core's
# `session_engine::agent_controls`):
#
#   agent_messages {id}          {:paused}: whether agent messages reach it
#   agent_messages.pause {id}    {:paused true}: every agent message
#     delivered to the session (`session.send`) is refused with "Agent
#     messaging is paused" until it resumes
#   agent_messages.resume {id}   {:paused false}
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
(import ./entries :as entries)

(def paused-refusal "The refusal a paused session's deliveries get." "Agent messaging is paused")

(defn- entry-of [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (or (entries/live rt id) (errorf "no open session %s" id)))

(defn paused?
  "Whether agent messages to open session `id` are paused."
  [rt id]
  (truthy? (get-in rt [:sessions id :messages-paused])))

(def methods
  "The agents view's control methods."
  @{"agent_messages" (fn [rt conn p] {:paused (paused? rt ((entry-of rt p) :id))})
    "agent_messages.pause" (fn [rt conn p] (put (entry-of rt p) :messages-paused true) {:paused true})
    "agent_messages.resume" (fn [rt conn p] (put (entry-of rt p) :messages-paused false) {:paused false})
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
