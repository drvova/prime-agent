# The model-prompts rule map, from pa_core::prompts::model_prompts's tests.
(use ./harness)
(import ../src/model_prompts :as mp)
(import ../src/prompt :as prompt)
(import ../src/prompt_command :as prompt-command)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-prompts-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (++ n) (def d (string tmp "/" n)) (os/mkdir d) d)
(defn user-layer [rules]
  (def d (fresh))
  (spit (string d "/model-prompts.toml") rules)
  d)

(defn applies? [pattern selector]
  (def d (user-layer (string/format "[[rule]]\nmatch = [%j]\nfiles = [\"x.md\"]\n" pattern)))
  (spit (string d "/x.md") "X")
  (= "X" ((mp/resolve selector d :shipped-toml "" :shipped-files {}) :extras)))

(deftest documented-selector-examples-match
  (each [pattern selector expected]
        [["glm-5.3" "z-ai/glm-5.3" true]
         ["glm-5.3" "internal/glm-5.3-fast" false]
         ["glm-5.3*" "internal/glm-5.3-fast" true]
         ["internal/glm-5.3*" "prime-inference/internal/glm-5.3-fast" true]
         ["internal/glm-5.3*" "z-ai/glm-5.3-fast" false]
         ["internal/*" "prime-inference/internal/glm-5.3" true]
         ["prime-inference/anthropic/claude-fable-5.1" "anthropic/claude-fable-5.1" false]
         ["anthropic/claude-sonnet-4" "prime-inference/anthropic/claude-sonnet-4" true]
         ["GLM-5.3*" "z-ai/glm-5.3-fast" true]
         ["glm-5.3" "z-ai/glm-5.3:high" true]
         ["glm-5.3*" "z-ai/glm-5.3-fast:xhigh" true]
         ["claude-sonnet-3.5" "anthropic/claude-sonnet-3-5" false]
         ["claude-sonnet-?" "anthropic/claude-sonnet-4" true]
         ["claude-sonnet-?" "anthropic/claude-sonnet-4.5" false]
         ["{anthropic/claude-*,z-ai/glm-*}" "z-ai/glm-5.3" true]]
    (is= [pattern selector expected] [pattern selector (applies? pattern selector)])))

(deftest every-matching-rule-applies-and-shared-files-dedupe-first
  (def d (user-layer ```
[[rule]]
match = ["glm-5.3"]
files = ["a.md", "b.md"]

[[rule]]
match = ["glm-5.3*"]
files = ["./b.md", "c.md", "././a.md"]

[[rule]]
match = ["claude-*"]
files = ["a.md"]
```))
  (each x ["a" "b" "c"] (spit (string d "/" x ".md") (string/ascii-upper x)))
  (is= {:extras "A\n\nB\n\nC" :errors []} (mp/resolve "z-ai/glm-5.3" d :shipped-toml "" :shipped-files {})))

(deftest user-files-override-shipped-and-user-rules-run-last
  (def d (user-layer "[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"shared.md\", \"user-only.md\"]\n"))
  (spit (string d "/shared.md") "USER")
  (spit (string d "/user-only.md") "USER-ONLY")
  (def shipped "[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"shared.md\"]\n")
  (is= {:extras "USER\n\nUSER-ONLY" :errors []}
       (mp/resolve "z-ai/glm-5.3" d :shipped-toml shipped :shipped-files {"shared.md" "SHIPPED"}))
  (is= {:extras "SHIPPED" :errors []}
       (mp/resolve "z-ai/glm-5.3" (fresh) :shipped-toml shipped :shipped-files {"shared.md" "SHIPPED"})))

(deftest layer-problems-disable-extras-and-name-the-source
  (is= {:extras nil :errors []} (mp/resolve "z-ai/glm-5.3" (fresh) :shipped-toml "" :shipped-files {}))
  (each [text named] [["not a rule map [" "model-prompts.toml"]
                      ["[[rule]]\nmatches = [\"glm-5.3\"]\nfiles = [\"a.md\"]\n" "matches"]
                      ["[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"missing.md\"]\n" "missing.md"]
                      ["[[rule]]\nmatch = [\"glm-5.3[\"]\nfiles = [\"a.md\"]\n" "glm-5.3["]
                      ["[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"../a.md\"]\n" "../a.md"]
                      ["[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"/etc/passwd\"]\n" "/etc/passwd"]]
    (def d (user-layer text))
    (spit (string d "/a.md") "A")
    (def r (mp/resolve "z-ai/glm-5.3" d :shipped-toml "" :shipped-files {}))
    (is (nil? (r :extras)) text)
    (is (some |(and (string/find named $) (string/find "model-prompts.toml" $)) (r :errors))
        (string/format "%q: %q does not name %s" text (r :errors) named)))
  (def r (mp/resolve "z-ai/glm-5.3" (user-layer "[[rule]]\nmatch = [\"claude-*\"]\nfiles = [\"missing-user.md\"]\n")
                     :shipped-toml "[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"missing-shipped.md\"]\n"
                     :shipped-files {}))
  (is (nil? (r :extras)))
  (is (some |(string/find "missing-user.md" $) (r :errors)))
  (is (some |(string/find "missing-shipped.md" $) (r :errors)))
  (is (string/has-prefix? "[model-prompt-error]\n\nPer-model system prompt additions were not applied:\n- "
                          (mp/error-text (r :errors))))
  # No selector still checks both layers.
  (is (not (empty? ((mp/resolve nil (user-layer "not a rule map [")) :errors)))))

(deftest a-file-outside-the-agent-dir-is-rejected-through-a-symlink
  (def outside (fresh))
  (spit (string outside "/o.md") "OUTSIDE")
  (def d (user-layer "[[rule]]\nmatch = [\"glm-5.3\"]\nfiles = [\"link.md\"]\n"))
  (os/symlink (string outside "/o.md") (string d "/link.md"))
  (def r (mp/resolve "z-ai/glm-5.3" d :shipped-toml "" :shipped-files {}))
  (is (nil? (r :extras)))
  (is (some |(string/find "outside the agent directory" $) (r :errors))))

(deftest the-shipped-rules-reach-each-family-by-its-catalog-ids
  (def empty-dir (fresh))
  (defn joined [& names] (string/join (map |(string/trim (mp/shipped-files $)) names) "\n\n"))
  (def enforced (joined "tool-use-enforcement.md" "execution-discipline.md"))
  (def disciplined (joined "execution-discipline.md"))
  (each [selector extras]
        [["prime-inference/internal/glm-5.3-fast"
          (joined "bash-over-subprocess.md" "tool-use-enforcement.md" "execution-discipline.md")]
         ["accounts/fireworks/models/glm-5p3" enforced]
         ["deepseek-ai/DeepSeek-V4-Flash-0731" enforced]
         ["alibaba/qwen-3-14b" enforced]
         ["muse-spark-1.1" enforced]
         ["moonshotai/kimi-k3" disciplined]
         ["minimax/minimax-m3" disciplined]
         ["anthropic/claude-sonnet-4" nil]
         ["deepseek-ai/janus-pro" nil]]
    (is= [selector {:extras extras :errors []}] [selector (mp/resolve selector empty-dir)])))

# system_prompt.rs and prompt_command.rs

(def base-info {:api-help "(fs-read path)" :cwd "/w" :session-id "s1" :role :root})

(deftest the-default-prompt-is-layered-with-the-static-prefix-first
  (def p (prompt/build (merge base-info {:model-extras "EXTRA" :append-prompt "APPENDED"
                                         :context-files [["/w/AGENTS.md" "Project rules"]]})))
  (is= @[["core" :static] ["usage" :static] ["opinionated" :static] ["model-prompts" :static]
         ["project-context" :dynamic] ["kernel-reference" :dynamic] ["environment" :dynamic]
         ["session-role" :dynamic] ["appended-prompt" :dynamic]]
       (map |[($ :name) ($ :kind)] (p :segments)))
  (is= (string/join (map |($ :text) (filter |(= :static ($ :kind)) (p :segments))) "\n\n")
       (string/slice (p :text) 0 (p :cached-prefix-len)))
  (is (string/find "# Project Context\n\nProject-specific instructions and guidelines:\n\n## /w/AGENTS.md\n\nProject rules" (p :text)))
  (is (string/find "Working directory: /w\nConversation log: not persisted" (p :text)))
  (is (string/find "Recursive agent depth: 0 (root)" (p :text)))
  (is (string/has-suffix? "APPENDED" (p :text))))

(deftest a-custom-prompt-replaces-the-layers-and-keeps-the-tail
  (def p (prompt/build (merge base-info {:custom-prompt "CUSTOM" :model-extras "EXTRA" :role :child})))
  (is= @["custom" "kernel-reference" "environment" "session-role"] (map |($ :name) (p :segments)))
  (is= 6 (p :cached-prefix-len))
  (is (string/has-prefix? "CUSTOM\n\nKernel reference:" (p :text)))
  (is (string/find "Recursive agent depth: 1 (not root)\nYou are a sub-agent" (p :text))))

(deftest the-tail-carries-the-project-card-the-host-and-the-todo-eager-line
  (defn lines-of [p name] (string/split "\n" ((find |(= ($ :name) name) (p :segments)) :text)))
  (def p (prompt/build (merge base-info {:project-card "# Project card\n\n- Build: `make`" :todo-eager "always"
                                         :host {:system "Linux" :root false}
                                         :context-files [["/w/AGENTS.md" "Project rules"]]})))
  (is= @["project-context" "project-card" "kernel-reference" "environment" "session-role"]
       (map |($ :name) (filter |(= :dynamic ($ :kind)) (p :segments))))
  (is= "Machine: the user's own computer (Linux), not a sandbox or container: what a command does, it does to their real system. This session runs with the user's own rights, not as root. A step that needs root is the user's: give them the exact command to run themselves."
       (last (lines-of p "environment")))
  (is (string/has-prefix? "Set a todo list in your first cell" ((lines-of p "session-role") 1)))
  # "default" adds no line, and a child is never asked.
  (is= 1 (length (lines-of (prompt/build (merge base-info {:todo-eager "default"})) "session-role")))
  (is= 2 (length (lines-of (prompt/build (merge base-info {:todo-eager "always" :role :child})) "session-role"))))

(deftest the-prompt-command-reports-the-breakdown
  (is= {:model "mock/mock-1" :cwd "/w" :json true} (prompt-command/parse-args ["--model" "mock/mock-1" "--json" "--cwd" "/w"]))
  (throws (prompt-command/parse-args ["--bogus"]) "unknown option \"--bogus\"")
  (throws (prompt-command/parse-args ["--model"]) "--model requires a value")
  (def agent (fresh))
  (def proj (fresh))
  (def [built errors] (prompt-command/assemble proj agent "z-ai/glm-5.3"))
  (is= [] errors)
  (is (string/has-prefix? "You are Prime Agent" (built :text)))
  (each s (built :segments)
    (def at (string/find (s :text) (built :text)))
    (is= [(s :name) (= :static (s :kind))] [(s :name) (< at (built :cached-prefix-len))]))
  (is (string/find "cached prefix: " (prompt/breakdown-text built)))
  (def j (json/decode (json/encode (prompt/breakdown-json built))))
  (is= (built :cached-prefix-len) (j :cachedPrefixLen))
  (is= ["core" "static" "prompts/layers/core.md"] (let [s (first (j :segments))] [(s :name) (s :kind) (s :source)])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
