(use ./harness)
(import ../src/kernel/test_runs :as test-runs)

(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def fixtures (string (string/slice here 0 (- (length here) (length "/test-test-runs.janet"))) "/fixtures/test_runs"))

(defn rendered [output]
  (when-let [s (test-runs/summarize output)] ((test-runs/render s) :text)))

(deftest every-captured-test-run-summarizes-to-its-counts-and-failures
  (def names ["cargo_test" "cargo_test_ok" "go_test" "go_test_v" "jest" "pytest" "pytest_ok" "unittest" "vitest"])
  (def actual (seq [n :in names] [n (rendered (slurp (string fixtures "/" n ".txt")))]))
  (def expected
    [["cargo_test" "[tests: cargo · 1 passed · 2 failed · 1 skipped]\nFAILED tests::panics_with_message · src/lib.rs:26:26\n    index three is present\nFAILED tests::adds_two_numbers · src/lib.rs:11:9\n    assertion `left == right` failed\n      left: 5\n     right: 4"]
     ["cargo_test_ok" "[tests: cargo · 3 passed · 0 failed · 1 skipped]"]
     ["go_test" "[tests: go · 1 failed]\nFAILED TestAdd · calc_test.go:7\n    calc_test.go:7: Add(2, 2) = 5, want 4"]
     ["go_test_v" "[tests: go · 1 passed · 1 failed · 1 skipped]\nFAILED TestAdd · calc_test.go:7\n    calc_test.go:7: Add(2, 2) = 5, want 4"]
     ["jest" "[tests: jest · 1 passed · 2 failed · 1 skipped]\nFAILED add › adds two numbers · math.test.js:5:23\n    expect(received).toBe(expected) // Object.is equality\n    \n    Expected: 4\n    Received: 5\nFAILED add › adds objects · math.test.js:9:36\n    expect(received).toEqual(expected) // deep equality\n    \n    - Expected  - 1\n    + Received  + 1\n    \n      Object {\n        \"a\": 1,\n    -   \"b\": 0,\n    +   \"b\": 1,\n      }"]
     ["pytest" "[tests: pytest · 1 passed · 3 failed · 1 skipped]\nFAILED test_divide_wrong · test_calc.py:11\n    assert 3.5 == 3\n     +  where 3.5 = divide(7, 2)\nFAILED test_parse · calc.py:6\n    ValueError: invalid literal for int() with base 10: 'x1'\nFAILED test_dict · test_calc.py:19\n    AssertionError: assert {'a': 1, 'b': 2} == {'a': 1, 'b': 3}\n    \n      Omitting 1 identical items, use -vv to show\n      Differing items:\n      {'b': 2} != {'b': 3}\n      Use -v to get more diff"]
     ["pytest_ok" "[tests: pytest · 1 passed · 0 failed · 0 skipped]"]
     ["unittest" "[tests: unittest · 1 passed · 2 failed · 1 skipped]\nFAILED test_unit.DivideTest.test_zero · /work/app/calc.py:2\n    ZeroDivisionError: division by zero\nFAILED test_unit.DivideTest.test_bad · /work/app/test_unit.py:11\n    AssertionError: 2.5 != 2"]
     ["vitest" "[tests: vitest · 1 passed · 1 failed · 1 skipped]\nFAILED add > adds two numbers · math.spec.mjs:8:23\n    AssertionError: expected 5 to be 4 // Object.is equality\n    \n    - Expected\n    + Received\n    \n    - 4\n    + 5"]])
  (each [[n want] [_ got]] (map tuple expected actual)
    (is= [n want] [n got]))
  (is= nil (rendered "compiling...\nerror: linker failed\n")))

(deftest the-commands-that-count-as-test-runs
  (is= @[true true true true true true true false false false]
       (map test-runs/looks-like-test-run?
            ["cargo test -p pa-core" "cd crates/x && cargo +1.98.1 test --lib" "uv run pytest -q tests/"
             "python3 -m unittest discover -s test" "go test ./..." "npx vitest run" "npm test"
             "cargo build" "cat pytest.ini" "git log --grep=test"])))

(deftest a-summary-names-the-handles-it-is-given
  (def s (test-runs/render (test-runs/summarize (slurp (string fixtures "/cargo_test.txt")))
                           "out:00000000ff" ["out:00000000a1" "out:00000000a2"]))
  (is= @["out:00000000a1" "out:00000000a2"] (map |($ :output-handle) (s :failures)))
  (is= "[tests: cargo · 1 passed · 2 failed · 1 skipped · output out:00000000ff]\nFAILED tests::panics_with_message · src/lib.rs:26:26 · out:00000000a1"
       (string/join (take 2 (string/split "\n" (s :text))) "\n"))
  (is= "---- tests::panics_with_message stdout ----\n\nthread 'tests::panics_with_message' (24282) panicked at src/lib.rs:26:26:\nindex three is present"
       (get-in s [:failures 0 :output])))

(report)
