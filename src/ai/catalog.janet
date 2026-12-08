# The compiled fallback model catalog: every provider's models, as data.
#
# Ported entry for entry from pa-ai's models_generated.rs (itself hand
# maintained, with no generator); keep the two in step by hand. Prices are
# dollars per million tokens; :thinking-levels maps a thinking level to the
# provider's own name for it (:null marks a level the model does not take);
# :compat carries the provider's wire quirks under their models.json names.

(def entries
  "The catalog entries, in the Rust table's order."
  [{:provider :aiand
    :id "moonshotai/kimi-k3.1-pro"
    :name "Kimi K3.1 Pro"
    :api "openai-completions"
    :base-url "https://api.aiand.com/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 10
    :cache-read-price 0.2
    :cache-write-price 0
    :context 1048576
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :aimlapi
    :id "zhipu/glm-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.aimlapi.com/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.82
    :output-price 5.72
    :cache-read-price 0
    :cache-write-price 0
    :context 1024000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :alibaba-coding-plan
    :id "qwen3.7-plus"
    :name "Qwen3.7 Plus"
    :api "openai-completions"
    :base-url "https://coding-intl.dashscope.aliyuncs.com/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false :thinkingFormat "qwen"}}
   {:provider :alibaba-coding-plan-cn
    :id "qwen3.7-plus"
    :name "Qwen3.7 Plus"
    :api "openai-completions"
    :base-url "https://coding.dashscope.aliyuncs.com/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false :thinkingFormat "qwen"}}
   {:provider :amazon-bedrock
    :id "amazon.nova-2-lite-v1:0"
    :name "Nova 2 Lite"
    :api "bedrock-converse-stream"
    :base-url "https://bedrock-runtime.us-east-1.amazonaws.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.33
    :output-price 2.75
    :cache-read-price 0
    :cache-write-price 0
    :context 128000
    :max-output 4096}
   {:provider :amazon-bedrock
    :id "au.anthropic.claude-haiku-4-5-20251001-v1:0"
    :name "Claude Haiku 4.5 (AU)"
    :api "bedrock-converse-stream"
    :base-url "https://bedrock-runtime.ap-southeast-2.amazonaws.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 1
    :output-price 5
    :cache-read-price 0.1
    :cache-write-price 1.25
    :context 200000
    :max-output 64000}
   {:provider :amazon-bedrock
    :id "eu.anthropic.claude-fable-5"
    :name "Claude Fable 5 (EU)"
    :api "bedrock-converse-stream"
    :base-url "https://bedrock-runtime.eu-central-1.amazonaws.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 11
    :output-price 55
    :cache-read-price 1.1
    :cache-write-price 13.75
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :xhigh "xhigh" :max "max"}}
   {:provider :amazon-bedrock
    :id "jp.anthropic.claude-haiku-4-5-20251001-v1:0"
    :name "Claude Haiku 4.5 (JP)"
    :api "bedrock-converse-stream"
    :base-url "https://bedrock-runtime.ap-northeast-1.amazonaws.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 1
    :output-price 5
    :cache-read-price 0.1
    :cache-write-price 1.25
    :context 200000
    :max-output 64000}
   {:provider :anthropic
    :id "claude-fable-5"
    :name "Claude Fable 5"
    :api "anthropic-messages"
    :base-url "https://api.anthropic.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :xhigh "xhigh" :max "max"}}
   {:provider :azure-openai-responses
    :id "gpt-4"
    :name "GPT-4"
    :api "azure-openai-responses"
    :base-url ""
    :reasoning false
    :input ["text"]
    :input-price 30
    :output-price 60
    :cache-read-price 0
    :cache-write-price 0
    :context 8192
    :max-output 8192}
   {:provider :baseten
    :id "zai-org/GLM-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://inference.baseten.co/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.14
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :cerebras
    :id "gemma-4-31b"
    :name "Gemma 4 31B IT"
    :api "openai-completions"
    :base-url "https://api.cerebras.ai/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.99
    :output-price 1.49
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 40960}
   {:provider :charm-hyper
    :id "glm-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://hyper.charm.land/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.52432
    :output-price 4.79072
    :cache-read-price 0.283088
    :cache-write-price 0
    :context 1000000
    :max-output 128000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :chutes
    :id "deepseek-ai/DeepSeek-V4-Flash-0731-TEE"
    :name "DeepSeek V4 Flash 0731 (TEE)"
    :api "openai-completions"
    :base-url "https://llm.chutes.ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.44
    :output-price 1.32
    :cache-read-price 0.044
    :cache-write-price 0
    :context 1048576
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :cloudflare-ai-gateway
    :id "claude-fable-5"
    :name "Claude Fable 5"
    :api "anthropic-messages"
    :base-url "https://gateway.ai.cloudflare.com/v1/{CLOUDFLARE_ACCOUNT_ID}/{CLOUDFLARE_GATEWAY_ID}/anthropic"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :xhigh "xhigh" :max "max"}}
   {:provider :cloudflare-ai-gateway
    :id "gpt-4.1"
    :name "GPT-4.1"
    :api "openai-responses"
    :base-url "https://gateway.ai.cloudflare.com/v1/{CLOUDFLARE_ACCOUNT_ID}/{CLOUDFLARE_GATEWAY_ID}/openai"
    :reasoning false
    :input ["text" "image"]
    :input-price 2
    :output-price 8
    :cache-read-price 0.5
    :cache-write-price 0
    :context 1047576
    :max-output 32768}
   {:provider :cloudflare-workers-ai
    :id "@cf/deepseek-ai/deepseek-v4-flash-0731"
    :name "DeepSeek V4 Flash 0731"
    :api "openai-completions"
    :base-url "https://api.cloudflare.com/client/v4/accounts/{CLOUDFLARE_ACCOUNT_ID}/ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.44
    :output-price 1.32
    :cache-read-price 0.014
    :cache-write-price 0
    :context 1310720
    :max-output 1048576
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek" :sendSessionAffinityHeaders true}}
   {:provider :deepinfra
    :id "deepseek-ai/DeepSeek-V4-Flash-0731"
    :name "DeepSeek V4 Flash 0731"
    :api "openai-completions"
    :base-url "https://api.deepinfra.com/v1/openai"
    :reasoning true
    :input ["text"]
    :input-price 0.06
    :output-price 0.18
    :cache-read-price 0.015
    :cache-write-price 0
    :context 1048576
    :max-output 384000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :deepseek
    :id "deepseek-v4-flash"
    :name "DeepSeek V4 Flash"
    :api "openai-completions"
    :base-url "https://api.deepseek.com"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0.0028
    :cache-write-price 0
    :context 1000000
    :max-output 384000
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek"}}
   {:provider :firepass
    :id "accounts/fireworks/routers/kimi-fast-latest"
    :name "Kimi K3 Fast (Fire Pass)"
    :api "openai-completions"
    :base-url "https://api.fireworks.ai/inference/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1040000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :fireworks
    :id "accounts/fireworks/models/deepseek-v4-flash-0731"
    :name "DeepSeek V4 Flash 0731"
    :api "anthropic-messages"
    :base-url "https://api.fireworks.ai/inference"
    :reasoning true
    :input ["text"]
    :input-price 0.22
    :output-price 0.66
    :cache-read-price 0.007
    :cache-write-price 0
    :context 1000000
    :max-output 384000}
   {:provider :fireworks
    :id "accounts/fireworks/models/glm-5p3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.fireworks.ai/inference/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.26
    :cache-write-price 0
    :context 1048573
    :max-output 262144
    :thinking-levels {:minimal :null :low "low" :medium :null :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :github-copilot
    :id "claude-fable-5"
    :name "Claude Fable 5"
    :api "anthropic-messages"
    :base-url "https://api.individual.githubcopilot.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :xhigh "xhigh" :max "max"}
    :headers {"User-Agent" "GitHubCopilotChat/0.48.1" "Editor-Version" "vscode/1.136.1" "Editor-Plugin-Version" "copilot-chat/0.48.1" "Copilot-Integration-Id" "vscode-chat"}}
   {:provider :github-copilot
    :id "gemini-3.5-flash"
    :name "Gemini 3.5 Flash"
    :api "openai-completions"
    :base-url "https://api.individual.githubcopilot.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.5
    :output-price 9
    :cache-read-price 0.15
    :cache-write-price 0
    :context 200000
    :max-output 64000
    :headers {"User-Agent" "GitHubCopilotChat/0.48.1" "Editor-Version" "vscode/1.136.1" "Editor-Plugin-Version" "copilot-chat/0.48.1" "Copilot-Integration-Id" "vscode-chat"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false}}
   {:provider :github-copilot
    :id "gpt-5-mini"
    :name "GPT-5 Mini"
    :api "openai-responses"
    :base-url "https://api.individual.githubcopilot.com"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.25
    :output-price 2
    :cache-read-price 0.025
    :cache-write-price 0
    :context 264000
    :max-output 64000
    :thinking-levels {:off :null}
    :headers {"User-Agent" "GitHubCopilotChat/0.48.1" "Editor-Version" "vscode/1.136.1" "Editor-Plugin-Version" "copilot-chat/0.48.1" "Copilot-Integration-Id" "vscode-chat"}}
   {:provider :gmi-cloud
    :id "deepseek-ai/DeepSeek-V4-Flash"
    :name "DeepSeek V4 Flash"
    :api "openai-completions"
    :base-url "https://api.gmi-serving.com/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 384000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :google
    :id "gemini-2.5-flash"
    :name "Gemini 2.5 Flash"
    :api "google-generative-ai"
    :base-url "https://generativelanguage.googleapis.com/v1beta"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.3
    :output-price 2.5
    :cache-read-price 0.03
    :cache-write-price 0
    :context 1048576
    :max-output 65536}
   {:provider :google-vertex
    :id "gemini-1.5-flash"
    :name "Gemini 1.5 Flash (Vertex)"
    :api "google-vertex"
    :base-url "https://{location}-aiplatform.googleapis.com"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.075
    :output-price 0.3
    :cache-read-price 0.01875
    :cache-write-price 0
    :context 1000000
    :max-output 8192}
   {:provider :groq
    :id "llama-3.1-8b-instant"
    :name "Llama 3.1 8B"
    :api "openai-completions"
    :base-url "https://api.groq.com/openai/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.05
    :output-price 0.08
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 131072}
   {:provider :huggingface
    :id "deepseek-ai/DeepSeek-R1"
    :name "DeepSeek-R1"
    :api "openai-completions"
    :base-url "https://router.huggingface.co/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.7
    :output-price 2.5
    :cache-read-price 0
    :cache-write-price 0
    :context 64000
    :max-output 32768
    :compat {:supportsDeveloperRole false}}
   {:provider :kimi-coding
    :id "k3"
    :name "Kimi K3"
    :api "anthropic-messages"
    :base-url "https://api.kimi.com/coding"
    :reasoning true
    :input ["text" "image"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 131072
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high :null :xhigh :null :max "max"}
    :headers {"User-Agent" "KimiCLI/1.5"}}
   {:provider :meta
    :id "muse-spark-1.1"
    :name "Muse Spark 1.1"
    :api "openai-responses"
    :base-url "https://api.meta.ai/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.25
    :output-price 4.25
    :cache-read-price 0.15
    :cache-write-price 0
    :context 1048576
    :max-output 131072}
   {:provider :minimax
    :id "MiniMax-M2.7"
    :name "MiniMax-M2.7"
    :api "anthropic-messages"
    :base-url "https://api.minimax.io/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.3
    :output-price 1.2
    :cache-read-price 0.06
    :cache-write-price 0.375
    :context 204800
    :max-output 131072}
   {:provider :minimax-cn
    :id "MiniMax-M2.7"
    :name "MiniMax-M2.7"
    :api "anthropic-messages"
    :base-url "https://api.minimaxi.com/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.3
    :output-price 1.2
    :cache-read-price 0.06
    :cache-write-price 0.375
    :context 204800
    :max-output 131072}
   {:provider :minimax-code
    :id "MiniMax-M3.1-Flash"
    :name "MiniMax-M3.1-Flash"
    :api "anthropic-messages"
    :base-url "https://api.minimax.io/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072}
   {:provider :minimax-code-cn
    :id "MiniMax-M3.1-Flash"
    :name "MiniMax-M3.1-Flash"
    :api "anthropic-messages"
    :base-url "https://api.minimax.cn/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072}
   {:provider :mistral
    :id "codestral-latest"
    :name "Codestral (latest)"
    :api "mistral-conversations"
    :base-url "https://api.mistral.ai"
    :reasoning false
    :input ["text"]
    :input-price 0.3
    :output-price 0.9
    :cache-read-price 0
    :cache-write-price 0
    :context 256000
    :max-output 4096}
   {:provider :moonshotai
    :id "kimi-k2-0711-preview"
    :name "Kimi K2 0711"
    :api "openai-completions"
    :base-url "https://api.moonshot.ai/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.6
    :output-price 2.5
    :cache-read-price 0.15
    :cache-write-price 0
    :context 131072
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :moonshotai-cn
    :id "kimi-k2-0711-preview"
    :name "Kimi K2 0711"
    :api "openai-completions"
    :base-url "https://api.moonshot.cn/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.6
    :output-price 2.5
    :cache-read-price 0.15
    :cache-write-price 0
    :context 131072
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :nanogpt
    :id "openai/gpt-5.5"
    :name "GPT 5.5"
    :api "openai-completions"
    :base-url "https://api.nano-gpt.com/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 30
    :cache-read-price 0.5
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :novita
    :id "moonshotai/kimi-k2.7-code"
    :name "Kimi K2.7 Code"
    :api "openai-completions"
    :base-url "https://api.novita.ai/openai"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.95
    :output-price 4
    :cache-read-price 0.19
    :cache-write-price 0
    :context 262144
    :max-output 262144
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :nvidia
    :id "nvidia/nemotron-3-ultra-550b-a55b"
    :name "Nemotron 3 Ultra 550B A55B"
    :api "openai-completions"
    :base-url "https://integrate.api.nvidia.com/v1"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 65536
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :openai
    :id "gpt-4"
    :name "GPT-4"
    :api "openai-responses"
    :base-url "https://api.openai.com/v1"
    :reasoning false
    :input ["text"]
    :input-price 30
    :output-price 60
    :cache-read-price 0
    :cache-write-price 0
    :context 8192
    :max-output 8192}
   {:provider :openai-codex
    :id "gpt-5.1"
    :name "GPT-5.1"
    :api "openai-codex-responses"
    :base-url "https://chatgpt.com/backend-api"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.25
    :output-price 10
    :cache-read-price 0.125
    :cache-write-price 0
    :context 272000
    :max-output 128000}
   {:provider :opencode
    :id "big-pickle"
    :name "Big Pickle"
    :api "openai-completions"
    :base-url "https://opencode.ai/zen/v1"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 200000
    :max-output 32000}
   {:provider :opencode
    :id "claude-fable-5"
    :name "Claude Fable 5"
    :api "anthropic-messages"
    :base-url "https://opencode.ai/zen"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :xhigh "xhigh" :max "max"}}
   {:provider :opencode
    :id "gemini-3-flash"
    :name "Gemini 3 Flash"
    :api "google-generative-ai"
    :base-url "https://opencode.ai/zen/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.5
    :output-price 3
    :cache-read-price 0.05
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null}}
   {:provider :opencode
    :id "gpt-5"
    :name "GPT-5"
    :api "openai-responses"
    :base-url "https://opencode.ai/zen/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.07
    :output-price 8.5
    :cache-read-price 0.107
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:off :null}}
   {:provider :opencode-go
    :id "deepseek-v4-flash"
    :name "DeepSeek V4 Flash"
    :api "openai-completions"
    :base-url "https://opencode.ai/zen/go/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.22
    :output-price 0.66
    :cache-read-price 0.007
    :cache-write-price 0
    :context 1000000
    :max-output 384000
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek"}}
   {:provider :opencode-go
    :id "gpt-5.6-luna"
    :name "GPT-5.6 Luna"
    :api "openai-responses"
    :base-url "https://opencode.ai/zen/go/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.2
    :output-price 1.2
    :cache-read-price 0.02
    :cache-write-price 0.25
    :context 1050000
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :xhigh "xhigh" :max "max"}}
   {:provider :opencode-go
    :id "minimax-m3"
    :name "MiniMax-M3"
    :api "anthropic-messages"
    :base-url "https://opencode.ai/zen/go"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.3
    :output-price 1.2
    :cache-read-price 0.06
    :cache-write-price 0
    :context 1000000
    :max-output 131072}
   {:provider :openrouter
    :id "~anthropic/claude-fable-latest"
    :name "Anthropic: Claude Fable Latest"
    :api "openai-completions"
    :base-url "https://openrouter.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 0.25
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}}
   {:provider :prime-inference
    :id "anthropic/claude-fable-5"
    :name "Claude Fable 5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-fable-5.1"
    :name "Claude Fable 5.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 1
    :cache-write-price 12.5
    :context 1000000
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-haiku-4.5"
    :name "Claude Haiku 4.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1
    :output-price 5
    :cache-read-price 0.1
    :cache-write-price 1.25
    :context 200000
    :max-output 64000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-4.1"
    :name "Claude Opus 4.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 15
    :output-price 75
    :cache-read-price 1.5
    :cache-write-price 18.75
    :context 200000
    :max-output 32000
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-4.5"
    :name "Claude Opus 4.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 25
    :cache-read-price 0.5
    :cache-write-price 6.25
    :context 200000
    :max-output 64000
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-4.6"
    :name "Claude Opus 4.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 25
    :cache-read-price 0.5
    :cache-write-price 6.25
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-4.7"
    :name "Claude Opus 4.7"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 25
    :cache-read-price 0.5
    :cache-write-price 6.25
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-4.8"
    :name "Claude Opus 4.8"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 25
    :cache-read-price 0.5
    :cache-write-price 6.25
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-opus-5"
    :name "Claude Opus 5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 25
    :cache-read-price 0.5
    :cache-write-price 6.25
    :context 1000000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-sonnet-4"
    :name "Claude Sonnet 4"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 3
    :output-price 15
    :cache-read-price 0.30000000000000004
    :cache-write-price 3.75
    :context 200000
    :max-output 64000
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-sonnet-4.5"
    :name "Claude Sonnet 4.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 3
    :output-price 15
    :cache-read-price 0.30000000000000004
    :cache-write-price 3.75
    :context 200000
    :max-output 64000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-sonnet-4.6"
    :name "Claude Sonnet 4.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 3
    :output-price 15
    :cache-read-price 0.30000000000000004
    :cache-write-price 3.75
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "anthropic/claude-sonnet-5"
    :name "Claude Sonnet 5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 10
    :cache-read-price 0.2
    :cache-write-price 2.5
    :context 1000000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-chat"
    :name "Deepseek Chat"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.4
    :output-price 1.3
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-chat-v3-0324"
    :name "Deepseek Chat V3 0324"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.27
    :output-price 1.12
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 147456
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-chat-v3.1"
    :name "Deepseek Chat V3.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 1.7
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 144900
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v3.1-terminus"
    :name "Deepseek V3.1 Terminus"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.27
    :output-price 1
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 32768
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v3.2"
    :name "Deepseek V3.2"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.3705
    :output-price 1.1115
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 65536
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v3.2-exp"
    :name "Deepseek V3.2 EXP"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.27
    :output-price 0.41
    :cache-read-price 0
    :cache-write-price 0
    :context 163840
    :max-output 65536
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v4-flash"
    :name "Deepseek V4 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.44
    :output-price 1.32
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 384000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v4-flash-0731"
    :name "Deepseek V4 Flash 0731"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.44
    :output-price 1.32
    :cache-read-price 0
    :cache-write-price 0
    :context 1310720
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "deepseek/deepseek-v4-pro"
    :name "Deepseek V4 PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.91
    :output-price 3.83
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 384000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "max" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :requiresReasoningContentOnAssistantMessages true :thinkingFormat "deepseek" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-2.5-flash"
    :name "Gemini 2.5 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.3
    :output-price 2.5
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65535
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-2.5-flash-lite"
    :name "Gemini 2.5 Flash Lite"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.1
    :output-price 0.4
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65535
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-2.5-pro"
    :name "Gemini 2.5 PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.25
    :output-price 10
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3-flash-preview"
    :name "Gemini 3 Flash Preview"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.5
    :output-price 3
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3.1-pro-preview"
    :name "Gemini 3.1 PRO Preview"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 12
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3.5-flash"
    :name "Gemini 3.5 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.5
    :output-price 9
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3.6-flash"
    :name "Gemini 3.6 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.5
    :output-price 7.5
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3.7-flash"
    :name "Gemini 3.7 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.35
    :output-price 6.75
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemini-3.8-flash"
    :name "Gemini 3.8 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.75
    :output-price 3.75
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 65536
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "google/gemma-3-27b-it"
    :name "Gemma 3 27B IT"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.119
    :output-price 0.3
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 117964
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "meta-llama/Llama-3.2-1B-Instruct"
    :name "Llama 3.2 1B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.027
    :output-price 0.201
    :cache-read-price 0
    :cache-write-price 0
    :context 60000
    :max-output 54000
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "meta-llama/Llama-3.2-3B-Instruct"
    :name "Llama 3.2 3B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.0509
    :output-price 0.335
    :cache-read-price 0
    :cache-write-price 0
    :context 80000
    :max-output 80000
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "meta-llama/llama-3.3-70b-instruct"
    :name "Llama 3.3 70B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 1.04
    :output-price 2.253
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "meta-llama/llama-4-maverick"
    :name "Llama 4 Maverick"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.35
    :output-price 1.15
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 115200
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "minimax/minimax-m2.5"
    :name "Minimax M2.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 2.4
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "minimax/minimax-m2.7"
    :name "Minimax M2.7"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 2.4
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 131072
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "minimax/minimax-m3"
    :name "Minimax M3"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.3
    :output-price 1.2
    :cache-read-price 0
    :cache-write-price 0
    :context 524288
    :max-output 512000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "mistralai/mistral-large-2512"
    :name "Mistral Large 2512"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.5
    :output-price 1.5
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 209715
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "mistralai/mistral-nemo"
    :name "Mistral Nemo"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.165
    :output-price 0.17
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "mistralai/mistral-small-2603"
    :name "Mistral Small 2603"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.165
    :output-price 0.66
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 209715
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "mistralai/mixtral-8x22b-instruct"
    :name "Mixtral 8X22B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 2.2
    :output-price 6.6
    :cache-read-price 0
    :cache-write-price 0
    :context 65536
    :max-output 52428
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "moonshotai/kimi-k2-0905"
    :name "Kimi K2 0905"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.6
    :output-price 2.5
    :cache-read-price 0
    :cache-write-price 0
    :context 98304
    :max-output 98304
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "moonshotai/kimi-k2.5"
    :name "Kimi K2.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.6
    :output-price 3
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 65535
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "moonshotai/kimi-k2.6"
    :name "Kimi K2.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.95
    :output-price 4
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 262144
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "moonshotai/kimi-k2.7-code"
    :name "Kimi K2.7 Code"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.9
    :output-price 8
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 235929
    :featured true
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "moonshotai/kimi-k3"
    :name "Kimi K3"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 3.45
    :output-price 17.25
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 1048576
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium :null :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "nvidia/nemotron-3-nano-30b-a3b"
    :name "Nemotron 3 Nano 30B A3B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.06
    :output-price 0.24
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 235929
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "nvidia/nemotron-3-super-120b-a12b"
    :name "Nemotron 3 Super 120B A12B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.3
    :output-price 0.65
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 4096
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high :null :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-4.1"
    :name "GPT 4.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 2
    :output-price 8
    :cache-read-price 0
    :cache-write-price 0
    :context 1047576
    :max-output 32768
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-4.1-mini"
    :name "GPT 4.1 Mini"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.4
    :output-price 1.6
    :cache-read-price 0
    :cache-write-price 0
    :context 1047576
    :max-output 32768
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-4.1-nano"
    :name "GPT 4.1 Nano"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.1
    :output-price 0.4
    :cache-read-price 0
    :cache-write-price 0
    :context 1047576
    :max-output 32768
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-4o"
    :name "GPT 4O"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 2.5
    :output-price 10
    :cache-read-price 0
    :cache-write-price 0
    :context 128000
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-4o-mini"
    :name "GPT 4O Mini"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.15
    :output-price 0.6
    :cache-read-price 0
    :cache-write-price 0
    :context 128000
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5"
    :name "GPT 5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.25
    :output-price 10
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5-mini"
    :name "GPT 5 Mini"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.25
    :output-price 2
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5-nano"
    :name "GPT 5 Nano"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.05
    :output-price 0.4
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.1"
    :name "GPT 5.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.25
    :output-price 10
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.2"
    :name "GPT 5.2"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.75
    :output-price 14
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.2-pro"
    :name "GPT 5.2 PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 21
    :output-price 168
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :low :null :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.3-codex"
    :name "GPT 5.3 Codex"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1.75
    :output-price 14
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.4"
    :name "GPT 5.4"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2.5
    :output-price 15
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.4-mini"
    :name "GPT 5.4 Mini"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.75
    :output-price 4.5
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.4-nano"
    :name "GPT 5.4 Nano"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.2
    :output-price 1.25
    :cache-read-price 0
    :cache-write-price 0
    :context 400000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.4-pro"
    :name "GPT 5.4 PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 30
    :output-price 180
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :featured true
    :thinking-levels {:off :null :minimal :null :low :null :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.5"
    :name "GPT 5.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 30
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6"
    :name "GPT 5.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 5
    :output-price 30
    :cache-read-price 0
    :cache-write-price 0
    :context 128000
    :max-output 8192
    :thinking-levels {:minimal :null :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-luna"
    :name "GPT 5.6 Luna"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.2
    :output-price 1.2
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-luna-pro"
    :name "GPT 5.6 Luna PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-sol"
    :name "GPT 5.6 SOL"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 30
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-sol-pro"
    :name "GPT 5.6 SOL PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 30
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-terra"
    :name "GPT 5.6 Terra"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2.5
    :output-price 15
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-5.6-terra-pro"
    :name "GPT 5.6 Terra PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2.5
    :output-price 15
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-6-astra"
    :name "GPT 6 Astra"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 10
    :output-price 50
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 128000
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-oss-120b"
    :name "GPT OSS 120B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.35
    :output-price 0.75
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 117964
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "openai/gpt-oss-20b"
    :name "GPT OSS 20B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.07
    :output-price 0.3
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 131072
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "poolside/laguna-s-2.1"
    :name "Laguna S 2.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.09
    :output-price 0.18
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "poolside/laguna-xs-2.1"
    :name "Laguna XS 2.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.06
    :output-price 0.12
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 32768
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-235b-a22b-2507"
    :name "QWEN3 235B A22B 2507"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.25
    :output-price 1
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-30b-a3b-instruct-2507"
    :name "QWEN3 30B A3B Instruct 2507"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.13
    :output-price 0.52
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 32000
    :featured true
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-8b"
    :name "QWEN3 8B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.117
    :output-price 0.455
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 8192
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-coder"
    :name "QWEN3 Coder"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.975
    :output-price 4.875
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 65536
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-coder-next"
    :name "QWEN3 Coder Next"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 0.3
    :output-price 1.5
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 235929
    :featured true
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-max"
    :name "QWEN3 MAX"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text"]
    :input-price 1.2
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 65536
    :featured true
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-vl-235b-a22b-instruct"
    :name "QWEN3 VL 235B A22B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.3
    :output-price 1.5
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 32768
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-vl-235b-a22b-thinking"
    :name "QWEN3 VL 235B A22B Thinking"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.98
    :output-price 4
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 32768
    :featured true
    :thinking-levels {:off :null :minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-vl-30b-a3b-instruct"
    :name "QWEN3 VL 30B A3B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.2
    :output-price 0.7
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 16384
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3-vl-8b-instruct"
    :name "QWEN3 VL 8B Instruct"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 0.117
    :output-price 0.455
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 32768
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.5-35b-a3b"
    :name "QWEN3.5 35B A3B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.25
    :output-price 1.3
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 16384
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.5-397b-a17b"
    :name "QWEN3.5 397B A17B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.6
    :output-price 3.6
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 65536
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.6-27b"
    :name "QWEN3.6 27B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.6
    :output-price 3.6
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 65536
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.6-35b-a3b"
    :name "QWEN3.6 35B A3B"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.25
    :output-price 1.25
    :cache-read-price 0
    :cache-write-price 0
    :context 262144
    :max-output 235929
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.7-flash"
    :name "QWEN3.7 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.03
    :output-price 0.13
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 65536
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "qwen/qwen3.8-max"
    :name "QWEN3.8 MAX"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :featured true
    :thinking-levels {:off :null :minimal "minimal" :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "x-ai/grok-4.20"
    :name "Grok 4.20"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 2000000
    :max-output 30000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "x-ai/grok-4.20-multi-agent"
    :name "Grok 4.20 Multi Agent"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 2000000
    :max-output 30000
    :featured true
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "x-ai/grok-4.6"
    :name "Grok 4.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 2
    :output-price 6
    :cache-read-price 0
    :cache-write-price 0
    :context 500000
    :max-output 450000
    :thinking-levels {:off :null :minimal :null :low "low" :medium "medium" :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort true :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "xiaomi/mimo-v2.5"
    :name "Mimo V2.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.168
    :output-price 0.336
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "xiaomi/mimo-v2.5-pro"
    :name "Mimo V2.5 PRO"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.48024
    :output-price 1.5
    :cache-read-price 0
    :cache-write-price 0
    :context 1050000
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :thinkingFormat "openrouter" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-4.5"
    :name "GLM 4.5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 2.2
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 98304
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-4.5-air"
    :name "GLM 4.5 AIR"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.2
    :output-price 1.1
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 98304
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-4.6"
    :name "GLM 4.6"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 2.2
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-4.7"
    :name "GLM 4.7"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.6
    :output-price 2.2
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 131072
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-4.7-flash"
    :name "GLM 4.7 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.07
    :output-price 0.4
    :cache-read-price 0
    :cache-write-price 0
    :context 202752
    :max-output 16384
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-5"
    :name "GLM 5"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1
    :output-price 3.2
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 131072
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-5.1"
    :name "GLM 5.1"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 128000
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh :null :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-5.2"
    :name "GLM 5.2"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.54
    :output-price 4.84
    :cache-read-price 0
    :cache-write-price 0
    :context 1048576
    :max-output 131072
    :featured true
    :thinking-levels {:minimal :null :low :null :medium :null :high "high" :xhigh "xhigh" :max :null}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0
    :cache-write-price 0
    :context 1310720
    :max-output 262144
    :thinking-levels {:off :null :minimal :null :low "low" :medium :null :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :prime-inference
    :id "z-ai/glm-5.3-flash"
    :name "GLM 5.3 Flash"
    :api "openai-completions"
    :base-url "https://api.pinference.ai/api/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.15
    :output-price 0.5
    :cache-read-price 0
    :cache-write-price 0
    :context 1310720
    :max-output 131072
    :thinking-levels {:off :null :minimal :null :low "low" :medium :null :high "high" :xhigh :null :max "max"}
    :compat {:supportsStore false :supportsDeveloperRole false :supportsReasoningEffort false :maxTokensField "max_tokens" :supportsStrictMode false}}
   {:provider :qianfan
    :id "deepseek-v4-pro"
    :name "DeepSeek V4 Pro"
    :api "openai-completions"
    :base-url "https://qianfan.baidubce.com/v2"
    :reasoning true
    :input ["text"]
    :input-price 1.69
    :output-price 3.38
    :cache-read-price 0.14
    :cache-write-price 0
    :context 1048576
    :max-output 384000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :sakana
    :id "fugu-max"
    :name "Fugu Max"
    :api "openai-responses"
    :base-url "https://api.sakana.ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 2
    :output-price 6
    :cache-read-price 0.25
    :cache-write-price 0
    :context 1000000
    :max-output 128000}
   {:provider :sambanova
    :id "gpt-oss-120b"
    :name "gpt-oss-120b"
    :api "openai-completions"
    :base-url "https://api.sambanova.ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 0.22
    :output-price 0.59
    :cache-read-price 0
    :cache-write-price 0
    :context 131072
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :scaleway
    :id "glm-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.scaleway.ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 2.02
    :output-price 6.18
    :cache-read-price 0
    :cache-write-price 0
    :context 256000
    :max-output 16000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :siliconflow
    :id "zai-org/GLM-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.siliconflow.com/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.26
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :siliconflow-cn
    :id "deepseek-ai/DeepSeek-V4-Pro"
    :name "DeepSeek V4 Pro"
    :api "openai-completions"
    :base-url "https://api.siliconflow.cn/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.69
    :output-price 3.38
    :cache-read-price 0.14
    :cache-write-price 0
    :context 1048576
    :max-output 384000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :stepfun
    :id "step-5-preview"
    :name "Step 5 Preview"
    :api "openai-completions"
    :base-url "https://api.stepfun.ai/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 1
    :output-price 2.7
    :cache-read-price 0.1
    :cache-write-price 0
    :context 1000000
    :max-output 65536
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :synthetic
    :id "hf:zai-org/GLM-5.3"
    :name "GLM 5.3"
    :api "anthropic-messages"
    :base-url "https://api.synthetic.new/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.26
    :cache-write-price 0
    :context 524288
    :max-output 65536}
   {:provider :synthetic
    :id "hf:zai-org/GLM-5.3-Flash"
    :name "GLM 5.3 Flash"
    :api "openai-completions"
    :base-url "https://api.synthetic.new/openai/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.15
    :output-price 0.5
    :cache-read-price 0.04
    :cache-write-price 0
    :context 524288
    :max-output 65536
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :together
    :id "zai-org/GLM-5.3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.together.ai/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.26
    :cache-write-price 0
    :context 1048575
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :umans
    :id "umans-coder"
    :name "Umans Coder"
    :api "anthropic-messages"
    :base-url "https://api.code.umans.ai"
    :reasoning true
    :input ["text" "image"]
    :input-price 0.15
    :output-price 0.6
    :cache-read-price 0.028
    :cache-write-price 0
    :context 1048576
    :max-output 131072}
   {:provider :venice
    :id "z-ai-glm-5-3"
    :name "GLM 5.3"
    :api "openai-completions"
    :base-url "https://api.venice.ai/api/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.75
    :output-price 5.5
    :cache-read-price 0.325
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :vercel-ai-gateway
    :id "alibaba/qwen-3-14b"
    :name "Qwen3-14B"
    :api "anthropic-messages"
    :base-url "https://ai-gateway.vercel.sh"
    :reasoning true
    :input ["text"]
    :input-price 0.12
    :output-price 0.24
    :cache-read-price 0
    :cache-write-price 0
    :context 40960
    :max-output 16384}
   {:provider :vercel-ai-gateway
    :id "openai/gpt-5.5"
    :name "GPT 5.5"
    :api "openai-responses"
    :base-url "https://ai-gateway.vercel.sh/v1"
    :reasoning true
    :input ["text" "image"]
    :input-price 5
    :output-price 30
    :cache-read-price 0.5
    :cache-write-price 0
    :context 1000000
    :max-output 128000}
   {:provider :vercel-ai-gateway
    :id "zai/glm-5.1"
    :name "GLM 5.1"
    :api "openai-completions"
    :base-url "https://ai-gateway.vercel.sh/v1"
    :reasoning true
    :input ["text"]
    :input-price 1.4
    :output-price 4.4
    :cache-read-price 0.26
    :cache-write-price 0
    :context 202800
    :max-output 64000
    :compat {:supportsStore false :supportsDeveloperRole false}}
   {:provider :xai
    :id "grok-4.20-0309-non-reasoning"
    :name "Grok 4.20 (Non-Reasoning)"
    :api "openai-completions"
    :base-url "https://api.x.ai/v1"
    :reasoning false
    :input ["text" "image"]
    :input-price 1.25
    :output-price 2.5
    :cache-read-price 0.2
    :cache-write-price 0
    :context 1000000
    :max-output 30000}
   {:provider :xiaomi
    :id "mimo-v2-flash"
    :name "MiMo-V2-Flash"
    :api "anthropic-messages"
    :base-url "https://api.xiaomimimo.com/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0.0028
    :cache-write-price 0
    :context 262144
    :max-output 65536}
   {:provider :xiaomi-token-plan-ams
    :id "mimo-v2-flash"
    :name "MiMo-V2-Flash"
    :api "anthropic-messages"
    :base-url "https://token-plan-ams.xiaomimimo.com/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0.0028
    :cache-write-price 0
    :context 262144
    :max-output 65536}
   {:provider :xiaomi-token-plan-cn
    :id "mimo-v2-flash"
    :name "MiMo-V2-Flash"
    :api "anthropic-messages"
    :base-url "https://token-plan-cn.xiaomimimo.com/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0.0028
    :cache-write-price 0
    :context 262144
    :max-output 65536}
   {:provider :xiaomi-token-plan-sgp
    :id "mimo-v2-flash"
    :name "MiMo-V2-Flash"
    :api "anthropic-messages"
    :base-url "https://token-plan-sgp.xiaomimimo.com/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0.14
    :output-price 0.28
    :cache-read-price 0.0028
    :cache-write-price 0
    :context 262144
    :max-output 65536}
   {:provider :zai
    :id "glm-4.7"
    :name "GLM-4.7"
    :api "openai-completions"
    :base-url "https://api.z.ai/api/coding/paas/v4"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 204800
    :max-output 131072
    :compat {:supportsDeveloperRole false :thinkingFormat "zai" :zaiToolStream true}}
   {:provider :zai
    :id "glm-5.3"
    :name "GLM-5.3"
    :api "anthropic-messages"
    :base-url "https://api.z.ai/api/anthropic"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072}
   {:provider :zhipu-coding-plan
    :id "glm-5.2"
    :name "GLM-5.2"
    :api "openai-completions"
    :base-url "https://open.bigmodel.cn/api/coding/paas/v4"
    :reasoning true
    :input ["text"]
    :input-price 0
    :output-price 0
    :cache-read-price 0
    :cache-write-price 0
    :context 1000000
    :max-output 131072
    :compat {:supportsDeveloperRole false :thinkingFormat "zai" :zaiToolStream true}}])
