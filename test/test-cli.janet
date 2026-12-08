(use ./harness)
(import ../src/std/cli :as cli)

(def spec {:name "prime-agent"
           :options {:mode {:kind :string :short "m" :default "tui" :choices ["tui" "daemon" "rpc"]}
                     :verbose {:kind :flag :short "v"}
                     :depth {:kind :int}
                     :tag {:kind :string :many true}}
           :positional [{:name :prompt :many true}]})

(deftest parses-options-and-positionals
  (is= {:mode "daemon" :verbose true :depth 3 :tag @["a" "b"] :prompt @["hi" "--x"]}
       (cli/parse spec ["-m" "daemon" "-v" "--depth=3" "--tag" "a" "hi" "--tag" "b" "--" "--x"])))

(deftest defaults
  (is= {:mode "tui" :verbose false :tag @[] :prompt @[]} (cli/parse spec [])))

(deftest errors-name-the-argument
  (throws (cli/parse spec ["--nope"]) "unknown option --nope")
  (throws (cli/parse spec ["--mode" "x"]) "must be one of")
  (throws (cli/parse spec ["--depth" "1.5"]) "expects an integer")
  (throws (cli/parse spec ["--mode"]) "needs a value"))

(deftest help-lists-options
  (is (string/find "--mode <value>" (cli/help spec))))

(report)
