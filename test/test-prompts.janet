# The model-prompts rule map, from pa_core::prompts::model_prompts's tests.
(use ./harness)
(import ../src/model_prompts :as mp)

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

(os/execute ["rm" "-rf" tmp] :p)
(report)
