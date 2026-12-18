# Model metadata for the provider cells OMP's catalog does not carry (model-fields in
# agent/providers.janet); OMP's providers take theirs from agent/omp-catalog.janet.
# :cost is [input output cache-read cache-write] in $ per million tokens.
# Extend it from $OMP_DATA/providers.jdn (see agent/cli.janet).

(def model-catalog
  {:prime-inference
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
                        :cost [0.975 4.875 0 0]}}})
