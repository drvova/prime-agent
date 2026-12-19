# OMP's model catalog as provider cells, model resolution and the default model.
# The data is agent/cells/omp-catalog.janet (quoted data), generated offline from oh-my-pi's
# packages/catalog (models.json + rules/providers/*.kdl) by omp/tools/gen-catalog.janet:
# every provider on the four wire protocols spoken here, its endpoint (and further
# lanes for models on another protocol), key variables, default model, and per model the
# context window, output limit, reasoning, input kinds, prices, thinking ladder and the
# compat flags the protocols implement (agent/providers.janet). Native bindings for the
# key variables are generated alongside (catalog_bindings.odin), so a cell names its
# variable and the host sends that key only to the provider's origins.

(defn omp-catalog
  "The generated catalog data (agent/cells/omp-catalog.janet)."
  []
  omp-catalog-data)

(defn- row-info [data provider row web-search]
  (def [id name context max-output flags cost thinking compat lane wire] row)
  (def info @{:reasoning (odd? flags) :input (if (pos? (band flags 2)) [:text :image] [:text])})
  # Hosted web search (OMP's catalog webSearch, webSearchModel): the grounding and its swap.
  (when-let [[grounding swap] (web-search id)]
    (put info :web-search grounding)
    (when swap (put info :web-search-model swap)))
  (when name (put info :name name))
  (when context (put info :context context))
  (when max-output (put info :max-output max-output))
  (when cost (put info :cost cost))
  (when thinking (put info :thinking ((data :thinking) thinking)))
  (def compat-index (or compat (provider :compat)))
  (when compat-index (put info :compat ((data :compat) compat-index)))
  (when lane
    (def [protocol endpoint] ((provider :lanes) (dec lane)))
    (put info :protocol protocol)
    (put info :endpoint endpoint))
  (when wire (put info :wire-id wire))
  (table/to-struct info))

(var- expanded nil)

(defn catalog-models
  "Model metadata of a catalog provider: {model-id info} (shared, immutable)."
  [id]
  (unless expanded
    (def data (omp-catalog))
    (set expanded @{})
    (each p (data :providers)
      (def web-search (tabseq [[grounding swap ids] :in (or (p :web-search) []) id :in ids] id [grounding swap]))
      (put expanded (keyword (p :id))
           (tabseq [row :in (p :models)] (row 0) (row-info data p row web-search)))))
  (get expanded (keyword id)))

(defn credential-available?
  "Whether a key the native host holds would be sent for credential name (its variable
  was set, or OMP's agent.db/models.yml supplied it); never the key itself."
  [name]
  (truthy? (get (credential-info name) :available)))

# ANTHROPIC_BASE_URL reroutes first-party Anthropic models to a gateway, which takes the
# key as a bearer token (OMP anthropic-state.ts, anthropic-headers.ts); the host binds the
# key to the gateway's origin at startup (credentials.odin).
(defn- anthropic-gateway [id]
  # A sandboxed worker may not read the environment; it holds no credentials anyway.
  (def base (when (= id "anthropic") (string/trimr (or (try (os/getenv "ANTHROPIC_BASE_URL") ([_] nil)) "") "/")))
  (if (and base (not (empty? base)) (not= base "https://api.anthropic.com"))
    {:endpoint base :auth {:header "authorization" :prefix "Bearer "}}
    {}))

# A provider cell for each catalog provider. Its credential is the first of its key
# variables the host holds, else the first (a request then fails as unset).
(defn catalog-cells []
  (def data (omp-catalog))
  (seq [p :in (data :providers)]
    (def env (p :env))
    (merge {:id (keyword (p :id)) :protocol (p :protocol) :endpoint (p :endpoint)
            :credential (or (find credential-available? env) (first env)) :env env}
           (anthropic-gateway (p :id))
           (if (p :default) {:default (p :default)} {})
           (if (p :options) {:options (p :options)} {})
           (if (p :compat) {:compat ((data :compat) (p :compat))} {}))))

# --- Model resolution (OMP coding-agent config/model-resolver.ts, model-selector.ts).

# OMP's DEFAULT_MODEL_PROVIDER_ORDER (catalog identity/priority.ts): first-party providers
# before relays when one model is offered in several places.
(def provider-order
  [:openai-codex :anthropic :openai :google :google-vertex :kimi-code-global :kimi-code
   :moonshot :qwen-portal :alibaba-token-plan :zai :xai-oauth :xai :mistral
   :coralbricks-subscription :deepseek :groq :fireworks :cerebras :baseten :deepinfra
   :openrouter :aimlapi :together :alibaba-coding-plan :umans :opencode-zen :gitlab-duo
   :opencode-go :kilo :vercel-ai-gateway :cloudflare-ai-gateway :nanogpt :github-copilot])

(defn provider-available?
  "Whether a provider of the registry can authenticate: no credential needed (a local
  endpoint), or the host holds its key."
  [registry id]
  (def cell (get-in registry [:providers id]))
  (and cell (or (nil? (cell :credential)) (credential-available? (cell :credential)))))

(defn- rank [registry id]
  (def order (index-of id provider-order))
  [(if (provider-available? registry id) 0 1) (or order (length provider-order)) (string id)])

(defn- providers-by-preference [registry]
  (sort-by |(rank registry $) (keys (registry :providers))))

# A date-suffixed id (-YYYYMMDD) is a snapshot; anything else (incl. -latest) an alias.
(def- dated (peg/compile ~(* (thru (* "-" (repeat 8 :d) -1)))))
(defn- alias? [id] (or (string/has-suffix? "-latest" id) (not (peg/match dated id))))

(defn- split-thinking [selector]
  (when-let [i (last (seq [i :range [0 (length selector)] :when (= (chr ":") (selector i))] i))]
    (def level (keyword (string/ascii-lower (string/slice selector (inc i)))))
    (when (has-value? thinking-levels level) [(string/slice selector 0 i) level])))

(defn- candidates [registry]
  (seq [id :in (providers-by-preference registry)
        model :in (sort (keys (get-in registry [:models id] {})))]
    [id model]))

(defn- known-provider [registry pattern]
  (when-let [slash (string/find "/" pattern)]
    (def id (keyword (string/ascii-lower (string/slice pattern 0 slash))))
    (when (get-in registry [:providers id]) [id (string/ascii-lower (string/slice pattern (inc slash)))])))

# The exact phases (matchExactModel): "provider/id" within a known provider, then an exact
# bare id (ids may contain "/"), preferring available, first-party providers.
(defn- exact-model [registry pattern]
  (def lower (string/ascii-lower pattern))
  (def [provider id] (or (known-provider registry pattern) [nil nil]))
  (or (when provider
        (when-let [m (find |(= id (string/ascii-lower $)) (sort (keys (get-in registry [:models provider] {}))))]
          [provider m]))
      (find |(= lower (string/ascii-lower ($ 1))) (candidates registry))))

# The partial phase (matchPartialModel): a fragment of an id or name, unless the pattern
# names a known provider (which resolves exactly or not at all); aliases beat dated
# snapshots, and among snapshots the newest wins.
(defn- partial-model [registry pattern]
  (unless (known-provider registry pattern)
    (def lower (string/ascii-lower pattern))
    (def hits (filter (fn [[id model]]
                        (def name (get-in registry [:models id model :name]))
                        (or (string/find lower (string/ascii-lower model))
                            (and name (string/find lower (string/ascii-lower name)))))
                      (candidates registry)))
    (def aliases (filter |(alias? ($ 1)) hits))
    (if (empty? aliases)
      (last (sort-by |($ 1) hits))
      (first aliases))))

(defn- match-model [registry pattern]
  (or (exact-model registry pattern) (partial-model registry pattern)))

(defn resolve-model
  "Resolves an OMP model selector — \"provider/id\", a bare id, or a fragment of an id or
  name, with an optional \":level\" thinking suffix (off minimal low medium high xhigh
  max) — against the registry: {:provider kw :model id :thinking level-or-nil :info
  metadata :available bool}, or nil. A selector that is itself an exact id keeps its
  colon. :thinking is the suffix clamped to the model's ladder (nil without a suffix)."
  [registry selector]
  (assert (string? selector) "model selector must be a string")
  (def trimmed (string/trim selector))
  (def exact (exact-model registry trimmed))
  (def split (unless exact (split-thinking trimmed)))
  (def via-split (and split (match-model registry (split 0))))
  (when-let [found (or exact via-split (partial-model registry trimmed))]
    (def [provider model] found)
    (def info (or (get-in registry [:models provider model]) {}))
    (def level (when via-split (split 1)))
    {:provider provider :model model :info info
     :thinking (when level (clamp-thinking info level))
     :available (provider-available? registry provider)}))

(def default-thinking
  "OMP's default thinking level (settings defaultThinkingLevel)."
  :high)

# The settings of the starting model (agent/contracts.janet settings-section); the launch
# (agent/cli.janet) reads them.
(def omp-model-settings
  (settings-section :model nil
    [["modelRoles.default" :string nil "The model to start with (provider/id or a search), unless --model"]
     ["defaultThinkingLevel" :string (string default-thinking)
      "Thinking level unless --thinking or the model names one: off, minimal, low, medium, high, xhigh or max"]]))

(defn thinking-for
  "The thinking level to request for a model: level (default :high) clamped to its ladder."
  [info &opt level]
  (clamp-thinking info (or level default-thinking)))

(defn default-model
  "OMP's startup default (pickDefaultAvailableModel): the first provider, in preference
  order, holding a key, whose default model is in the registry; providers without a key
  are considered only when none has one. {:provider :model :thinking :info :available} or nil."
  [registry]
  (def ordered (providers-by-preference registry))
  (defn pick [pool]
    (find (fn [id]
            (def d (get-in registry [:providers id :default]))
            (and d (get-in registry [:models id d])))
          pool))
  (def with-key (filter |(and (get-in registry [:providers $ :credential]) (provider-available? registry $)) ordered))
  (def id (or (pick with-key) (pick ordered)))
  (when id
    (def model (get-in registry [:providers id :default]))
    (def info (get-in registry [:models id model]))
    {:provider id :model model :info info :thinking (thinking-for info)
     :available (provider-available? registry id)}))

(defn list-models
  "Rows for `omp models`: every registry model (or one provider's), available providers
  first: {:provider :model :name :context :max-output :reasoning :input :thinking
  [levels] :cost :available :default}. :search filters by a case-insensitive fragment
  of provider/id or name."
  [registry &named provider search]
  (def needle (and search (string/ascii-lower search)))
  (seq [id :in (providers-by-preference registry)
        :when (or (nil? provider) (= id (keyword provider)))
        :let [available (provider-available? registry id)
              default (get-in registry [:providers id :default])]
        model :in (sort (keys (get-in registry [:models id] {})))
        :let [info (get-in registry [:models id model])]
        :when (or (nil? needle)
                  (string/find needle (string/ascii-lower (string id "/" model)))
                  (and (info :name) (string/find needle (string/ascii-lower (info :name)))))]
    {:provider id :model model :name (info :name) :context (info :context)
     :max-output (info :max-output) :reasoning (truthy? (info :reasoning)) :input (info :input)
     :thinking (model-efforts info) :cost (info :cost) :available available
     :default (= model default)}))

(defn format-models
  "OMP's `omp models` table text for list-models rows."
  [rows]
  (def out @"")
  (defn tokens [n] (cond (nil? n) "-" (>= n 1000000) (string/format "%gM" (/ (math/round (/ n 100000)) 10))
                         (>= n 1000) (string/format "%gK" (math/round (/ n 1000))) (string n)))
  (buffer/push out "provider/model\tcontext\tmax-out\tthinking\timages\tkey\n")
  (each r rows
    (buffer/push out (string/format "%s/%s%s\t%s\t%s\t%s\t%s\t%s\n" (r :provider) (r :model)
                                    (if (r :default) " (default)" "")
                                    (tokens (r :context)) (tokens (r :max-output))
                                    (if (r :reasoning) (string/join (map string (if (empty? (r :thinking)) [:yes] (r :thinking))) ",") "-")
                                    (if (has-value? (or (r :input) []) :image) "yes" "no")
                                    (if (r :available) "yes" "no"))))
  (string out))
