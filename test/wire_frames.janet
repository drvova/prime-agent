# Session-event frames as the daemon's stream carries them (engine/wire's
# shape, pa-core's session_event), for tests that feed a client: a reply's
# text delta, a call as its block ends, a cell's result as it settles.

(defn text "A reply's text delta." [delta]
  {:type "message_update" :assistantMessageEvent {:type "text_delta" :delta delta}})

(defn call "Call `id` of `code`, as its block ends." [id code]
  {:type "message_update"
   :message {:role "assistant" :content [{:type "toolCall" :id id :name "eval" :arguments {:code code}}]}
   :assistantMessageEvent {:type "toolcall_end"}})

(defn result
  "Call `id`'s result: `r`'s :status, :value, :output, :error and :images."
  [id r]
  {:type "tool_execution_end" :toolCallId id :toolName "eval" :isError (= (r :status) "error")
   :result {:content [{:type "text" :text (string (or (r :error) (r :value) ""))}]
            :details {:status (r :status) :result (r :value) :stdout (r :output) :error (r :error) :images (r :images)}}})
