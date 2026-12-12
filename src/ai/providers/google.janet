# Google Gemini (`google-generative-ai`) and Vertex AI (`google-vertex`):
# the request (contents, thinking config, the eval function declaration)
# and the SSE stream of `streamGenerateContent?alt=sse` chunks (pa-ai
# google.rs, google_vertex.rs, google_shared.rs, google_stream.rs).
#
# Gemini signs its thinking, text and function calls (`thoughtSignature`);
# a signature is replayed to the same model only, and only when it is
# base64. Signed thinking parts stay separate blocks; a call keeps its
# signature as the call's :signature and text as the message's
# :text-signature.
#
# Vertex is reached with an API key (GOOGLE_CLOUD_API_KEY or the
# credential) or, without one, an access token: GOOGLE_OAUTH_ACCESS_TOKEN,
# else `gcloud auth print-access-token`. Its endpoint is the model's base
# URL when that names no `{location}`, else the project's
# (GOOGLE_CLOUD_PROJECT or GCLOUD_PROJECT, and GOOGLE_CLOUD_LOCATION).
#
# A Gemini API request of a session rides the explicit context cache
# (src/ai/gemini-cache.janet): its static prefix is sent once, as a cache
# entry, and named after; a request whose entry the API refuses goes out
# once more uncached.

(import ../turn :as turn)
(import ../gemini-cache :as gemini-cache)
(import ../../std/json :as json)
(import ../../types :as types)
(import ../../shell :as shell)

(def gemini-api-root "The Gemini API's default root." "https://generativelanguage.googleapis.com/v1beta")
(def vertex-api-version "v1")

# ------------------------------------------------------------------
# Model families

(defn- matches? [pattern id] (truthy? (peg/find pattern (string/ascii-lower id))))

(defn uses-thinking-levels?
  "Whether a model takes `thinkingLevel` (Gemini 1 and 2 take a token budget)."
  [model]
  (not (matches? ~(* "gemini-" (set "12") (? (* "." (some (range "09")))) (+ "-" -1)) (model :id))))

(defn- gemini3-pro? [id] (matches? ~(* "gemini-3" (? (* "." (some (range "09")))) "-pro") id))
(defn- gemma4? [id] (let [l (string/ascii-lower id)] (truthy? (or (string/find "gemma-4" l) (string/find "gemma4" l)))))

(defn requires-tool-call-id?
  "Whether a model needs ids on function calls and responses (Claude and gpt-oss on Vertex)."
  [id]
  (or (string/has-prefix? "claude-" id) (string/has-prefix? "gpt-oss-" id)))

(defn- gemini-major [id]
  (def m (peg/match ~(* "gemini" (? "-live") "-" (capture (some (range "09")))) (string/ascii-lower id)))
  (when m (scan-number (m 0))))

(defn- multimodal-function-response? [id]
  (if-let [v (gemini-major id)] (>= v 3) true))

# ------------------------------------------------------------------
# Thinking

(def- budgets
  [["2.5-pro" {:minimal 128 :low 2048 :medium 8192 :high 32768}]
   ["2.5-flash-lite" {:minimal 512 :low 2048 :medium 8192 :high 24576}]
   ["2.5-flash" {:minimal 128 :low 2048 :medium 8192 :high 24576}]])

(defn thinking-budget
  ```The thinking token budget of a level on a budget-based model: the
  request's own budget for it, else the model family's; -1 (dynamic) for an
  unknown family.```
  [model-id level &opt custom]
  (def key (if (index-of level [:minimal :low :medium]) level :high))
  (or (get custom key)
      (when-let [[_ table] (find |(string/find ($ 0) model-id) budgets)] (table key))
      -1))

(defn- mapped-level [model level]
  (def v (get-in model [:thinking-levels level]))
  (when (string? v)
    (def up (string/ascii-upper v))
    (when (index-of up ["MINIMAL" "LOW" "MEDIUM" "HIGH"]) up)))

(defn thinking-level
  "The `thinkingLevel` a thinking level asks of a level-based model."
  [model level]
  (def low? (index-of level [:minimal :low]))
  (or (mapped-level model level)
      (cond
        (gemini3-pro? (model :id)) (if low? "LOW" "HIGH")
        (gemma4? (model :id)) (if low? "MINIMAL" "HIGH")
        low? "LOW"
        (= level :medium) "MEDIUM"
        "HIGH")))

(defn disabled-thinking-config
  ```The thinking config of a reasoning model asked not to think: a zero
  budget on a budget-based model; else its lowest level (a model that
  cannot run without thinking keeps its minimum).```
  [model]
  (if (uses-thinking-levels? model)
    (let [minimum (turn/clamp-thinking model :off)]
      {:thinkingLevel (or (unless (= minimum :off) (mapped-level model minimum))
                          (if (gemma4? (model :id)) "MINIMAL" "LOW"))})
    {:thinkingBudget 0}))

(defn thinking-config
  "The request's thinkingConfig for a model, or nil when it sends none."
  [model request]
  (when (model :reasoning)
    (def asked (request :thinking))
    (if (or (nil? asked) (= asked :off))
      (disabled-thinking-config model)
      (let [level (turn/clamp-thinking model asked)]
        (if (uses-thinking-levels? model)
          {:includeThoughts true :thinkingLevel (thinking-level model level)}
          {:includeThoughts true :thinkingBudget (thinking-budget (model :id) level (request :thinking-budgets))})))))

# ------------------------------------------------------------------
# The request

(defn- valid-signature? [s]
  (and (string? s) (not (empty? s)) (zero? (% (length s) 4))
       (truthy? (peg/match ~(* (some (+ (range "az" "AZ" "09") (set "+/="))) -1) s))))

(defn- image-parts [m]
  (map |{:inlineData {:mimeType ($ :mime) :data ($ :data)}} (get m :images [])))

(defn convert-messages
  "The Gemini `contents` for a conversation."
  [messages model]
  (def contents @[])
  (def id-required (requires-tool-call-id? (model :id)))
  (defn call-id [id]
    (if id-required
      (string/slice (string/join (map |(if (or (and (>= $ 48) (<= $ 57)) (and (>= $ 65) (<= $ 90))
                                               (and (>= $ 97) (<= $ 122)) (= $ 95) (= $ 45))
                                         (string/from-bytes $) "_")
                                      id))
                    0 (min 64 (length id)))
      id))
  (each m (turn/transform-messages messages model)
    (case (m :role)
      :user
      (let [parts [;(if (empty? (get m :text "")) [] [{:text (m :text)}]) ;(image-parts m)]]
        (unless (empty? parts) (array/push contents {:role "user" :parts parts})))
      :assistant
      (let [same (turn/same-model? m model)
            sig |(when (and same (valid-signature? $)) $)
            parts @[]]
        (each t (get m :thinking [])
          (def s (sig (t :signature)))
          (unless (and (empty? (string/trim (get t :text ""))) (nil? s))
            (array/push parts (if same
                                (struct :thought true :thoughtSignature s :text (t :text))
                                {:text (t :text)}))))
        (let [s (sig (m :text-signature))]
          (unless (and (empty? (string/trim (get m :text ""))) (nil? s))
            (array/push parts (struct :text (get m :text "") :thoughtSignature s))))
        (each c (get m :calls [])
          (array/push parts (struct :functionCall (struct :name "eval" :args {:code (c :code)}
                                                          :id (when id-required (call-id (c :id))))
                                    :thoughtSignature (sig (c :signature)))))
        (unless (empty? parts) (array/push contents {:role "model" :parts (tuple/slice parts)})))
      :tool
      (let [images (if (turn/vision? model) (image-parts m) [])
            text (get m :text "")
            value (cond (not (empty? text)) text (not (empty? images)) "(see attached image)" "")
            inline (multimodal-function-response? (model :id))
            part {:functionResponse (struct :name "eval"
                                            :response (if (m :error) {:error value} {:output value})
                                            :parts (when (and inline (not (empty? images))) images)
                                            :id (when id-required (call-id (m :id))))}
            prev (last contents)]
        (if (and prev (= (prev :role) "user") (find |($ :functionResponse) (prev :parts)))
          (put contents (dec (length contents)) {:role "user" :parts [;(prev :parts) part]})
          (array/push contents {:role "user" :parts [part]}))
        (when (and (not inline) (not (empty? images)))
          (array/push contents {:role "user" :parts [{:text "Tool result image:"} ;images]})))))
  (tuple/slice contents))

(def tools
  "The function declarations: the one eval function."
  [{:functionDeclarations [{:name "eval" :description turn/eval-tool-doc :parametersJsonSchema turn/eval-schema}]}])

(defn build-params
  "The request body for one turn."
  [model request]
  (def generation (merge (if-let [t (request :temperature)] {:temperature t} {})
                         (if-let [n (request :max-tokens)] {:maxOutputTokens n} {})
                         (if-let [c (thinking-config model request)] {:thinkingConfig c} {})))
  (table/to-struct
    (merge {:contents (convert-messages (request :messages) model) :tools tools}
           (if (empty? generation) {} {:generationConfig (table/to-struct generation)})
           (if-let [s (request :system)] {:systemInstruction {:parts [{:text s}]}} {}))))

# ------------------------------------------------------------------
# The stream

(def- error-stops
  ["BLOCKLIST" "PROHIBITED_CONTENT" "SPII" "SAFETY" "IMAGE_SAFETY" "IMAGE_PROHIBITED_CONTENT"
   "IMAGE_RECITATION" "IMAGE_OTHER" "RECITATION" "FINISH_REASON_UNSPECIFIED" "OTHER" "LANGUAGE"
   "MALFORMED_FUNCTION_CALL" "UNEXPECTED_TOOL_CALL" "NO_IMAGE"])

(defn parse-stream
  ```Read a Gemini SSE stream into a turn result. A finish reason that is a
  refusal or a malformed call raises after the stream ("the model stopped:
  <reason>"); an unknown one raises at once.```
  [next-event model on-event]
  (def text @"")
  (var text-signature nil)
  (def thinking @[])
  (def calls @[])
  (def usage (turn/new-usage))
  (var kind nil)
  (var counter 0)
  (var stop nil)
  (var error-stop nil)
  (while (def ev (next-event))
    (unless (empty? (string/trim (ev :data)))
      (def chunk (try (json/decode (ev :data))
                   ([err] (errorf "provider: Could not parse Gemini SSE chunk: %s" err))))
      (def candidate (first (or (turn/present (chunk :candidates)) [])))
      (when candidate
        (each part (or (turn/present (get-in candidate [:content :parts])) [])
          (def sig (let [s (turn/present (part :thoughtSignature))] (unless (empty? (or s "")) s)))
          (when-let [t (turn/present (part :text))]
            (if (= true (part :thought))
              (do
                (def prev (last thinking))
                (if (and (nil? sig) (= kind :thinking) prev (nil? (prev :signature)))
                  (put thinking (dec (length thinking)) (struct :text (string (prev :text) t)))
                  (array/push thinking (struct :text t :signature sig)))
                (set kind :thinking)
                (on-event {:type :thinking :delta t}))
              (do
                (buffer/push text t)
                (when sig (set text-signature sig))
                (set kind :text)
                (on-event {:type :text :delta t}))))
          (when-let [f (turn/present (part :functionCall))]
            (set kind nil)
            (def given (turn/present (f :id)))
            (def id (if (or (nil? given) (find |(= ($ :id) given) calls))
                      (string (get f :name "") "_" (math/floor (* 1000 (os/time))) "_" (++ counter))
                      given))
            (def call (struct :id id :code (get (or (turn/present (f :args)) {}) :code "")
                              :signature (turn/present (part :thoughtSignature))))
            (array/push calls call)
            (on-event {:type :call :id id :code (call :code)})))
        (when-let [reason (turn/present (candidate :finishReason))]
          (cond
            (= reason "STOP") (set stop :stop)
            (= reason "MAX_TOKENS") (set stop :length)
            (index-of reason error-stops) (do (set stop :error) (set error-stop reason))
            (errorf "provider: Unhandled stop reason: %s" reason))
          (when (not (empty? calls)) (set stop :tool-use))))
      (when-let [u (turn/present (chunk :usageMetadata))]
        (def cached (get u :cachedContentTokenCount 0))
        (put usage :input (- (get u :promptTokenCount 0) cached))
        (put usage :output (+ (get u :candidatesTokenCount 0) (get u :thoughtsTokenCount 0)))
        (put usage :cache-read cached))))
  (when (= stop :error) (errorf "provider: the model stopped: %s" error-stop))
  (def u (table/to-struct usage))
  {:message (struct :role :assistant :text (string text) :calls (tuple/slice calls)
                    :model (model :id) :api (model :api)
                    :thinking (unless (empty? thinking) (tuple/slice thinking))
                    :text-signature text-signature)
   :usage u :stop (or stop :stop) :cost (turn/cost model u)})

# ------------------------------------------------------------------
# Endpoints

(defn- api-version-in? [base]
  (def path (if-let [i (string/find "://" base)]
              (let [rest (string/slice base (+ i 3))] (if-let [j (string/find "/" rest)] (string/slice rest j) ""))
              base))
  (truthy? (find |(peg/match ~(* "v" (some (+ (range "09") (set "be"))) -1) $) (string/split "/" path))))

(defn vertex-url
  "The Vertex streaming URL of a model, from its base URL or the scope's project and location."
  [model env]
  (def base (string/trim (get model :base-url "")))
  (def path (string "/models/" (model :id) ":streamGenerateContent?alt=sse"))
  (if (and (not (empty? base)) (not (string/find "{location}" base)))
    (string (string/trimr base "/") (if (api-version-in? base) "" (string "/" vertex-api-version)) path)
    (let [project (or (get env "GOOGLE_CLOUD_PROJECT") (get env "GCLOUD_PROJECT")
                      (error "provider: Vertex AI requires a project ID. Set GOOGLE_CLOUD_PROJECT/GCLOUD_PROJECT."))
          location (or (get env "GOOGLE_CLOUD_LOCATION")
                       (error "provider: Vertex AI requires a location. Set GOOGLE_CLOUD_LOCATION."))]
      (string "https://aiplatform.googleapis.com/" vertex-api-version "/projects/" project
              "/locations/" location "/publishers/google" path))))

(defn- vertex-auth [key env]
  # An API key unless it is the credentials marker or a <placeholder>; else
  # an access token.
  (def k (string/trim (or key (get env "GOOGLE_CLOUD_API_KEY") "")))
  (if (and (not (empty? k)) (not= k "gcp-vertex-credentials")
           (not (and (string/has-prefix? "<" k) (string/has-suffix? ">" k))))
    {"x-goog-api-key" k}
    {"Authorization"
     (string "Bearer "
             (or (let [t (string/trim (get env "GOOGLE_OAUTH_ACCESS_TOKEN" ""))] (unless (empty? t) t))
                 (let [r (shell/run (types/make-scope :cwd (get env "HOME" "/") :env env)
                                    "gcloud auth print-access-token" :timeout 30)
                       out (string/trim (r :stdout))]
                   (unless (zero? (r :exit))
                     (errorf "provider: gcloud auth print-access-token failed: %s" (string/trim (r :stderr))))
                   (when (empty? out) (error "provider: gcloud returned an empty access token"))
                   out)))}))

(defn stream-turn
  "Run one turn against Gemini or Vertex AI, by the model's API."
  [target request on-event]
  (def model (target :model))
  (def env (or (target :env) {}))
  (def vertex (= (model :api) "google-vertex"))
  (def root (let [b (get model :base-url "")] (if (empty? b) gemini-api-root (string/trimr b "/"))))
  (def url (if vertex
             (vertex-url model env)
             (string root "/models/" (model :id) ":streamGenerateContent?alt=sse")))
  (def headers (turn/merge-headers (turn/opencode-headers model (request :session-id)
                                                         (turn/merge-headers (get model :headers {}) (get request :headers {})))
                                   (if vertex (vertex-auth (target :key) env) {"x-goog-api-key" (or (target :key) "")})))
  (def params (build-params model request))
  (defn send [body]
    (turn/stream (merge target {:base url}) "" headers body request on-event |(parse-stream $0 model $1)))
  (def cached (unless (or vertex (= false (target :explicit-cache))) (gemini-cache/prepare model root headers params request env)))
  (if cached
    (try (send (cached :body))
      ([err fib]
        # A refusal (before any event) of a request that named the entry.
        (def status (when (string? err) (peg/match ~(* (thru " returned ") (<- (3 (range "09")))) err)))
        (if (and status (gemini-cache/refused? (scan-number (first status))))
          (do (gemini-cache/abandon cached) (send params))
          (propagate err fib))))
    (send params)))
