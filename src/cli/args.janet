# The top-level arguments (pa-cli `args.rs`): a hand-written parser, as the
# Rust release's, because `--resume` and `--print` optionally take the next
# word and each refusal has its own words. Diagnostics are collected, not
# raised: the caller prints them and exits 1 on any.
#
# Besides the Rust flags, the port keeps three of its own: --agent-dir (the
# Rust build reads PRIME_AGENT_CODING_AGENT_DIR only), --script (a faux
# model's answers, for offline runs and tests) and --session (the id a run
# opens or creates).

(def thinking-levels "The reasoning levels --thinking takes." ["off" "minimal" "low" "medium" "high" "xhigh" "max"])

(def modes "The values --mode takes." ["text" "json" "rpc" "acp" "daemon"])

(def- freeform-value-flags "Value flags whose text may start with one dash." ["--goal" "--autonomous-gate"])
(def- prompt-value-flags "Value flags whose text may look like a long option." ["--system-prompt" "--append-system-prompt"])

(def- u32-max 4294967295)
(def- u64-max-text "18446744073709551615")

(defn- positive-integer
  ```The value as a positive integer of at most `width` (:u32 or :u64), else nil
  with the flag's refusal pushed. A u64 bound past Janet's exact integers
  is checked on the digits.```
  [value flag diagnostics width]
  (def text (string/trim value))
  (def digits (peg/match ~(* (opt "+") (capture (some (range "09"))) -1) text))
  (def ok
    (when digits
      (def d (string/triml (first digits) "0"))
      (and (not (empty? d))
           (if (= width :u32)
             (and (<= (length d) 10) (<= (scan-number d) u32-max))
             (or (< (length d) 20) (and (= (length d) 20) (<= d u64-max-text)))))))
  (if ok
    (scan-number (first digits))
    (do (array/push diagnostics
                    (if (= width :u32)
                      (string flag " must be a positive integer between 1 and u32::MAX (4294967295)")
                      (string flag " must be a positive integer between 1 and u64::MAX (18446744073709551615)")))
      nil)))

(defn parse
  ```Parse the top-level arguments `args` (without the program name). Returns
  a table: the flags' values under their names (:provider :model :api-key
  :credential :profile :cwd :system-prompt :append-system-prompt (an array)
  :thinking :continue :resume-bare :resume :help :version :mode
  :daemon-socket :no-session :fork :session-dir :models :print :skills
  :prompt-templates :themes :no-skills :no-prompt-templates :no-themes
  :no-context-files :autonomous :autonomous-gates :autonomous-gate-retries
  :autonomous-gate-timeout-ms :autonomous-max-continuations
  :autonomous-max-turns :autonomous-max-tokens :autonomous-timeout-ms :goal
  :goal-token-budget :offline :verbose :agent-dir :script :session),
  :messages, :file-args (the @file words, without the @) and :diagnostics
  (the refusals, in order).```
  [args]
  (def r @{:append-system-prompt @[] :skills @[] :prompt-templates @[] :themes @[]
           :messages @[] :file-args @[] :diagnostics @[]})
  (def diagnostics (r :diagnostics))
  (var end-of-options false)
  (var i 0)
  (defn take-value
    ```The value after the flag at i, consuming it, or nil with "requires a
    value" pushed (a value is never `--`, nor dash-led unless the flag allows).```
    [flag]
    (def next (get args (inc i)))
    (cond
      (nil? next) (do (array/push diagnostics (string flag " requires a value")) nil)
      (or (= next "--")
          (and (not (index-of flag prompt-value-flags))
               (string/has-prefix? (if (index-of flag freeform-value-flags) "--" "-") next)))
      (do (array/push diagnostics (string flag " requires a value")) nil)
      (do (++ i) next)))
  (defn set-value [k flag] (when-let [v (take-value flag)] (put r k v)))
  (defn push-value [k flag] (when-let [v (take-value flag)] (array/push (r k) v)))
  (defn autonomous-number [k flag width]
    (put r :autonomous true)
    (when-let [v (take-value flag)] (put r k (positive-integer v flag diagnostics width))))
  (while (< i (length args))
    (def arg (args i))
    (cond
      end-of-options (array/push (r :messages) arg)
      (= arg "--") (set end-of-options true)
      # --resume and --print take the next word when it reads as theirs.
      (index-of arg ["--resume" "-r"])
      (let [next (get args (inc i))]
        (cond
          (= next "") (do (put r :resume-bare true) (++ i))
          (and next (not (string/has-prefix? "-" next)) (not (string/has-prefix? "@" next)))
          (do (put r :resume next) (++ i))
          (put r :resume-bare true)))
      (index-of arg ["--print" "-p"])
      (do
        (put r :print true)
        (when-let [next (get args (inc i))]
          (when (and (not (string/has-prefix? "@" next))
                     (or (not (string/has-prefix? "-" next)) (string/has-prefix? "---" next)))
            (array/push (r :messages) next)
            (++ i))))
      (case arg
        "--help" (put r :help true) "-h" (put r :help true)
        "--version" (put r :version true) "-v" (put r :version true)
        "--mode" (when-let [m (take-value arg)]
                   (if (index-of m modes)
                     (put r :mode m)
                     (array/push diagnostics (string "Invalid --mode \"" m "\". Valid values: text, json, rpc, acp, daemon"))))
        "--daemon-socket" (set-value :daemon-socket arg)
        "--continue" (put r :continue true) "-c" (put r :continue true)
        "--provider" (set-value :provider arg)
        "--model" (set-value :model arg)
        "--api-key" (set-value :api-key arg)
        "--credential" (set-value :credential arg)
        "--profile" (set-value :profile arg)
        "--cwd" (set-value :cwd arg)
        "--system-prompt" (set-value :system-prompt arg)
        "--append-system-prompt" (push-value :append-system-prompt arg)
        "--no-session" (put r :no-session true)
        "--fork" (set-value :fork arg)
        "--session-dir" (set-value :session-dir arg)
        "--models" (when-let [v (take-value arg)] (put r :models (map string/trim (string/split "," v))))
        "--thinking" (when-let [level (take-value arg)]
                       (if (index-of level thinking-levels)
                         (put r :thinking level)
                         (array/push diagnostics (string "Invalid thinking level \"" level "\". Valid values: "
                                                         (string/join thinking-levels ", ")))))
        "--export" (do (array/push diagnostics "--export was removed. Use \"prime-agent session export <file> [output]\".")
                     (when-let [next (get args (inc i))] (unless (string/has-prefix? "-" next) (++ i))))
        "--skill" (push-value :skills arg)
        "--prompt-template" (push-value :prompt-templates arg)
        "--theme" (push-value :themes arg)
        "--no-skills" (put r :no-skills true) "-ns" (put r :no-skills true)
        "--no-prompt-templates" (put r :no-prompt-templates true) "-np" (put r :no-prompt-templates true)
        "--no-themes" (put r :no-themes true)
        "--no-context-files" (put r :no-context-files true) "-nc" (put r :no-context-files true)
        "--autonomous" (put r :autonomous true)
        "--autonomous-gate" (do (put r :autonomous true)
                              (when-let [v (take-value arg)]
                                (do (unless (r :autonomous-gates) (put r :autonomous-gates @[]))
                                    (array/push (r :autonomous-gates) v))))
        "--autonomous-gate-retries" (autonomous-number :autonomous-gate-retries arg :u32)
        "--autonomous-gate-timeout-ms" (autonomous-number :autonomous-gate-timeout-ms arg :u64)
        "--autonomous-max-continuations" (autonomous-number :autonomous-max-continuations arg :u32)
        "--autonomous-max-turns" (autonomous-number :autonomous-max-turns arg :u32)
        "--autonomous-max-tokens" (autonomous-number :autonomous-max-tokens arg :u64)
        "--autonomous-timeout-ms" (autonomous-number :autonomous-timeout-ms arg :u64)
        "--goal" (when-let [v (take-value arg)]
                   (if (empty? (string/trim v))
                     (array/push diagnostics "--goal requires a non-empty objective")
                     (put r :goal v)))
        "--goal-token-budget" (when-let [v (take-value arg)]
                                (put r :goal-token-budget (positive-integer v arg diagnostics :u32)))
        "--list-models" (do (array/push diagnostics "--list-models was removed. Use \"prime-agent model list [search]\".")
                          (when-let [next (get args (inc i))]
                            (unless (or (string/has-prefix? "-" next) (string/has-prefix? "@" next)) (++ i))))
        "--verbose" (put r :verbose true)
        "--offline" (put r :offline true)
        "--agent-dir" (set-value :agent-dir arg)
        "--script" (set-value :script arg)
        "--session" (set-value :session arg)
        (cond
          (string/has-prefix? "--resume=" arg)
          (let [v (string/slice arg 9)] (if (empty? v) (put r :resume-bare true) (put r :resume v)))
          (string/has-prefix? "--export=" arg)
          (array/push diagnostics "--export was removed. Use \"prime-agent session export <file> [output]\".")
          (string/has-prefix? "--list-models=" arg)
          (array/push diagnostics "--list-models was removed. Use \"prime-agent model list [search]\".")
          (string/has-prefix? "--agent-dir=" arg) (put r :agent-dir (string/slice arg 12))
          (string/has-prefix? "@" arg) (array/push (r :file-args) (string/slice arg 1))
          (string/has-prefix? "-" arg) (array/push diagnostics (string "Unknown option: " arg))
          (array/push (r :messages) arg))))
    (++ i))
  (when (and (r :goal-token-budget) (nil? (r :goal)))
    (array/push diagnostics "--goal-token-budget requires --goal"))
  r)

(defn autonomous-config
  ```The autonomous run's configuration (the wire's camelCase shape,
  src/autonomous.janet) from parsed `args`: nil when no autonomous flag was
  given; any one enables the run.```
  [args]
  (when (args :autonomous)
    (def gates? (or (args :autonomous-gates) (args :autonomous-gate-retries) (args :autonomous-gate-timeout-ms)))
    (table/to-struct
      @{:enabled true
        :maxContinuations (args :autonomous-max-continuations)
        :maxTurns (args :autonomous-max-turns)
        :maxTokens (args :autonomous-max-tokens)
        :timeoutMs (args :autonomous-timeout-ms)
        :gates (when gates?
                 (table/to-struct @{:commands (tuple ;(or (args :autonomous-gates) []))
                                    :maxRetries (args :autonomous-gate-retries)
                                    :timeoutMs (args :autonomous-gate-timeout-ms)}))})))
