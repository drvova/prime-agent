# The context window's breakdown on the daemon (pa-tui's context view asks
# `get_context_breakdown`; here `session.context_breakdown {id}`): what fills
# an open session's context and where compaction stands.
#
#   {:model :window :tokens :percent
#    :categories {:system :user :assistant :results}  token estimates
#    :messages n :autoCompact bool :compactThreshold share
#    :edits {:enabled :dropped [handles] :notes {handle note}}}
#
# Tokens are the engine's estimate (compaction/estimate-tokens, bytes / 4),
# the same reading the stream's contextUsage carries.

(import ../compaction :as compaction)
(import ../ai/models :as models)
(import ../engine/context-edits :as context-edits)

(def methods
  "The context breakdown method."
  @{"session.context_breakdown"
    (fn [rt conn p]
      (def id (or (p :id) (error "missing parameter id")))
      (def s (or (get-in rt [:sessions id :session]) (errorf "no open session %s" id)))
      (def msgs (s :messages))
      (defn of-role [role] (compaction/estimate-tokens (filter |(= ($ :role) role) msgs)))
      (def window (get (try (models/find-model (s :model-id)) ([_] nil)) :context))
      (def tokens (compaction/estimate-tokens msgs (s :system)))
      {:model (s :model-id) :window window :tokens tokens
       :percent (when window (* 100 (/ tokens window)))
       :categories {:system (compaction/estimate-tokens [] (s :system))
                    :user (of-role :user) :assistant (of-role :assistant) :results (of-role :tool)}
       :messages (length msgs)
       :autoCompact (truthy? (s :auto-compact)) :compactThreshold (s :compact-threshold)
       :edits (context-edits/status (s :context-edits) msgs)})})
