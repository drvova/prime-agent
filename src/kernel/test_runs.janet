# Typed summaries of test runs: the counts and each failure, parsed from the
# runner's output.
#
# Ported from pa-core's `bash_summary.rs`. A waited command that runs a test
# suite (cargo test, pytest, unittest, go test, jest, vitest) returns its
# result with :tests: the passed/failed/skipped counts and, for each failure,
# its name, location, assertion text (the diff the runner printed) and its own
# section of the output. Each parser was built from captured real output
# (test/fixtures/test_runs/); a run no parser recognizes gets no summary.

(def shown-failures "Failures the rendered summary shows." 10)
(def message-lines "Lines of each failure's message the rendered summary shows." 12)
(def message-bytes "Bytes of each failure's message the rendered summary shows." 1000)

# ------------------------------------------------------------------
# Patterns

(def- space '(set " \t\r\n\f\v"))
(def- digits '(some (range "09")))
(def- word '(some (+ (range "az" "AZ" "09") "_")))

(defn- grammar [pattern] (peg/compile pattern))

(def- ansi (grammar ~(% (any (+ (/ (* "\e[" (any (+ (range "09") (set ";?"))) (any (range " /")) (range "@~")) "")
                                 (<- 1))))))

(defn- matched
  "The captures of `pattern` matched at the start of `line`, or nil."
  [pattern line]
  (peg/match pattern line))

(defn- searched
  "The captures of `pattern` matched at the first position of `line` it matches, or nil."
  [pattern line]
  (var found nil)
  (var i 0)
  (while (and (nil? found) (<= i (length line)))
    (set found (peg/match pattern line i))
    (++ i))
  found)

(defn- tally
  "Each `number word` pair in `text` (`word=number` with `:assign`), by word."
  [text &opt assign]
  (def pair (if assign
              (grammar ~(any (+ (* (<- ,word) "=" (/ (<- ,digits) ,scan-number)) 1)))
              (grammar ~(any (+ (* (/ (<- ,digits) ,scan-number) " " (<- ,word)) 1)))))
  (def caps (peg/match pair text))
  (def out @{})
  (each [a b] (partition 2 caps)
    (if assign (put out a b) (put out b a)))
  out)

(def- test-command
  (grammar ~(* (+ (* "cargo" (? (* (some ,space) "+" (some (if-not ,space 1)))) (some ,space)
                     (+ "test" (* "nextest" (some ,space) "run")))
                  (* "py" (? ".") "test")
                  (* "python" (any (+ (range "09") ".")) (some ,space) "-m" (some ,space) (+ "pytest" "unittest"))
                  (* "go" (some ,space) "test")
                  "jest" "vitest"
                  (* (+ "npm" "pnpm" "yarn" "bun") (some ,space) (? (* "run" (some ,space))) "test"))
               (> 0 (+ (set " \t\r\n;&|)") -1)))))

(defn looks-like-test-run?
  "Whether `command` starts a test runner this module can summarize, anywhere in a shell line."
  [command]
  (var hit false)
  (for i 0 (length command)
    (def before (get command (dec i)))
    # A runner starts a word; a python may be named by its path (`.venv/bin/python`).
    (when (and (not hit) (or (zero? i) (index-of before (string/bytes " \t\r\n;&|(/"))))
      (when (peg/match test-command command i) (set hit true))))
  hit)

# ------------------------------------------------------------------
# Sections

(defn- section
  "Lines after index `start` up to (not including) the first one `stop?` accepts."
  [lines start stop?]
  (take-while |(not (stop? $)) (slice lines (inc start))))

(defn- trim-newlines [s]
  (def b (string/triml s "\n"))
  (string/trimr b "\n"))

(defn- trimmed
  "A header line and its section as one text, without leading and trailing blank lines."
  [header lines]
  (trim-newlines (string/join (if header [header ;lines] lines) "\n")))

(defn- blank? [line] (empty? (string/trim line)))

(defn- dedent
  "`text` without the indentation all its non-blank lines share; a blank line becomes empty."
  [text]
  (def lines (string/split "\n" text))
  (def margins (seq [l :in lines :unless (blank? l)]
                 (string/slice l 0 (- (length l) (length (string/triml l " \t"))))))
  (def margin
    (if (empty? margins)
      0
      (length (reduce (fn [shared next]
                        (var n 0)
                        (while (and (< n (length shared)) (< n (length next)) (= (shared n) (next n))) (++ n))
                        (string/slice shared 0 n))
                      (first margins) margins))))
  (string/join (map |(if (blank? $) "" (string/slice $ margin)) lines) "\n"))

# ------------------------------------------------------------------
# Runners

(def- cargo-result
  (grammar ~(* "test result: " ,word ". " (/ (<- ,digits) ,scan-number) " passed; "
               (/ (<- ,digits) ,scan-number) " failed; " (/ (<- ,digits) ,scan-number) " ignored")))
(def- cargo-section (grammar ~(* "---- " (<- (some (if-not ,space 1))) " stdout ----" -1)))
(def- rust-panic
  (grammar ~(* "panicked at " (+ (* "'" (<- (any (if-not "', " 1))) "', ") (constant ""))
               (<- (* (if-not (+ ,space (set ":'")) 1) (any (if-not (set ":'") 1)) ":" ,digits ":" ,digits))
               (? ":") (any ,space) -1)))

(defn- cargo [lines]
  (def results (keep |(matched cargo-result $) lines))
  (unless (empty? results)
    (def failures
      (seq [[at line] :pairs lines :let [header (matched cargo-section line)] :when header]
        (def body (section lines at |(or (string/has-prefix? "---- " $) (= $ "failures:") (= $ "successes:"))))
        (def panic-at (find-index |(searched rust-panic $) body))
        (def [location message]
          (if panic-at
            (let [[said loc] (searched rust-panic (body panic-at))]
              [loc (string/join (filter |(not (empty? $))
                                        [said ;(section body panic-at |(string/has-prefix? "note: " $))])
                                "\n")])
            [nil ""]))
        {:name (first header) :location location :message message :output (trimmed line body)}))
    {:runner "cargo"
     :passed (sum (map |($ 0) results)) :failed (sum (map |($ 1) results))
     :skipped (sum (map |($ 2) results)) :failures failures}))

(def- pytest-words ["passed" "failed" "skipped" "error" "errors" "deselected" "xfailed" "xpassed"])
(def- pytest-duration (grammar ~(* " in " (some (+ (range "09") ".")) "s" (? (* " (" (any 1) ")")) -1)))
(def- pytest-counted (grammar ~(* (any (if-not (* ,digits " " (+ ,;pytest-words)) 1)) ,digits " ")))

(defn- pytest-final
  "The counts part of pytest's final `=== ... in 0.02s ===` line, or nil."
  [line]
  (when-let [[inner] (matched (grammar ~(* (some "=") " " (<- (any 1)))) line)]
    (def stripped (string/trimr inner "="))
    (when (and (< (length stripped) (length inner)) (string/has-suffix? " " stripped))
      (def body (string/slice stripped 0 -2))
      (def at (find |(peg/match pytest-duration body $) (reverse (string/find-all " in " body))))
      (when at
        (def counts (string/slice body 0 at))
        (when (matched pytest-counted counts) counts)))))

(defn- pytest-section [line]
  (when (matched (grammar ~(* (at-least 3 "_") " " (if-not ,space 1))) line)
    (def head (string/triml line "_"))
    (when (>= (- (length line) (length head)) 3)
      (def body (string/trimr head "_"))
      (when (and (>= (- (length head) (length body)) 3) (string/has-suffix? " " body))
        (string/slice body 1 -2)))))

(def- pytest-frame
  (grammar ~(* (<- (* (some (if-not (+ ,space ":") 1)))) ":" (<- ,digits) ":" (? " ") (any (+ (range "az" "AZ" "09") "_")) (any ,space) -1)))

(defn- pytest [lines]
  (when-let [last-counts (some pytest-final (reverse lines))]
    (def counts (tally last-counts))
    (def count |(get counts $ 0))
    (def failures
      (seq [[at line] :pairs lines :let [name (pytest-section line)] :when name]
        (def body (section lines at |(or (string/has-prefix? "=" $) (pytest-section $))))
        (def frame (last (keep |(let [m (matched pytest-frame $)]
                                  (when (and m (string/has-suffix? ".py" (first m))) m))
                               body)))
        (def errors (seq [l :in body :when (string/has-prefix? "E " l)] (string/slice l 1)))
        {:name name :location (when frame (string (frame 0) ":" (frame 1)))
         :message (trim-newlines (dedent (string/join errors "\n"))) :output (trimmed line body)}))
    {:runner "pytest" :passed (count "passed")
     :failed (+ (count "failed") (count "error") (count "errors"))
     :skipped (count "skipped") :failures failures}))

(def- unittest-ran (grammar ~(* "Ran " (/ (<- ,digits) ,scan-number) " test" (? "s") " in ")))
(def- unittest-status (grammar ~(* (+ "OK" "FAILED") (+ (* " (" (<- (any 1))) (* -1 (constant ""))))))
(def- unittest-section
  (grammar ~(* (+ "ERROR" "FAIL") ": " (<- (some (if-not ,space 1))) " (" (<- (some (if-not (+ ,space ")") 1))) ")")))
(def- py-frame (grammar ~(* (any ,space) "File \"" (<- (some (if-not "\"" 1))) "\", line " (<- ,digits))))

(defn- unittest [lines]
  (def ran (some |(matched unittest-ran $) lines))
  (def status (some |(let [m (matched unittest-status $)]
                       # The status's parenthesis closes the line.
                       (when (and m (or (= (first m) "") (string/has-suffix? ")" (first m)))) m))
                    (reverse lines)))
  (when (and ran status)
    (def counts (tally (string/trimr (first status) ")") :assign))
    (def count |(get counts $ 0))
    (def failed (+ (count "failures") (count "errors")))
    (def skipped (count "skipped"))
    (def failures
      (seq [[at line] :pairs lines :let [header (matched unittest-section line)] :when header]
        (def body (array ;(section lines at |(or (string/has-prefix? "==========" $) (string/has-prefix? "Ran " $)))))
        (while (and (not (empty? body)) (all |(= $ (chr "-")) (last body))) (array/pop body))
        (def frame (last (keep |(matched py-frame $) body)))
        # The exception line (and an assertEqual diff under it) ends the traceback.
        (def tail (find-index |(and (not (empty? $)) (not (index-of ($ 0) (string/bytes " \t")))
                                    (not (string/has-prefix? "Traceback" $)) (not (string/has-prefix? "-" $)))
                              body))
        {:name (header 1) :location (when frame (string (frame 0) ":" (frame 1)))
         :message (if tail (trimmed nil (slice body tail)) "") :output (trimmed line body)}))
    {:runner "unittest"
     :passed (max 0 (- (first ran) failed skipped (count "expected_failures")))
     :failed failed :skipped skipped :failures failures}))

# Captures: the kind, the name, then the whole match.
(def- go-result (grammar ~(* (<- (* (any ,space) "--- " (<- (+ "PASS" "FAIL" "SKIP")) ": " (<- (some (if-not ,space 1))))))))
(def- go-run (grammar ~(* "=== RUN" (some ,space) (<- (some (if-not ,space 1))))))
(def- go-package (grammar ~(* (+ "ok" "FAIL" "?") (some ,space) (if-not ,space 1))))
(def- go-location (grammar ~(* (<- (some (if-not (+ ,space ": ") 1))) ": ")))

(defn- go [lines]
  (def results (keep |(matched go-result $) lines))
  (unless (and (empty? results) (not (some |(matched go-package $) lines)))
    (def verbose (truthy? (some |(matched go-run $) lines)))
    (defn ended [kind] (count |(= ($ 0) kind) results))
    # A test's messages print under `=== RUN` (-v) or under its `--- FAIL:` line.
    (def messages @{})
    (var current nil)
    (each line lines
      (def run (matched go-run line))
      (def result (matched go-result line))
      (cond
        run (set current (first run))
        result (set current (when (and (= (result 0) "FAIL") (not verbose)) (result 1)))
        (and current (string/has-prefix? "    " line))
        (array/push (or (messages current) (get (put messages current @[]) current)) (string/trim line))
        (not (string/has-prefix? " " line)) (set current nil)))
    (def failures
      (seq [[kind name whole] :in results :when (= kind "FAIL")]
        (def body (get messages name @[]))
        (def location (some |(when-let [[loc] (matched go-location $)]
                               (def colon (last (string/find-all ":" loc)))
                               (when (and colon (string/has-suffix? ".go" (string/slice loc 0 colon))
                                          (peg/match ~(* ,digits -1) loc (inc colon)))
                                 loc))
                            body))
        {:name name :location location :message (string/join body "\n")
         :output (trimmed (string/trim whole) body)}))
    {:runner "go" :passed (when verbose (ended "PASS")) :failed (ended "FAIL")
     :skipped (when verbose (ended "SKIP")) :failures failures}))

(def- jest-tests (grammar ~(* "Tests:" (some ,space) (<- (any 1)))))
(def- jest-section (grammar ~(* (some ,space) "● " (<- (some 1)) -1)))
(def- jest-at (grammar ~(* (some ,space) "at " (any 1))))
(def- code-frame (grammar ~(* (any ,space) (? ">") (any ,space) (any (range "09")) (any ,space) "|")))

(defn- jest-location [line]
  (when (and (matched jest-at line) (string/has-suffix? ")" line))
    (def open (last (string/find-all "(" line)))
    (def loc (string/slice line (inc open) -2))
    (when (peg/match ~(* (some (if-not (+ ,space (set "()")) 1)) -1) loc)
      (def parts (string/split ":" loc))
      (when (and (>= (length parts) 3) (all |(peg/match ~(* ,digits -1) $) (slice parts -3)))
        loc))))

(defn- jest [lines]
  (when-let [[totals] (some |(when (string/has-suffix? " total" $) (matched jest-tests $)) lines)]
    (def counts (tally totals))
    (def count |(get counts $ 0))
    (def failures
      (seq [[at line] :pairs lines :let [header (matched jest-section line)] :when header]
        (def body (section lines at |(or (string/has-prefix? "Test Suites:" $) (string/has-prefix? "Tests:" $)
                                         (matched jest-section $))))
        (def frame (or (find-index |(matched code-frame $) body) (length body)))
        {:name (string/trim (first header)) :location (some jest-location body)
         :message (trim-newlines (dedent (string/join (slice body 0 frame) "\n")))
         :output (trimmed line body)}))
    {:runner "jest" :passed (count "passed") :failed (count "failed") :skipped (count "skipped")
     :failures failures}))

(def- vitest-tests (grammar ~(* (some ,space) "Tests" (some ,space) (<- (any 1)))))
(def- vitest-section (grammar ~(* (any ,space) "FAIL" (some ,space) (<- (* (some (if-not ,space 1)) " > " (some 1))) -1)))
(def- vitest-at (grammar ~(* (any ,space) "❯ " (<- (some (if-not ,space 1))) -1)))

(defn- vitest-location [line]
  (when-let [[loc] (matched vitest-at line)]
    (def parts (string/split ":" loc))
    (when (and (>= (length parts) 3) (all |(peg/match ~(* ,digits -1) $) (slice parts -3)))
      loc)))

(defn- vitest [lines]
  (when-let [[totals] (some |(when (peg/match ~(* (thru " (") ,digits ")" -1) $) (matched vitest-tests $)) lines)]
    (def counts (tally totals))
    (def count |(get counts $ 0))
    (def failures
      (seq [[at line] :pairs lines :let [header (matched vitest-section line)] :when header]
        (def body (section lines at |(or (string/has-prefix? "⎯" $) (matched vitest-section $))))
        (def located-at (find-index vitest-location body))
        (def name (first header))
        (def split (string/find " > " name))
        {:name (if split (string/slice name (+ split 3)) "")
         :location (when located-at (vitest-location (body located-at)))
         :message (trimmed nil (slice body 0 (or located-at (length body))))
         :output (trimmed line body)}))
    {:runner "vitest" :passed (count "passed") :failed (count "failed") :skipped (count "skipped")
     :failures failures}))

(def- parsers
  # Most specific first: jest and vitest print lines a looser parser could misread.
  [cargo pytest unittest jest vitest go])

(defn summarize
  ```The summary of one test run's output, or nil when no parser recognizes it:
  {:runner :passed :failed :skipped :failures [{:name :location :message :output}]}
  (:passed and :skipped are absent when the runner does not print them).```
  [output]
  (def plain (first (peg/match ansi output)))
  (def lines (map |(string/trimr $ "\r") (string/split "\n" plain)))
  # A last newline ends the last line; it starts none.
  (when (= (last lines) "") (array/pop lines))
  (some |($ lines) parsers))

# ------------------------------------------------------------------
# Rendering

(defn- utf8-prefix
  "At most `n` bytes of `s`, never cutting a character."
  [s n]
  (if (<= (length s) n)
    s
    (do
      (var cut n)
      (while (and (pos? cut) (= 0x80 (band (s cut) 0xC0))) (-- cut))
      (string/slice s 0 cut))))

(defn render
  ```The summary as the model reads it: `summary` with each failure's
  :output-handle from `failure-handles`, the whole output's :output-handle,
  and :text, the rendered form.```
  [summary &opt output-handle failure-handles]
  (def handles (or failure-handles []))
  (def counts @[(string (summary :failed) " failed")])
  (when-let [p (summary :passed)] (array/insert counts 0 (string p " passed")))
  (when-let [s (summary :skipped)] (array/push counts (string s " skipped")))
  (def lines @[(string "[tests: " (summary :runner) " · " (string/join counts " · ")
                       (if output-handle (string " · output " output-handle) "") "]")])
  (def failures (summary :failures))
  (eachp [at f] (take shown-failures failures)
    (array/push lines (string "FAILED " (f :name)
                              (if (f :location) (string " · " (f :location)) "")
                              (if-let [h (get handles at)] (string " · " h) "")))
    (each l (take message-lines (string/split "\n" (utf8-prefix (f :message) message-bytes)))
      (unless (and (= l "") (= (f :message) "")) (array/push lines (string "    " l)))))
  (when (> (length failures) shown-failures)
    (array/push lines (string/format "[%d more failures in the result's :tests :failures]"
                                     (- (length failures) shown-failures))))
  (merge summary
         {:failures (tuple ;(seq [[at f] :pairs failures] (merge f {:output-handle (get handles at)})))
          :output-handle output-handle
          :text (string/join lines "\n")}))
