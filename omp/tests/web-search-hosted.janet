# OMP's hosted web search (agent/web-search.janet hosted engines, agent/assembly.janet
# web-hosted-handler): web/hosted and provider/model entries of the `web` chain search
# through the session's own model path, Anthropic's server tool on Messages and OpenAI's
# web_search tool on Responses, against a loopback fake of both (credential OMP_TEST_KEY,
# bound natively to it by run-tests.sh); the streamed server blocks become OMP's answer,
# sources and citations.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))

(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf)) (set head-end (string/find "\r\n\r\n" buf)))
  (def [start & lines] (string/split "\r\n" (string/slice buf 0 head-end)))
  (def headers @{})
  (each line lines
    (def colon (string/find ":" line))
    (put headers (string/ascii-lower (string/slice line 0 colon)) (string/trim (string/slice line (+ colon 1)))))
  (def size (scan-number (get headers "content-length" "0")))
  (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
  (def [method path] (string/split " " start))
  {:method method :path path :headers headers :body (json-decode (string/slice buf (+ head-end 4)))})

(defn- sse [events] (string/join (map |(string "event: " ($ :type) "\ndata: " (json-encode $) "\n\n") events)))

(def anthropic-turn
  (sse [{:type "message_start" :message {:id "msg_1" :model "claude-x" :usage {:input_tokens 9 :output_tokens 0}}}
        {:type "content_block_start" :index 0 :content_block {:type "server_tool_use" :id "srvtoolu_1" :name "web_search" :input {}}}
        {:type "content_block_delta" :index 0 :delta {:type "input_json_delta" :partial_json `{"query": "janet`}}
        {:type "content_block_delta" :index 0 :delta {:type "input_json_delta" :partial_json ` fibers"}`}}
        {:type "content_block_stop" :index 0}
        {:type "content_block_start" :index 1
         :content_block {:type "web_search_tool_result" :tool_use_id "srvtoolu_1"
                         :content [{:type "web_search_result" :title "Fibers" :url "https://janet-lang.org/docs/fibers/"
                                    :page_age "2 days ago" :encrypted_content "e1"}
                                   {:type "web_search_result" :title "Elsewhere" :url "https://example.com/fibers"
                                    :encrypted_content "e2"}]}}
        {:type "content_block_stop" :index 1}
        {:type "content_block_start" :index 2 :content_block {:type "text" :text ""}}
        {:type "content_block_delta" :index 2 :delta {:type "text_delta" :text "Fibers are "}}
        {:type "content_block_stop" :index 2}
        {:type "content_block_start" :index 3 :content_block {:type "text" :text "" :citations []}}
        {:type "content_block_delta" :index 3
         :delta {:type "citations_delta" :citation {:type "web_search_result_location" :url "https://janet-lang.org/docs/fibers/"
                                                    :title "Fibers" :cited_text "Fibers are coroutines"}}}
        {:type "content_block_delta" :index 3 :delta {:type "text_delta" :text "coroutines."}}
        {:type "content_block_stop" :index 3}
        {:type "message_delta" :delta {:stop_reason "end_turn"} :usage {:output_tokens 12}}
        {:type "message_stop"}]))

(def openai-turn
  (sse [{:type "response.created" :response {:id "resp_1" :model "gpt-x"}}
        {:type "response.output_item.added" :output_index 0 :item {:type "web_search_call" :id "ws_1" :status "in_progress"}}
        {:type "response.output_item.done" :output_index 0
         :item {:type "web_search_call" :id "ws_1" :status "completed"
                :action {:type "search" :query "janet fibers"
                         :sources [{:type "url" :url "https://janet-lang.org/docs/fibers/"} {:type "url" :url "https://other.example/"}]}}}
        {:type "response.output_item.added" :output_index 1 :item {:type "message" :id "msg_9"}}
        {:type "response.output_text.delta" :output_index 1 :delta "Fibers are coroutines."}
        {:type "response.output_item.done" :output_index 1
         :item {:type "message" :id "msg_9"
                :content [{:type "output_text" :text "Fibers are coroutines."
                           :annotations [{:type "url_citation" :start_index 0 :end_index 6
                                          :url "https://janet-lang.org/docs/fibers/" :title "Fibers"}]}]}}
        {:type "response.completed" :response {:status "completed" :usage {:input_tokens 5 :output_tokens 6}}}]))

# The catalog carries OMP's groundings and swaps (web-search, web-search-model).
(assert (= "anthropic" (get-in (catalog-models :anthropic) ["claude-opus-5-5" :web-search])))
(assert (= "claude-haiku-4-5" (get-in (catalog-models :anthropic) ["claude-opus-5-5" :web-search-model])))
(assert (= "openai" (get-in (catalog-models :openai) ["gpt-5.5" :web-search])))
(assert (nil? (get-in (catalog-models :openai-codex) ["gpt-5.5" :web-search])) "Codex's own search engine is not this one")

(def requests @[])
(defn- answer [conn]
  (def req (read-request conn))
  (array/push requests req)
  (defn respond [status type body]
    (:write conn (string "HTTP/1.1 " status "\r\nContent-Type: " type "\r\nContent-Length: " (length body)
                         "\r\nConnection: close\r\n\r\n" body)))
  (cond
    (= "claude-small" (get-in req [:body :model]))
    (respond "500 Internal Server Error" "application/json" `{"type":"error","error":{"type":"api_error","message":"boom"}}`)
    (string/has-prefix? "/v1/messages" (req :path)) (respond "200 OK" "text/event-stream" anthropic-turn)
    (= "/v1/responses" (req :path)) (respond "200 OK" "text/event-stream" openai-turn)
    (respond "404 Not Found" "text/plain" "no")))

(def server (net/listen "127.0.0.1" port))
(ev/go (fn [] (net/accept-loop server (fn [conn] (defer (:close conn) (try (answer conn) ([err] (eprint "fake: " err))))))))

(def registry (new-provider-registry))
(define-protocol registry :anthropic-messages anthropic-messages)
(define-protocol registry :openai-responses openai-responses)
(define-provider registry {:id :anthropic-test :protocol :anthropic-messages :endpoint origin :credential "OMP_TEST_KEY"
                           :models {"claude-x" {:web-search "anthropic" :web-search-model "claude-small"}
                                    "claude-small" {:web-search "anthropic"}}})
(define-provider registry {:id :openai-test :protocol :openai-responses :endpoint (string origin "/v1") :credential "OMP_TEST_KEY"
                           :models {"gpt-x" {:web-search "openai" :reasoning false} "gpt-plain" {}}})

(def root (string (or (os/getenv "TMPDIR") "/tmp") "/omp-hosted-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(os/mkdir root)
(def agent (open-agent {:registry registry :provider :anthropic-test :model "claude-x" :root root :access :read
                        :web true :steps 2 :system "test"}))

(defn search [args options]
  (def code (string "(with-dyns [:omp-web-search '" (string/format "%j" options) "] (tool/web_search"
                    (string/join (seq [[k v] :pairs args] (string/format " %j %j" k v))) "))"))
  (def reply (eval-in-session (agent :session) code 60))
  (assert (reply :ok) (string "search failed: " (reply :error)))
  (reply :value))

(defer (do ((agent :close)) (:close server) (os/rmdir root))
  # web/hosted: the session model's swap first (it fails: named in the note), then the
  # session model; the server blocks become OMP's answer, sources and citations, and the
  # -site: scope removes the off-scope source.
  (def text (search {:query "janet fibers -site:example.com" :max_tokens 300} {:model-roles-web "web/hosted"}))
  (assert (= text (string "Note: answered by Anthropic after Anthropic failed (Anthropic API error (500): boom)\n"
                          "Note: synthesized answer by anthropic-test/claude-x hosted search, not a result list; check claims against the cited sources\n"
                          "Note: removed 1 source outside `-site:example.com`; the answer text is unfiltered and may draw on them\n"
                          "Fibers are coroutines.\n\n## Sources\n1 source\n[1] Fibers (2d ago)\n    https://janet-lang.org/docs/fibers/\n\n"
                          "## Citations\n1 citation\n[1] Fibers\n    https://janet-lang.org/docs/fibers/\n    Fibers are coroutines\n"
                          "Search queries: 1\n- janet fibers"))
          text)
  (def [swap sent] requests)
  (assert (= "claude-small" (get-in swap [:body :model])))
  (assert (= "/v1/messages" (sent :path)))
  (assert (= "test-secret" (get-in sent [:headers "x-api-key"])) "the provider's key, added natively")
  (def body (sent :body))
  (assert (deep= @[@{:type "web_search_20250305" :name "web_search" :blocked_domains @["example.com"]}] (body :tools)) (string/format "%j" (body :tools)))
  (assert (= 300 (body :max_tokens)))
  (assert (= "janet fibers -site:example.com" (get-in body [:messages 0 :content 0 :text])))
  (assert (string/has-prefix? "The user message is a web search query" (get-in body [:system 0 :text])))

  # A provider/model entry on Responses: the web_search tool, required, sources included;
  # annotated sources first (with their cited text), then the consulted ones.
  (array/clear requests)
  (def text (search {:query "janet fibers site:janet-lang.org"} {:model-roles-web "openai-test/gpt-x"}))
  (assert (= text (string "Note: synthesized answer by openai-test/gpt-x hosted search, not a result list; check claims against the cited sources\n"
                          "Note: removed 2 sources outside `site:janet-lang.org`; the answer text is unfiltered and may draw on them\n"
                          "Fibers are coroutines.\n\n## Sources\n1 source\n[1] Fibers\n    https://janet-lang.org/docs/fibers/\n    Fibers\n\n"
                          "## Citations\n1 citation\n[1] Fibers\n    https://janet-lang.org/docs/fibers/\n    Fibers\n"
                          "Search queries: 1\n- janet fibers"))
          text)
  (def body ((first requests) :body))
  (assert (deep= @[@{:type "web_search" :filters @{:allowed_domains @["janet-lang.org"]}}] (body :tools)) (string/format "%j" (body :tools)))
  (assert (deep= @{:type "web_search"} (body :tool_choice)))
  (assert (has-value? (body :include) "web_search_call.action.sources"))
  (assert (string/has-prefix? "Web research assistant" (body :instructions)))
  (assert (deep= @[@{:role "user" :content @[@{:type "input_text" :text "janet fibers site:janet-lang.org"}]}] (body :input)))

  # A session model without a grounding: an explicit web/hosted fails as OMP's does; in
  # the default chain it is skipped.
  ((agent :set-model) :openai-test "gpt-plain" nil)
  (array/clear requests)
  (assert (= "Error: The session model has no web search grounding." (search {:query "x"} {:model-roles-web "web/hosted" :retry-fallback-chains-web []})))
  (assert (empty? requests))
  (print "hosted web search fixtures passed"))
