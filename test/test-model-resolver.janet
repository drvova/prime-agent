# The command line's model selection (pa-core models/resolver.rs tests).
(import ./harness :prefix "")
(import ../src/ai/resolver :as resolver)

(defn- model [provider id name] {:provider (keyword provider) :id id :name name})

(def catalog
  [(model "anthropic" "claude-sonnet-4-5" "Sonnet")
   (model "anthropic" "claude-sonnet-4-5-20250929" "Sonnet dated")
   (model "prime-inference" "z-ai/glm-5.3" "GLM")
   (model "openrouter" "openai/gpt-4o" "GPT-4o")])

(deftest exact-and-fuzzy-matching
  (is= (catalog 0) (resolver/find-exact "anthropic/claude-sonnet-4-5" catalog))
  # Aliases beat dated versions in fuzzy matching.
  (is= {:model (catalog 0)} (resolver/resolve-cli-model nil "claude-sonnet" catalog)))

(deftest scoped-patterns-and-thinking-levels
  (def warnings @[])
  (is= @[{:model (catalog 0) :thinking nil} {:model (catalog 2) :thinking "high"}]
       (resolver/resolve-scope ["claude-sonnet" "z-ai/glm-5.3:high"] catalog |(array/push warnings $)))
  (is= @[] warnings))

(deftest a-glob-selects-every-match-and-an-empty-pattern-warns
  (def warnings @[])
  (is= @[{:model (catalog 0) :thinking "low"} {:model (catalog 1) :thinking "low"}]
       (resolver/resolve-scope ["anthropic/*:low" "nothing-like-it"] catalog |(array/push warnings $)))
  (is= @["No models match pattern \"nothing-like-it\""] warnings))

(deftest cli-provider-model-resolution
  (is= {:model (catalog 0)} (resolver/resolve-cli-model "anthropic" "claude-sonnet-4-5" catalog))
  (is= {:model (catalog 0)} (resolver/resolve-cli-model nil "anthropic/claude-sonnet-4-5" catalog))
  (is= {:error "Unknown provider \"nope\". Use \"prime-agent model list\" to see available providers/models."}
       (resolver/resolve-cli-model "nope" "x" catalog))
  (is= {:model {:provider :anthropic :id "missing-model" :name "missing-model"}
        :warning "Model \"missing-model\" not found for provider \"anthropic\". Using custom model id."}
       (resolver/resolve-cli-model "anthropic" "missing-model" catalog))
  (is= {:error "Model \"gone\" not found. Use \"prime-agent model list\" to see available models."}
       (resolver/resolve-cli-model nil "gone" catalog)))

(deftest a-level-suffix-sets-the-thinking-level
  (is= {:model (catalog 0) :thinking "high"} (resolver/resolve-cli-model "anthropic" "claude-sonnet-4-5:high" catalog)))

(deftest openrouter-slash-ids-resolve-without-provider-inference
  (is= {:model (catalog 3)} (resolver/resolve-cli-model nil "openai/gpt-4o" catalog)))

(deftest equal-ids-pick-the-last-catalog-entry-and-a-provider-without-a-default-has-no-custom-id
  # Rust's max_by keeps the last of equal ids.
  (def twins [(model "zai" "glm-5.3" "GLM") (model "scaleway" "glm-5.3" "GLM")])
  (is= {:model (twins 1)} (resolver/resolve-cli-model nil "glm-5." twins))
  # build_fallback_model needs the provider's default model.
  (is= {:error "Model \"acme/other\" not found. Use \"prime-agent model list\" to see available models."}
       (resolver/resolve-cli-model "acme" "other" [(model "acme" "one" "One")])))

(report)
