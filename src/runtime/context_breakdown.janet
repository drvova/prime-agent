# The context window's breakdown on the daemon (pa-tui's context view asks
# `get_context_breakdown`; here `session.context_breakdown {id}`): what fills
# an open session's context and where compaction stands.
#
#   {:model :window :tokens :percent
#    :categories {:system :user :assistant :results}  token estimates
#    :messages n :autoCompact bool :compactThreshold share
#    :edits {:enabled :dropped [handles] :notes {handle note}}
#    :cache {:input :output :cacheRead :cacheWrite
#            :lastRequest {:input :cacheRead :cacheWrite}}  the session's own
#      billed tokens (pa-types `CacheTotals`), the last request's alone
#    :compaction {:count :last {:tokensBefore :atMs}}  the transcript's
#      compactions, the newest last
#    :agents [{:label :depth :status :contextTokens :contextWindow :cost}]}
#      the session's sub-agents in tree order (depth 1 for a child): the
#      tokens of an open one's context, the window of its model, its spend
#
# Tokens are the engine's estimate (compaction/estimate-tokens, bytes / 4)
# over every row and the system prompt, by category; the stream's
# contextUsage is the settled reading anchored on the last reply's reported
# usage (engine/boundary `settled-context-usage`).

(import ../compaction :as compaction)
(import ../ai/models :as models)
(import ../engine/context-edits :as context-edits)
(import ../session :as session)
(import ../transcript :as transcript)
(import ../usage_scan :as usage-scan)
(import ./subagents :as subagents)
(import ./entries :as entries)

(defn- window-of [model] (get (try (models/find-model model) ([_] nil)) :context))

(defn- spend-of
  "The usage scan's own totals of session `id`'s transcript."
  [store id]
  (def scan (usage-scan/scanner))
  (each r (session/transcript-rows store id) (usage-scan/fold-row scan r))
  ((usage-scan/totals scan) :own))

(def methods
  "The context breakdown method."
  @{"session.context_breakdown"
    (fn [rt conn p]
      (def id (or (p :id) (error "missing parameter id")))
      (def s (or (get (entries/live rt id) :session) (errorf "no open session %s" id)))
      (def store (rt :store))
      (def msgs (s :messages))
      (defn of-role [role] (compaction/estimate-tokens (filter |(= ($ :role) role) msgs)))
      (def window (window-of (s :model-id)))
      (def tokens (compaction/estimate-tokens msgs (s :system)))
      (def rows (session/transcript-rows store id))
      (def own (spend-of store id))
      (def last-usage (get-in (last (filter |(and (= ($ :type) "message") (= "assistant" (get-in $ [:message :role]))
                                                   (dictionary? (get-in $ [:message :usage]))) rows))
                              [:message :usage]))
      (def compactions (filter |(= ($ :type) "compaction") rows))
      # The sub-agents in tree order: each one's children (oldest first) under it.
      (def by-parent (group-by |($ :parent) (filter |(not= ($ :id) id) (subagents/roster rt id))))
      (def agents @[])
      (var walk nil)
      (set walk (fn [parent depth]
                  (each r (get by-parent parent [])
                    (array/push agents (merge r {:depth depth}))
                    (walk (r :id) (inc depth)))))
      (walk id 1)
      {:model (s :model-id) :window window :tokens tokens
       :percent (when window (* 100 (/ tokens window)))
       :categories {:system (compaction/estimate-tokens [] (s :system))
                    :user (of-role :user) :assistant (of-role :assistant) :results (of-role :tool)}
       :messages (length msgs)
       :autoCompact (truthy? (s :auto-compact)) :compactThreshold (s :compact-threshold)
       :edits (context-edits/status (s :context-edits) msgs)
       :cache {:input (own :input) :output (own :output) :cacheRead (own :cacheRead) :cacheWrite (own :cacheWrite)
               :lastRequest (when last-usage {:input (get last-usage :input 0) :cacheRead (get last-usage :cacheRead 0)
                                              :cacheWrite (get last-usage :cacheWrite 0)})}
       :compaction {:count (length compactions)
                    :last (when-let [c (last compactions)]
                            {:tokensBefore (get c :tokensBefore 0) :atMs (transcript/iso-ms (c :timestamp))})}
       :agents (seq [r :in agents]
                 (def child (get-in rt [:sessions (r :id) :session]))
                 {:label (or (r :name) (r :id)) :depth (r :depth) :status (r :status)
                  :contextTokens (when child (compaction/estimate-tokens (child :messages) (child :system)))
                  :contextWindow (when child (window-of (child :model-id)))
                  :cost (get-in (spend-of store (r :id)) [:cost :total] 0)})})})
