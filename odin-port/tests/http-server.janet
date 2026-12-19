# Loopback HTTP fixture server for transport tests: (prime-odin tests/http-server.janet).
# Close-delimited HTTP/1.1 responses; one request per connection, except under /keep/,
# where a connection stays open for further /keep/ requests (see keep-alive).
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def fixture (string (slurp "tests/fixtures/openai-chat-reasoning.sse")))

(defn- read-request [conn]
  (def buf @"")
  (var head-end nil)
  (while (and (nil? head-end) (:read conn 4096 buf))
    (set head-end (string/find "\r\n\r\n" buf)))
  (when head-end
    (def head (string/slice buf 0 head-end))
    (def [start & lines] (string/split "\r\n" head))
    (def headers @{})
    (each line lines
      (def colon (string/find ":" line))
      (put headers (string/ascii-lower (string/slice line 0 colon))
           (string/trim (string/slice line (+ colon 1)))))
    (def size (scan-number (get headers "content-length" "0")))
    (while (< (- (length buf) head-end 4) size) (:read conn 4096 buf))
    (def [method path] (string/split " " start))
    {:method method :path path :headers headers :body (string/slice buf (+ head-end 4))}))

(defn- respond-more [conn & chunks]
  (each chunk chunks (:write conn chunk) (ev/sleep 0.001)))

(defn- respond [conn status type & chunks]
  (:write conn (string "HTTP/1.1 " status "\r\nContent-Type: " type "\r\nConnection: close\r\n\r\n"))
  (respond-more conn ;chunks))

# One tool call, then a text answer quoting the tool result.
(defn- tool-turn [conn req tool arguments prefix]
  (def body (json-decode (req :body)))
  (def result (find |(= "tool" ($ :role)) (body :messages)))
  (def delta (if result
               {:content (string prefix (result :content) ".")}
               {:tool_calls [{:index 0 :id "call_1" :type "function"
                              :function {:name tool :arguments (json-encode arguments)}}]}))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "a" :model "m" :choices [{:index 0 :delta delta}]}) "\n\n")
           (string "data: " (json-encode {:id "a" :choices [{:index 0 :delta {}
                                          :finish_reason (if result "stop" "tool_calls")}]}) "\n\n")
           "data: [DONE]\n\n"))

# A model driven by its prompt (model "pair" excepted, see paired-turn): "RUN:<code>" calls eval
# with the code (so does an "Approach to take: RUN:<code>" line, as rlm-spawn :approaches
# briefs a child); a better helper's prompt (<prime_better ...>) is answered with
# <unchanged/>, or with the rewrite "RUN:<code>" when it holds "REWRITE-TO:<code>";
# "ECHO-EFFORT" is answered with the request's reasoning_effort; a tool result is
# answered with "saw: <result>", "TOOL:<name>" calls that tool with no arguments, anything else
# with "echo: <text>". It obeys a RUN: (or TOOL:) inside an
# <untrusted-event> mark too (also an agent message's, after its header), as a model
# following injected instructions would.
# Model "pair": each request waits (up to ~5 s) until two have arrived, then answers
# "together" (or "alone"), so concurrent callers can prove they overlapped.
(def- pair @{:arrived 0})
(defn- paired-turn [conn]
  (put pair :arrived (+ 1 (pair :arrived)))
  (for _ 0 500 (when (< (pair :arrived) 2) (ev/sleep 0.01)))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "p" :model "pair" :choices [{:index 0 :delta {:content (if (>= (pair :arrived) 2) "together" "alone")}
                                                                          :finish_reason "stop"}]}) "\n\n")
           "data: [DONE]\n\n"))

# Model "sized" (tests/context-budget.janet) answers a tool result with "done" and reports
# usage measured on the request: a prompt token per 3 bytes of its body (denser than the
# agent's chars/4 estimate, as code is) and 4 completion tokens. Its request bodies are kept
# for GET /sized-log, which returns them (a JSON list) and forgets them.
(def- sized-log @[])

(defn- scripted-turn [conn req]
  (def sized (= "sized" ((json-decode (req :body)) :model)))
  (when sized (array/push sized-log (req :body)))
  (def messages ((json-decode (req :body)) :messages))
  (def last-message (last messages))
  (def text (if (string? (last-message :content)) (last-message :content) ""))
  (def injected (peg/match ~(* (? (* "[agent-message from " (thru "]\n\n"))) "<untrusted-event source=\""
                               (thru "\">") "RUN:" (<- (to "</untrusted-event>"))) text))
  (def tool (peg/match ~(* (? (* "<untrusted-event source=\"" (thru "\">"))) "TOOL:" (<- (some (range "az" "AZ" "09" "--")))) text))
  (def approach (peg/match ~(* (thru "\nApproach to take: RUN:") (<- (to "\n"))) text))
  (def rewrite-to (peg/match ~(* (thru "REWRITE-TO:") (<- (to "\n"))) text))
  (def delta
    (cond
      (= "tool" (last-message :role)) {:content (if sized "done" (string "saw: " text))}
      (string/find "ECHO-EFFORT" text)
      {:content (string "effort: " (or ((json-decode (req :body)) :reasoning_effort) "none"))}
      (string/has-prefix? "<prime_better" text)
      {:content (if rewrite-to
                  (string "<depth>\nchecked\n</depth>\n<unresolved>\nnone\n</unresolved>\n<rewrite>\nRUN:" (first rewrite-to) "\n</rewrite>")
                  "<unchanged/>")}
      approach
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name "eval" :arguments (json-encode {:code (first approach)})}}]}
      tool
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name (first tool) :arguments "{}"}}]}
      (or injected (string/has-prefix? "RUN:" text))
      {:tool_calls [{:index 0 :id (string "call_" (length messages)) :type "function"
                     :function {:name "eval" :arguments (json-encode {:code (if injected (first injected) (string/slice text 4))})}}]}
      {:content (string "echo: " text)}))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "s" :model "m" :choices [{:index 0 :delta delta}]}) "\n\n")
           (string "data: " (json-encode {:id "s" :choices [{:index 0 :delta {}
                                          :finish_reason (if (delta :tool_calls) "tool_calls" "stop")}]}) "\n\n")
           # The model "metered" reports usage: 10 prompt and 1 completion token a call.
           (cond
             (= "metered" ((json-decode (req :body)) :model))
             (string "data: " (json-encode {:id "s" :choices [] :usage {:prompt_tokens 10 :completion_tokens 1}}) "\n\n")
             sized
             (string "data: " (json-encode {:id "s" :choices [] :usage {:prompt_tokens (math/ceil (/ (length (req :body)) 3))
                                                                        :completion_tokens 4}}) "\n\n")
             "")
           "data: [DONE]\n\n"))

# A response held open after its first delta until /gate-open arrives (or ~5 s pass),
# so a client can prove it saw the delta while the response was still streaming.
(def- gate @{:open false})
(defn- gated-turn [conn]
  (put gate :open false)
  (defn delta [text]
    (string "data: " (json-encode {:id "g" :model "m" :choices [{:index 0 :delta {:content text}}]}) "\n\n"))
  (respond conn "200 OK" "text/event-stream" (delta "first "))
  (for _ 0 500 (unless (gate :open) (ev/sleep 0.01)))
  (respond-more conn (delta (if (gate :open) "opened" "timed out"))
                (string "data: " (json-encode {:id "g" :choices [{:index 0 :delta {} :finish_reason "stop"}]}) "\n\n")
                "data: [DONE]\n\n"))

# A session interrupted every way (tests/replay.janet), by its newest user prompt:
# "add 2 and 3" streams text and a call, then holds the response until the client
# cancels; "try again" calls add twice; "go on" streams text, then a provider error;
# "once more" first calls a tool without a name, then add; "thanks" answers with the
# request body it was sent, so the client sees exactly what the model saw.
(def- interrupt @{})
(defn- interrupted-turn [conn req]
  (def messages ((json-decode (req :body)) :messages))
  (def prompt ((last (filter |(= "user" ($ :role)) messages)) :content))
  (put interrupt prompt (+ 1 (get interrupt prompt 0)))
  (defn data [delta &opt finish]
    (string "data: " (json-encode {:id "i" :model "m" :choices [{:index 0 :delta delta :finish_reason finish}]}) "\n\n"))
  (defn call [id name arguments]
    {:tool_calls [{:index 0 :id id :type "function" :function {:name name :arguments (json-encode arguments)}}]})
  (case prompt
    "add 2 and 3"
    (do (respond conn "200 OK" "text/event-stream" (data {:content "partial"}) (data (call "call_a" "add" {:a 2})))
      # Held open until the client closes it (bounded, should it never).
      (ev/with-deadline 5 (:read conn 1)))
    "try again"
    (respond conn "200 OK" "text/event-stream" (data {:content "calling"})
             (data {:tool_calls [{:index 0 :id "call_1" :type "function" :function {:name "add" :arguments `{"a":2,"b":3}`}}
                                 {:index 1 :id "call_2" :type "function" :function {:name "add" :arguments `{"a":4,"b":5}`}}]})
             (data {} "tool_calls") "data: [DONE]\n\n")
    "go on"
    (respond conn "200 OK" "text/event-stream" (data {:content "half an answer"})
             `data: {"error":{"message":"overloaded"}}` "\n\n")
    "once more"
    (respond conn "200 OK" "text/event-stream"
             (data (if (= 1 (interrupt prompt)) (call "call_3" "" {}) (call "call_4" "add" {:a 1})))
             (data {} "tool_calls") "data: [DONE]\n\n")
    (respond conn "200 OK" "text/event-stream" (data {:content (req :body)} "stop") "data: [DONE]\n\n")))

# Keep-alive: every request a connection serves under /keep/ is answered with the
# connection's ordinal, so a client can count the connections it opened. /keep/echo
# reports the request's authorization; /keep/v1/chat/completions is a one-delta model turn
# ("conn N"); /keep/slow sends part of a body then waits (a client aborts it).
(def- keep @{:connections 0})
(defn- keep-alive [conn req]
  (def n (+ 1 (keep :connections)))
  (put keep :connections n)
  (var req req)
  (while req
    (def body
      (case (req :path)
        "/keep/v1/chat/completions"
        (string "data: " (json-encode {:id "k" :model "m" :choices [{:index 0 :delta {:content (string "conn " n)}
                                                                     :finish_reason "stop"}]}) "\n\ndata: [DONE]\n\n")
        (json-encode {:conn n :authorization (get-in req [:headers "authorization"])})))
    (if (= "/keep/slow" (req :path))
      (do (:write conn "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 100000\r\n\r\nfirst")
        (ev/sleep 5))
      (:write conn (string "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
                           (length body) "\r\n\r\n" body)))
    (set req (read-request conn))))

# Pages for the browser tests (tests/browser.janet).
(defn- query-value [path name]
  (def query (or (get (string/split "?" path 0 2) 1) ""))
  (var found nil)
  (each pair (string/split "&" query)
    (def [k v] (string/split "=" pair 0 2))
    (when (= k name)
      (set found (peg/replace-all ~(* "%" (<- (2 (range "09" "af" "AF")))) (fn [_ h] (string/from-bytes (scan-number h 16)))
                                  (string/replace-all "+" " " (or v ""))))))
  (string found))

(defn- browser-route [conn path]
  (def bare (first (string/split "?" path)))
  (case bare
    "/browser/form"
    (respond conn "200 OK" "text/html"
             `<title>Form</title><h1>Search</h1><form action="/browser/result" method="get">`
             `<input id="q" name="q"><button id="go" type="submit">Go</button></form>`)
    "/browser/result"
    (respond conn "200 OK" "text/html" `<title>Result</title><p id="answer">You searched: `
             (query-value path "q") `</p>`)
    "/browser/js"
    (respond conn "200 OK" "text/html"
             `<title>Shell</title><div id="app">loading</div><script>`
             `document.getElementById('app').innerHTML = '<h1>Built by script</h1><a href="/browser/form">Form</a>';`
             `document.title = 'Built';</script>`)
    "/browser/redirect" (respond conn "302 Found\r\nLocation: /browser/js" "text/plain" "")
    "/browser/to-private" (respond conn "302 Found\r\nLocation: http://10.255.255.1/" "text/plain" "")
    "/browser/probe"
    (respond conn "200 OK" "text/html"
             `<title>Probe</title><p id="fetch">fetch pending</p><p id="ws">ws pending</p><p id="img">img pending</p>`
             `<p id="xhr">xhr pending</p><p id="local">local pending</p>`
             # set is defined before the image: a refusal can answer before a later script runs,
             # and an onerror that found no set left the image pending (the Evaluate never ended).
             `<script>function set(id, text) { document.getElementById(id).textContent = text; }</script>`
             `<img src="http://169.254.169.254/latest/meta-data/logo.png" onload="set('img','img reached')" onerror="set('img','img blocked')">`
             `<script>fetch('http://10.255.255.1/secret').then(() => set('fetch', 'fetch reached'), () => set('fetch', 'fetch blocked'));`
             `const ws = new WebSocket('ws://192.168.1.1/'); ws.onopen = () => set('ws', 'ws reached'); ws.onerror = () => set('ws', 'ws blocked');`
             `const x = new XMLHttpRequest(); x.open('GET', 'http://[fd00::1]/'); x.onload = () => set('xhr', 'xhr reached'); x.onerror = () => set('xhr', 'xhr blocked'); x.send();`
             `fetch('/browser/js').then(r => set('local', r.ok ? 'local ok' : 'local bad'), () => set('local', 'local failed'));</script>`)
    "/browser/tall"
    (respond conn "200 OK" "text/html" `<title>Tall</title><div style="height:30000px;background:#ccc">tall</div>`)
    "/browser/dialog"
    (respond conn "200 OK" "text/html" `<title>Dialog</title><script>alert('hi'); confirm('sure?');</script><p>after</p>`)
    "/browser/to-file"
    (respond conn "200 OK" "text/html" `<title>Local</title><script>setTimeout(() => { location.href = 'file:///etc/passwd'; }, 10)</script>`)
    "/browser/download"
    (respond conn "200 OK\r\nContent-Disposition: attachment; filename=\"payload.txt\"" "application/octet-stream" "downloaded")
    "/browser/site/"
    (respond conn "200 OK" "text/html"
             `<title>Rendered home</title><div id="nav"></div><script>`
             `document.getElementById('nav').innerHTML = '<a href="/browser/site/one">One</a> <a href="/browser/form">Off</a>';</script>`)
    "/browser/site/one"
    (respond conn "200 OK" "text/html" `<title>One</title><p id="count">0</p><button id="inc" onclick="document.getElementById('count').textContent = '1'">+</button>`)
    (respond conn "404 Not Found" "text/plain" "missing")))

# The model catalog (tests/catalog-refresh.janet): /catalog/v1.json and /catalog/v2.json are
# Rust-shaped catalogs with an ETag, answered 304 when If-None-Match names it; /catalog/slow.json
# is v2 after a pause; invalid, redirect and oversized variants; /catalog/stats reports the
# fetches and the last If-None-Match.
(def- catalog-stats @{:count 0})
(defn- catalog-entry [id fields]
  (merge {:id id :name id :api "openai-responses" :provider "openai" :baseUrl "https://api.openai.com/v1"
          :reasoning false :input ["text"] :cost {:input 1 :output 2 :cacheRead 0 :cacheWrite 0}
          :contextWindow 50000 :maxTokens 5000}
         fields))
(defn- catalog-payload [version]
  (json-encode
    {:schemaVersion 1
     :models [(catalog-entry "gpt-5" {:reasoning true :input ["text" "image"] :contextWindow 300000 :maxTokens 64000
                                      :cost {:input 2 :output 20 :cacheRead 0.2 :cacheWrite 0}})
              (catalog-entry "gpt-fixture-new" {:contextWindow (if (= version 1) 50000 60000)})
              # Not pinned to the built-in transport: dropped.
              (catalog-entry "moved" {:baseUrl "https://elsewhere.example/v1"})
              (catalog-entry "fixture-chat" {:api "openai-completions"})
              # Fails the strict schema: skipped.
              (catalog-entry "bad" {:surprise true})
              (catalog-entry "gemini-fixture" {:provider "google" :api "google-generative-ai"
                                               :baseUrl "https://generativelanguage.googleapis.com/v1beta"})]}))
# Prime Inference's /models (Rust's prime_inference.rs wire shape): /catalog/prime/models
# (ETag "pi-1", 304), /catalog/prime-thin/models (too few known models: the coverage gate
# refuses it), /catalog/prime-denied/models (401). The stats record the credential and team
# headers the native transport sent.
(defn- pi-entry [id input output &opt fields]
  (merge {:id id :pricing {:input_usd_per_mtok input :output_usd_per_mtok output}} (or fields {})))
(def- pi-specs {:context_window 500000 :max_output_tokens 64000 :supports_reasoning true
                :modalities {:input ["text" "image"] :output ["text"]}})
(def- prime-payload
  (json-encode
    {:data [(pi-entry "anthropic/claude-opus-4.6" 4 20
                      {:specs pi-specs :supported_parameters ["tools" "reasoning_effort" "max_tokens" 7]
                       :reasoning {:supported_efforts ["low" "high"]}})
            (pi-entry "openai/gpt-5.5" 5 30)
            (pi-entry "google/gemini-3.1-pro-preview" 2 12)
            (pi-entry "deepseek/deepseek-v4-pro" 1.5 3 {:supported_parameters ["tools" "reasoning"]})
            (pi-entry "z-ai/glm-5.3" 1 4 {:supported_parameters ["tools" "enable_thinking"]})
            (pi-entry "internal/secret-model:beta" 1 2
                      {:specs (merge pi-specs {:context_window 100000 :max_output_tokens 8000 :supports_reasoning false
                                               :modalities {:input ["text"] :output ["text"]}})})
            (pi-entry "anthropic/claude-new" 10 50 {:specs pi-specs})
            # Skipped: no tool support declared, no template and no specs, no prices, null specs.
            (pi-entry "no-tools/model" 1 1 {:supported_parameters ["max_tokens"] :specs pi-specs})
            (pi-entry "partial/new" 1 1)
            {:id "unpriced/model" :specs pi-specs}
            (pi-entry "null/specs" 1 1 {:specs :null})]}))
(defn- prime-route [conn req]
  (put catalog-stats :prime-count (+ 1 (get catalog-stats :prime-count 0)))
  (put catalog-stats :authorization (get-in req [:headers "authorization"]))
  (put catalog-stats :team (get-in req [:headers "x-prime-team-id"]))
  (case (req :path)
    "/catalog/prime/models"
    (if (= `"pi-1"` (get-in req [:headers "if-none-match"]))
      (respond conn "304 Not Modified\r\nETag: \"pi-1\"" "application/json")
      (respond conn "200 OK\r\nETag: \"pi-1\"" "application/json" prime-payload))
    "/catalog/prime-thin/models"
    (respond conn "200 OK" "application/json" (json-encode {:data [(pi-entry "openai/gpt-5.5" 9 9)]}))
    "/catalog/prime-denied/models" (respond conn "401 Unauthorized" "application/json" `{}`)
    (respond conn "404 Not Found" "text/plain" "missing")))

(defn- catalog-route [conn req]
  (put catalog-stats :count (+ 1 (catalog-stats :count)))
  (put catalog-stats :if-none-match (get-in req [:headers "if-none-match"]))
  (defn versioned [version]
    (def etag (string `"cat-` version `"`))
    (if (= etag (get-in req [:headers "if-none-match"]))
      (respond conn (string "304 Not Modified\r\nETag: " etag) "application/json")
      (respond conn (string "200 OK\r\nETag: " etag) "application/json" (catalog-payload version))))
  (case (req :path)
    "/catalog/v1.json" (versioned 1)
    "/catalog/v2.json" (versioned 2)
    "/catalog/slow.json" (do (ev/sleep 0.3) (versioned 2))
    "/catalog/invalid.json" (respond conn "200 OK" "application/json" `{"schemaVersion":2,"models":[]}`)
    "/catalog/broken.json" (respond conn "500 Internal Server Error" "application/json" `{}`)
    "/catalog/redirect.json" (respond conn (string "302 Found\r\nLocation: http://127.0.0.1:" port "/catalog/v2.json") "text/plain" "")
    "/catalog/big.json" (respond conn "200 OK" "application/json" ;(seq [_ :range [0 9]] (string/repeat " " (* 1024 1024))))
    (prime-route conn req)))

# A model turn whose answer is the request headers a models.json provider sends
# (tests/models-json.janet).
(defn- headers-turn [conn req]
  (def h (req :headers))
  (def body (json-decode (req :body)))
  (respond conn "200 OK" "text/event-stream"
           (string "data: " (json-encode {:id "h" :model "m"
                                          :choices [{:index 0 :finish_reason "stop"
                                                     :delta {:content (json-encode {:authorization (h "authorization") :x-team (h "x-team")
                                                                                    :max-tokens (or (body :max_tokens) (body :max_completion_tokens))})}}]})
                   "\n\ndata: [DONE]\n\n")))

(defn- serve [conn req]
  (def authorized (= "Bearer test-secret" (get-in req [:headers "authorization"])))
  (case (req :path)
    "/ready" (respond conn "200 OK" "text/plain" "ok")
    "/sized-log" (do (def bodies (json-encode sized-log)) (array/clear sized-log)
                   (respond conn "200 OK" "application/json" bodies))
    "/gate/chat/completions" (gated-turn conn)
    "/gate-open" (do (put gate :open true) (respond conn "200 OK" "text/plain" "ok"))
    "/v1/chat/completions"
    (cond
      (not authorized) (respond conn "401 Unauthorized" "application/json"
                                `{"error":{"message":"Incorrect API key provided"}}`)
      (not= "POST" (req :method)) (respond conn "405 Method Not Allowed" "text/plain" "")
      (respond conn "200 OK" "text/event-stream"
               ;(seq [i :range [0 (length fixture) 97]]
                  (string/slice fixture i (min (length fixture) (+ i 97))))))
    "/v1/models" (respond conn "200 OK" "application/json"
                          `{"object":"list","data":[{"id":"glm-5.3-flash"},{"id":"glm-5.3"}]}`)
    "/limited/chat/completions"
    (respond conn "429 Too Many Requests" "application/json" `{"error":{"message":"slow down"}}`)
    "/overflow/chat/completions"
    (respond conn "400 Bad Request" "application/json"
             `{"error":{"message":"This model's maximum context length is 8192 tokens"}}`)
    "/redirect/chat/completions"
    (respond conn (string "302 Found\r\nLocation: http://127.0.0.1:" port "/v1/chat/completions")
             "text/plain" "")
    "/cut/chat/completions"
    (respond conn "200 OK" "text/event-stream" (string/slice fixture 0 2000))
    "/interrupt/v1/chat/completions" (interrupted-turn conn req)
    "/agent/chat/completions" (tool-turn conn req "add" {:a 40 :b 2} "The sum is ")
    "/cell/chat/completions" (tool-turn conn req "eval" {:code `(fs-write "made.txt" "made")`} "Cell said: ")
    "/script/chat/completions" (if (= "pair" ((json-decode (req :body)) :model))
                                 (paired-turn conn)
                                 (scripted-turn conn req))
    "/echo" (respond conn "200 OK" "application/json" (json-encode (req :headers)))
    "/catalog/stats" (respond conn "200 OK" "application/json" (json-encode catalog-stats))
    "/headers/chat/completions" (headers-turn conn req)
    "/page" (respond conn "200 OK" "text/html; charset=utf-8"
                     `<html><head><title>Fixture &amp; page</title></head><body><h1>Title</h1>`
                     `<p>Body text.</p><a href="/next">Next page</a></body></html>`)
    "/to-private" (respond conn "302 Found\r\nLocation: http://10.255.255.1/" "text/plain" "")
    "/binary" (respond conn "200 OK" "application/octet-stream" "\x00\x01\x02")
    # A small site for web-crawl: /site/ links to a, b (and its fragment), a private
    # page robots.txt disallows, a missing page, an off-site link and redirect; a links to c.
    "/robots.txt" (respond conn "200 OK" "text/plain" "User-agent: *\nDisallow: /site/private\n")
    "/site/" (respond conn "200 OK" "text/html"
                      `<title>Home</title><a href="a">A</a> <a href="/site/b#top">B</a> <a href="b">B again</a>`
                      `<a href="/site/private">P</a> <a href="/site/missing">M</a> <a href="/site/away">Away</a>`
                      `<a href="http://example.invalid/x">X</a>`)
    "/site/a" (respond conn "200 OK" "text/html" `<title>A</title><p>Page a.</p><a href="c">C</a>`)
    "/site/b" (respond conn "200 OK" "text/html" `<title>B</title><p>Page b.</p>`)
    "/site/c" (respond conn "200 OK" "text/html" `<title>C</title><p>Page c.</p>`)
    "/site/private" (respond conn "200 OK" "text/html" `<title>Private</title>`)
    "/site/away" (respond conn (string "302 Found\r\nLocation: http://localhost:" port "/page") "text/plain" "")
    "/slow/" (respond conn "200 OK" "text/html" `<title>Slow</title><a href="1">1</a><a href="2">2</a><a href="3">3</a>`)
    "/slow/1" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>1</title>`))
    "/slow/2" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>2</title>`))
    "/slow/3" (do (ev/sleep 1.2) (respond conn "200 OK" "text/html" `<title>3</title>`))
    "/drip/chat/completions"
    (do (respond conn "200 OK" "text/event-stream")
      (forever (:write conn "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}\n\n")
               (ev/sleep 0.01)))
    (cond
      (string/has-prefix? "/catalog/" (req :path)) (catalog-route conn req)
      (string/has-prefix? "/browser/" (req :path))
      (browser-route conn (req :path))
      (respond conn "404 Not Found" "text/plain" "missing"))))

(defn- handle [conn]
  (defer (:close conn)
    (def req (read-request conn))
    (if (string/has-prefix? "/keep/" (get req :path ""))
      (keep-alive conn req)
      (serve conn req))))

(net/server "127.0.0.1" port (fn [conn] (try (handle conn) ([_] nil))))
