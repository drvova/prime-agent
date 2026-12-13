# What a client reads to attach to a session (pa-runtime's
# `daemon/handlers/attach.rs`, on the Janet wire): `session.snapshot` in two
# shapes and `transcript.page`.
#
#   state   {:sessionId :cwd :model :thinkingLevel :name :open :isStreaming
#            :queue :usage :todos :lastEventSequence :lastCrash
#            :contextUsage :modelFallbackMessage}  an open session's settled context reading
#            (engine/boundary `settled-context-usage`, pa-runtime attach's
#            `state.contextUsage`), which a window's tray shows on attach;
#            :modelFallbackMessage when a new session could not start on
#            the settings' default model (src/session.janet `open`)
#   attach  the state, plus the newest page of the display transcript
#           (src/display_transcript.janet) as :messages [{:entryId
#           :message}], image payloads elided, and :hasMore
#
# An attach subscribes to the session's topics first, holds their events
# until the snapshot answers, and drops the stream events whose :sequence is
# at or below its :lastEventSequence: the snapshot holds them. An open
# session's unsaved messages are saved before the rows are read, so a
# running turn's steps are in the snapshot. `transcript.page` serves the
# page before an entry id (older rows), cut where a page may start.

(import ../log :as log)
(import ../session :as session)
(import ../display_transcript :as display)
(import ../catalog :as catalog)
(import ./lanes :as lanes)
(import ../ai/models :as models)
(import ../engine/boundary :as boundary)
(import ../engine/wire :as wire)

(def attach-rows "Display rows an attach snapshot carries." 50)

(defn- rows-of [rt id]
  (def entry (get-in rt [:sessions id]))
  (unless (or entry (session/record (rt :store) id)) (errorf "no saved session %s" id))
  (when entry (session/save-new-messages (rt :store) (entry :session)))
  # An open session's leaf is where its tree moves (session.navigate_tree) put it.
  (display/rows (session/transcript-rows (rt :store) id) (when entry (get-in entry [:session :leaf]))))

(defn state
  "A session's state as a client reads it."
  [rt id]
  (def rec (or (session/record (rt :store) id) (errorf "no saved session %s" id)))
  (def entry (get-in rt [:sessions id]))
  (def s (when entry (entry :session)))
  (def info (catalog/info (rt :store) id))
  {:sessionId id :cwd (rec :cwd) :model (if s (s :model-id) (rec :model)) :open (truthy? entry)
   :name (info :name)
   :thinkingLevel (if s (if-let [l (s :thinking-level)] (string l) "off") (info :thinkingLevel))
   :isStreaming (truthy? (and entry (get-in entry [:lane :running])))
   :queue (when entry (lanes/view (entry :lane)))
   :failed (truthy? (and entry (entry :failed)))
   :usage (when s (table/to-struct (s :usage)))
   :modelFallbackMessage (when s (s :model-fallback-message))
   :todos (when s (tuple/slice (s :todos)))
   :contextUsage (when-let [s s
                            u (boundary/settled-context-usage
                                (s :messages) (get (try (models/find-model (s :model-id)) ([_] nil)) :context))]
                   (wire/context-usage-wire u))
   :lastEventSequence (if entry (get-in entry [:stream-seq :n]) 0)
   :lastCrash (last (filter |(= ($ :session) id) (log/read-stream (rt :store) "crashes")))})

(defn snapshot
  "session.snapshot: shape \"state\" or \"attach\" (default)."
  [rt id shape]
  (case shape
    "state" (state rt id)
    "attach" (let [st (state rt id)
                   pg (display/page (rows-of rt id) :limit attach-rows)
                   msgs (display/elide-image-payloads (map |($ :message) (pg :rows)))]
               (merge st {:messages (map (fn [r m] {:entryId (r :entryId) :message m}) (pg :rows) msgs)
                          :hasMore (pg :has-more)}))
    (errorf "session.snapshot: unknown shape %v (shapes: attach, state)" shape)))

(defn transcript-page
  "transcript.page: the display rows before entry `before`, at most `limit`."
  [rt id before limit]
  (def pg (display/page (rows-of rt id) :before before :limit limit))
  {:messages (pg :rows) :hasMore (pg :has-more)})

(def methods
  "The attach methods."
  @{"session.snapshot" (fn [rt conn p] (snapshot rt (or (p :id) (error "missing parameter id")) (get p :shape "attach")))
    "transcript.page" (fn [rt conn p]
                        (transcript-page rt (or (p :id) (error "missing parameter id")) (p :before) (p :limit)))})
