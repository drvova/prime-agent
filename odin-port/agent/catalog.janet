# Model catalog: per provider cell, metadata for its flagship models (model-fields in
# agent/providers.janet). A curated subset of the Rust catalog
# (crates/pa-ai/src/models_generated.rs); OpenAI and Gemini cache-read prices and
# direct Anthropic/OpenAI/Gemini ids follow the vendors' published list prices.
# :cost is [input output cache-read cache-write] in $ per million tokens.
# Extend it from $PRIME_DATA/providers.jdn (see agent/cli.janet).

# Anthropic generations: budget thinking (4.5), effort thinking (4.6+ and 5),
# always-on effort thinking (Fable, Mythos, Opus 5.5).
(def- budget {:reasoning true})
(def- adaptive {:reasoning true :adaptive-thinking true})
(def- always {:reasoning true :adaptive-thinking true :always-thinking true})
(defn- claude [kind context max-output input output]
  (merge kind {:context context :max-output max-output
               :cost [input output (* input 0.1) (* input 1.25)]}))

(def- openai-reasoning {:reasoning true :context 400000 :max-output 128000})

# Rust's per-model thinkingLevelMap (models_generated.rs thinking_levels), the one record of
# which thinking levels a model takes and what each sends (:thinking-levels in model-fields,
# agent/providers.janet): false where Rust has null. Shared shapes first.
(def- cannot-stop {:off false})  # gpt-5, -mini, -nano: from Rust's opencode/github-copilot entries
(def- full-ladder {:off false :minimal false :low "low" :medium "medium" :high "high"
                   :xhigh "xhigh" :max "max"})
(def- high-only {:minimal false :low false :medium false :high "high" :xhigh false :max false})
(def- deepseek-v4 {:minimal false :low false :medium false :high "high" :xhigh "max" :max false})
(def- claude-4-6 {:minimal false :low "low" :medium "medium" :high "high" :xhigh false :max "max"})

(def model-catalog
  {:openai
   {"gpt-5.5" (merge openai-reasoning {:context 1050000 :cost [5 30 0.5 0]})
    "gpt-5.4" (merge openai-reasoning {:context 1050000 :cost [2.5 15 0.25 0]})
    "gpt-5.4-mini" (merge openai-reasoning {:cost [0.75 4.5 0.075 0]})
    "gpt-5.2" (merge openai-reasoning {:cost [1.75 14 0.175 0]})
    "gpt-5.1" (merge openai-reasoning {:cost [1.25 10 0.125 0]})
    "gpt-5" (merge openai-reasoning {:thinking-levels cannot-stop :cost [1.25 10 0.125 0]})
    "gpt-5-mini" (merge openai-reasoning {:thinking-levels cannot-stop :cost [0.25 2 0.025 0]})
    "gpt-5-nano" (merge openai-reasoning {:thinking-levels cannot-stop :cost [0.05 0.4 0.005 0]})
    "gpt-4.1" {:reasoning false :context 1047576 :max-output 32768 :cost [2 8 0.5 0]}
    "gpt-4o" {:reasoning false :context 128000 :max-output 16384 :cost [2.5 10 1.25 0]}
    "gpt-4" {:reasoning false :context 8192 :max-output 8192 :cost [30 60 0 0]}}
   :anthropic
   {"claude-opus-5-5" (merge always {:context 1000000 :max-output 128000 :cost [4 20 0.2 5]})
    "claude-mythos-5" always
    "claude-haiku-5" adaptive
    "claude-fable-5" (merge (claude always 1000000 128000 10 50)
                            {:thinking-levels {:off false :xhigh "xhigh" :max "max"}})
    "claude-opus-5" (claude adaptive 1000000 128000 5 25)
    "claude-sonnet-5" (claude adaptive 1000000 128000 2 10)
    "claude-opus-4-8" (claude adaptive 1000000 128000 5 25)
    "claude-opus-4-7" (claude adaptive 1000000 128000 5 25)
    "claude-opus-4-6" (claude adaptive 1000000 128000 5 25)
    "claude-sonnet-4-6" (claude adaptive 1000000 128000 3 15)
    "claude-opus-4-5" (claude budget 200000 64000 5 25)
    "claude-sonnet-4-5" (claude budget 200000 64000 3 15)
    "claude-haiku-4-5" (claude budget 200000 64000 1 5)}
   :google
   {"gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536 :cost [2 12 0.2 0]}
    "gemini-3-flash-preview" {:reasoning true :context 1048576 :max-output 65536 :cost [0.5 3 0.05 0]}
    "gemini-2.5-pro" {:reasoning true :context 1048576 :max-output 65536 :cost [1.25 10 0.125 0]}
    "gemini-2.5-flash" {:reasoning true :context 1048576 :max-output 65536 :cost [0.3 2.5 0.03 0]}
    "gemini-2.5-flash-lite" {:reasoning true :context 1048576 :max-output 65536 :cost [0.1 0.4 0.01 0]}}
   :openrouter
   {"~anthropic/claude-fable-latest" {:reasoning true :context 1000000 :max-output 128000
                                      :cost [10 50 0.25 12.5] :thinking-levels full-ladder}
    "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                 :cost [5 25 0.5 6.25]}
    "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                   :cost [3 15 0.3 3.75]}
    "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0.5 0]}
    "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                     :cost [2 12 0.2 0]}}
   :prime-inference
   {"anthropic/claude-fable-5" {:reasoning true :context 1000000 :max-output 128000
                                :cost [10 50 1 12.5] :thinking-levels full-ladder}
    "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                 :cost [5 25 0.5 6.25] :thinking-levels claude-4-6}
    "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                   :cost [3 15 0.3 3.75] :thinking-levels claude-4-6}
    "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0 0]
                      :thinking-levels {:minimal false :low "low" :medium "medium" :high "high"
                                        :xhigh "xhigh" :max false}}
    "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                     :cost [2 12 0 0]
                                     :thinking-levels {:off false :minimal false :low "low"
                                                       :medium "medium" :high "high"
                                                       :xhigh false :max false}}
    "deepseek/deepseek-v4-pro" {:reasoning true :context 1048576 :max-output 384000
                                :cost [1.91 3.83 0 0] :thinking-levels deepseek-v4
                                :thinking-format :deepseek :reasoning-content true}
    "moonshotai/kimi-k2.6" {:reasoning true :context 262144 :max-output 262144
                            :cost [0.95 4 0 0] :thinking-levels high-only
                            :thinking-format :openrouter :reasoning-effort false}
    "z-ai/glm-5.3" {:reasoning true :context 1310720 :max-output 262144 :cost [1.4 4.4 0 0]
                    :thinking-levels {:off false :minimal false :low "low" :medium false
                                      :high "high" :xhigh false :max "max"}
                    :reasoning-effort false}
    "qwen/qwen3-coder" {:reasoning false :context 262144 :max-output 65536
                        :cost [0.975 4.875 0 0]}}
   :deepseek
   {"deepseek-v4-flash" {:reasoning true :context 1000000 :max-output 384000
                         :cost [0.14 0.28 0.0028 0] :thinking-levels deepseek-v4}}
   :groq
   {"llama-3.1-8b-instant" {:reasoning false :context 131072 :max-output 131072 :cost [0.05 0.08 0 0]}}
   :cerebras
   {"gemma-4-31b" {:reasoning true :context 131072 :max-output 40960 :cost [0.99 1.49 0 0]}}
   :xai
   {"grok-4.20-0309-non-reasoning" {:reasoning false :context 1000000 :max-output 30000
                                    :cost [1.25 2.5 0.2 0]}}
   :together
   {"zai-org/GLM-5.3" {:reasoning true :context 1048575 :max-output 131072
                       :cost [1.4 4.4 0.26 0] :developer-role false}}
   :moonshotai
   {"kimi-k2-0711-preview" {:reasoning false :context 131072 :max-output 16384 :cost [0.6 2.5 0.15 0]}}
   :minimax
   {"MiniMax-M2.7" {:reasoning true :context 204800 :max-output 131072 :cost [0.3 1.2 0.06 0.375]}}
   :zai
   {"glm-5.3" {:reasoning true :context 1000000 :max-output 131072 :cost [0 0 0 0]}}})
