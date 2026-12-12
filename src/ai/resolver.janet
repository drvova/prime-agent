# Model selection from the command line (pa-core `models/resolver.rs`):
# `--provider`/`--model` resolved against the full catalog (an exact
# reference, then a fuzzy match on id and name, a `:<level>` suffix, a
# custom id for a known provider built on that provider's default model),
# and `--models` patterns (globs, fuzzy names, `:<level>`) resolved to the
# scoped list a session cycles through.
#
# Catalog entries are src/ai/models.janet's: {:id :provider (a keyword)
# :name ...}; an entry without :name is named by its id.

(import ../shell/expand :as shell-expand)

(def thinking-levels "The levels a `:<level>` suffix names." ["off" "minimal" "low" "medium" "high" "xhigh" "max"])

(def default-model-per-provider
  "Each provider's default model id (a custom id is built on it)."
  {"amazon-bedrock" "us.anthropic.claude-opus-4-6-v1" "anthropic" "claude-opus-4-7"
   "openai" "gpt-5.4" "azure-openai-responses" "gpt-5.4" "github-copilot" "gpt-5.4"
   "openai-codex" "gpt-5.5" "prime-inference" "z-ai/glm-5.3"
   "deepseek" "deepseek-v4-pro" "qianfan" "deepseek-v4-pro"
   "google" "gemini-3.1-pro-preview" "google-vertex" "gemini-3.1-pro-preview"
   "openrouter" "moonshotai/kimi-k2.6" "vercel-ai-gateway" "zai/glm-5.1"
   "xai" "grok-4.20-0309-reasoning" "groq" "openai/gpt-oss-120b"
   "cerebras" "gpt-oss-120b" "sambanova" "gpt-oss-120b"
   "zai" "glm-5.3" "charm-hyper" "glm-5.3" "scaleway" "glm-5.3"
   "mistral" "devstral-medium-latest" "minimax" "MiniMax-M2.7" "minimax-cn" "MiniMax-M2.7"
   "moonshotai" "kimi-k2.6" "moonshotai-cn" "kimi-k2.6" "opencode" "kimi-k2.6" "opencode-go" "kimi-k2.6"
   "huggingface" "moonshotai/Kimi-K2.6" "fireworks" "accounts/fireworks/models/kimi-k2p6"
   "kimi-coding" "kimi-for-coding" "cloudflare-workers-ai" "@cf/moonshotai/kimi-k2.6"
   "cloudflare-ai-gateway" "claude-sonnet-4.5"
   "xiaomi" "mimo-v2.5-pro" "xiaomi-token-plan-cn" "mimo-v2.5-pro" "xiaomi-token-plan-ams" "mimo-v2.5-pro"
   "xiaomi-token-plan-sgp" "mimo-v2.5-pro"
   "aiand" "moonshotai/kimi-k3.1-pro" "aimlapi" "zhipu/glm-5.3"
   "alibaba-coding-plan" "qwen3.7-plus" "alibaba-coding-plan-cn" "qwen3.7-plus"
   "baseten" "zai-org/GLM-5.3" "siliconflow" "zai-org/GLM-5.3" "together" "zai-org/GLM-5.3"
   "chutes" "deepseek-ai/DeepSeek-V4-Flash-0731-TEE" "deepinfra" "deepseek-ai/DeepSeek-V4-Flash-0731"
   "firepass" "accounts/fireworks/routers/kimi-fast-latest" "gmi-cloud" "deepseek-ai/DeepSeek-V4-Flash"
   "nanogpt" "openai/gpt-5.5" "novita" "moonshotai/kimi-k2.7-code"
   "nvidia" "nvidia/nemotron-3-ultra-550b-a55b" "siliconflow-cn" "deepseek-ai/DeepSeek-V4-Pro"
   "stepfun" "step-5-preview" "venice" "z-ai-glm-5-3" "zhipu-coding-plan" "glm-5.2"
   "meta" "muse-spark-1.1" "minimax-code" "MiniMax-M3.1-Flash" "minimax-code-cn" "MiniMax-M3.1-Flash"
   "sakana" "fugu-max" "synthetic" "hf:zai-org/GLM-5.3" "umans" "umans-coder"
   # The offline provider's one model: a Rust faux transcript's `faux-1`
   # is built on it.
   "faux" "faux"})

(defn- lower [s] (string/ascii-lower (string s)))
(defn- name-of [m] (or (m :name) (m :id)))
(defn- full-id [m] (string (m :provider) "/" (m :id)))

(defn- alias?
  "An id without a date suffix (-YYYYMMDD), or one ending -latest."
  [id]
  (or (string/has-suffix? "-latest" id)
      (< (length id) 9)
      (not= "-" (string/slice id -10 -9))
      (nil? (peg/match ~(* (8 (range "09")) -1) (string/slice id -9)))))

(defn find-exact
  ```The entry `reference` names exactly (case-insensitive): a unique
  provider/id, a provider and id split at the first slash, or a unique bare
  id. nil when none or several match.```
  [reference models]
  (def trimmed (string/trim reference))
  (def normalized (lower trimmed))
  (def canonical (filter |(= (lower (full-id $)) normalized) models))
  (def slash (string/find "/" trimmed))
  (def split-matches
    (when slash
      (def provider (string/trim (string/slice trimmed 0 slash)))
      (def id (string/trim (string/slice trimmed (inc slash))))
      (unless (or (empty? provider) (empty? id))
        (filter |(and (= (lower ($ :provider)) (lower provider)) (= (lower ($ :id)) (lower id))) models))))
  (def by-id (filter |(= (lower ($ :id)) normalized) models))
  (cond
    (empty? trimmed) nil
    (= 1 (length canonical)) (first canonical)
    (> (length canonical) 1) nil
    (and split-matches (= 1 (length split-matches))) (first split-matches)
    (and split-matches (> (length split-matches) 1)) nil
    (= 1 (length by-id)) (first by-id)))

(defn- fuzzy-match
  # Entries whose id or name contains the pattern; aliases beat dated ids,
  # and the greatest id wins among them (the last of equal ids, as Rust's
  # max_by keeps).
  [pattern models]
  (def p (lower pattern))
  (def matches (filter |(or (string/find p (lower ($ :id))) (string/find p (lower (name-of $)))) models))
  (unless (empty? matches)
    (def aliases (filter |(alias? ($ :id)) matches))
    (def pool (if (empty? aliases) matches aliases))
    (reduce (fn [best m] (if (>= (m :id) (best :id)) m best)) (first pool) pool)))

(defn- exact-or-fuzzy [pattern models]
  (or (find-exact pattern models) (fuzzy-match pattern models)))

(defn- parse-pattern
  ```Parse `model:level`: {:model :thinking :warning}. A suffix that is not
  a level falls through to the whole pattern (OpenRouter's `:exacto` ids);
  strict parsing does not retry the prefix then.```
  [pattern models strict]
  (if-let [exact (exact-or-fuzzy pattern models)]
    {:model exact}
    (if-let [colon (last (string/find-all ":" pattern))]
      (let [prefix (string/slice pattern 0 colon)
            suffix (string/slice pattern (inc colon))]
        (cond
          (index-of suffix thinking-levels)
          (let [r (parse-pattern prefix models strict)]
            (if (r :model) {:model (r :model) :thinking suffix :warning (r :warning)} r))
          strict {}
          (let [r (parse-pattern prefix models strict)]
            (if (r :model)
              {:model (r :model)
               :warning (string "Invalid thinking level \"" suffix "\" in pattern \"" pattern "\". Using default instead.")}
              r))))
      {})))

(defn fallback-model
  ```A custom id on `provider`'s template (its default model, else its first
  entry): the template with the id and name replaced. nil for a provider
  the catalog does not have or one without a default model.```
  [provider model-id models]
  (def own (filter |(= (string ($ :provider)) provider) models))
  (when-let [_ (not (empty? own)) default-id (default-model-per-provider provider)]
    (def template (or (find |(= ($ :id) default-id) own) (first own)))
    (table/to-struct (merge template {:id model-id :name model-id}))))

(defn resolve-cli-model
  ```Resolve `--provider` (or nil) and `--model` against `models` (the full
  catalog): {:model entry :thinking level :warning text} or {:error text}.
  A model unknown to a known provider is built on that provider's default
  model, with a warning that names it.```
  [cli-provider cli-model models]
  (def provider-of |(when-let [m (find (fn [m] (= (lower (m :provider)) (lower $))) models)] (string (m :provider))))
  (def exact-any |(find (fn [m] (or (= (lower (m :id)) (lower $)) (= (lower (full-id m)) (lower $)))) models))
  (when (empty? models)
    (break {:error "No models available. Check your installation or add models to models.json."}))
  (var provider nil)
  (when cli-provider
    (set provider (provider-of cli-provider))
    (unless provider
      (break {:error (string "Unknown provider \"" cli-provider
                             "\". Use \"prime-agent model list\" to see available providers/models.")})))
  (var pattern cli-model)
  (var inferred false)
  (when-let [_ (nil? provider) slash (string/find "/" cli-model)
             p (provider-of (string/slice cli-model 0 slash))]
    (set provider p)
    (set pattern (string/slice cli-model (inc slash)))
    (set inferred true))
  # An id that holds a slash itself (OpenRouter's) matches before inference.
  (when-let [_ (nil? provider) m (exact-any cli-model)] (break {:model m}))
  (when (and provider cli-provider (string/has-prefix? (lower (string provider "/")) (lower pattern)))
    (set pattern (string/slice pattern (inc (length provider)))))
  (def candidates (if provider (filter |(= (string ($ :provider)) provider) models) models))
  (def parsed (parse-pattern pattern candidates true))
  (when (parsed :model) (break parsed))
  (when inferred
    (when-let [m (exact-any cli-model)] (break {:model m}))
    (def whole (parse-pattern cli-model models true))
    (when (whole :model) (break whole)))
  (if-let [_ provider custom (fallback-model provider pattern models)]
    {:model custom
     :warning (string (if (parsed :warning) (string (parsed :warning) " ") "")
                      "Model \"" pattern "\" not found for provider \"" provider "\". Using custom model id.")}
    {:error (string "Model \"" (if provider (string provider "/" pattern) cli-model)
                    "\" not found. Use \"prime-agent model list\" to see available models.")}))

(defn- glob-match? [pattern m]
  (def toks (shell-expand/compile-pattern [[pattern true]]))
  (or (shell-expand/pattern-match? toks (full-id m)) (shell-expand/pattern-match? toks (m :id))))

(defn resolve-scope
  ```Resolve `--models` patterns to the scoped list, in pattern order without
  repeats: [{:model entry :thinking level} ...]. A glob (`*?[`) selects
  every match; any other pattern its exact or fuzzy match. `warn` receives
  each warning (a pattern that matches nothing, an invalid level).```
  [patterns models warn]
  (def scoped @[])
  (each pattern patterns
    (def [matching thinking warning]
      (if (some |(string/find $ pattern) ["*" "?" "["])
        (let [colon (last (string/find-all ":" pattern))
              level (when (and colon (index-of (string/slice pattern (inc colon)) thinking-levels))
                      (string/slice pattern (inc colon)))
              g (if level (string/slice pattern 0 colon) pattern)]
          [(filter |(or (glob-match? (lower g) $) (glob-match? g $)) models) level nil])
        (let [r (parse-pattern pattern models false)]
          [(if (r :model) [(r :model)] []) (r :thinking) (r :warning)])))
    (when warning (warn warning))
    (if (empty? matching)
      (warn (string "No models match pattern \"" pattern "\""))
      (each m matching
        (unless (find |(and (= (get-in $ [:model :provider]) (m :provider)) (= (get-in $ [:model :id]) (m :id))) scoped)
          (array/push scoped {:model m :thinking thinking})))))
  scoped)
