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

(def model-catalog
  {:openai
   {"gpt-5.5" (merge openai-reasoning {:context 1050000 :cost [5 30 0.5 0]})
    "gpt-5.4" (merge openai-reasoning {:context 1050000 :cost [2.5 15 0.25 0]})
    "gpt-5.4-mini" (merge openai-reasoning {:cost [0.75 4.5 0.075 0]})
    "gpt-5.2" (merge openai-reasoning {:cost [1.75 14 0.175 0]})
    "gpt-5.1" (merge openai-reasoning {:cost [1.25 10 0.125 0]})
    "gpt-5" (merge openai-reasoning {:thinking-off false :cost [1.25 10 0.125 0]})
    "gpt-5-mini" (merge openai-reasoning {:thinking-off false :cost [0.25 2 0.025 0]})
    "gpt-5-nano" (merge openai-reasoning {:thinking-off false :cost [0.05 0.4 0.005 0]})
    "gpt-4.1" {:reasoning false :context 1047576 :max-output 32768 :cost [2 8 0.5 0]}
    "gpt-4o" {:reasoning false :context 128000 :max-output 16384 :cost [2.5 10 1.25 0]}
    "gpt-4" {:reasoning false :context 8192 :max-output 8192 :cost [30 60 0 0]}}
   :anthropic
   {"claude-opus-5-5" always
    "claude-mythos-5" always
    "claude-haiku-5" adaptive
    "claude-fable-5" (claude always 1000000 128000 10 50)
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
                                      :cost [10 50 0.25 12.5]}
    "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                 :cost [5 25 0.5 6.25]}
    "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                   :cost [3 15 0.3 3.75]}
    "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0.5 0]}
    "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                     :cost [2 12 0.2 0]}}
   :prime-inference
   {"anthropic/claude-fable-5" {:reasoning true :context 1000000 :max-output 128000
                                         :cost [10 50 1 12.5]}
             "anthropic/claude-opus-4.6" {:reasoning true :context 1000000 :max-output 128000
                                          :cost [5 25 0.5 6.25]}
             "anthropic/claude-sonnet-4.6" {:reasoning true :context 1000000 :max-output 128000
                                            :cost [3 15 0.3 3.75]}
             "openai/gpt-5.5" {:reasoning true :context 1050000 :max-output 128000 :cost [5 30 0 0]}
             "google/gemini-3.1-pro-preview" {:reasoning true :context 1048576 :max-output 65536
                                              :cost [2 12 0 0]}
             "deepseek/deepseek-v4-pro" {:reasoning true :context 1048576 :max-output 384000
                                         :cost [1.91 3.83 0 0]}
             "moonshotai/kimi-k2.6" {:reasoning true :context 262144 :max-output 262144
                                     :cost [0.95 4 0 0]}
             "z-ai/glm-5.3" {:reasoning true :context 1310720 :max-output 262144 :cost [1.4 4.4 0 0]}
             "qwen/qwen3-coder" {:reasoning false :context 262144 :max-output 65536
                                 :cost [0.975 4.875 0 0]}}
   :deepseek
   {"deepseek-v4-flash" {:reasoning true :context 1000000 :max-output 384000 :cost [0.14 0.28 0.0028 0]}}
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
