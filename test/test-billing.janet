# The billing-mode classifier (pa-ai billing.rs `each_rule_classifies_its_call`).
(use ./harness)
(import ../src/ai/billing :as billing)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/transcript :as transcript)

(deftest each-rule-classifies-its-call
  (def priced [3 15 0.3 3.75])
  (def unpriced [0 0 0 0])
  (defn call [provider base-url credential catalog-cost recorded-cost]
    (billing/classify {:provider provider :base-url base-url :credential credential
                       :catalog-cost catalog-cost :recorded-cost recorded-cost}))
  (def anthropic "https://api.anthropic.com")
  (is= @[{:mode "free"}
         {:mode "free"}
         {:mode "plan" :providerQuota true}
         {:mode "plan" :providerQuota true}
         {:mode "plan" :providerQuota false}
         {:mode "plan" :providerQuota true}
         {:mode "pay_as_you_go" :source "provider_reported"}
         {:mode "pay_as_you_go" :source "catalog"}
         {:mode "unknown"}]
       @[# 1. A private endpoint, and a keyless provider on a local host name.
         (call "vllm" "http://192.168.1.20/v1" :metered-key priced 0.5)
         (call "ollama" "http://gpu-box/v1" :none unpriced 0)
         # 2. A subscription sign-in, and a Claude subscription token pasted as a key.
         (call "openai-codex" "https://chatgpt.com/x" :oauth priced 0.2)
         (call "anthropic" anthropic :subscription-token-key priced 0.2)
         # 3. A compiled plan provider (the zai coding endpoint), and one with its own usage windows.
         (call "zai" "https://api.z.ai/api/coding/paas/v4" :metered-key priced 0.1)
         (call "synthetic" "https://api.synthetic.new/openai/v1" :metered-key priced 0.1)
         # 4. A provider that prices its own calls.
         (call "openrouter" "https://openrouter.ai/api/v1" :metered-key priced 0.1)
         # 5. Catalog rates.
         (call "anthropic" anthropic :metered-key priced 0.1)
         # 6. No price known.
         (call "acme" "https://api.acme.example/v1" :metered-key unpriced 0)])
  # Only 0.0.0.0 is the unspecified address; the rest of 0/8 is not local.
  (is= [{:mode "free"} {:mode "unknown"}]
       [(call "acme" "http://0.0.0.0:8000/v1" :metered-key unpriced 0)
        (call "acme" "http://0.1.2.3/v1" :metered-key unpriced 0)])
  # The stored sign-in names the kind; a key alone names its shape.
  (is= @[:oauth :token-exchange :subscription-token-key :metered-key :none]
       @[(billing/credential-kind {"type" "oauth"} "sk-env")
         (billing/credential-kind {"type" "token_exchange"} nil)
         (billing/credential-kind nil "sk-ant-oat01-x")
         (billing/credential-kind {"type" "api_key" "key" "ANTHROPIC_API_KEY"} "sk-ant-api")
         (billing/credential-kind nil nil)]))

(deftest a-session-stamps-each-reply-and-the-transcript-keeps-it
  (def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-billing-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
  (os/mkdir tmp)
  (def st (log/open (string tmp "/agent.wal")))
  (def s (session/open st "b1" {:dir tmp :create true :cwd tmp :model "faux" :script @[{:text "fine"}]}))
  (defer (do (session/close s) (os/execute ["rm" "-rf" tmp] :p))
    (session/turn st s "hi")
    (def reply (last (filter |(= ($ :role) :assistant) (s :messages))))
    # The faux model has no endpoint, key or price: no price is known.
    (is= {:mode "unknown"} (get-in reply [:usage :billing]))
    (is= {:mode "unknown"} (get-in (transcript/message-row reply {:id "e1" :ms 0}) [:message :usage :billing]))))

(report)
