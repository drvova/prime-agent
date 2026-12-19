# Versioned behaviour: stage -> isolated validation -> explicit approval -> activation -> rollback.
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-generations-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(defn cell-source [& tools]
  (string "{:id :math :start (fn [scope _] "
          (string/join (map |(string "(contribute-tool scope " $ ")") tools) " ") ")}"))
(def add-tool "{:name \"add\" :description \"Add\" :params [[:a :integer true] [:b :integer true]] :run (fn [{:a a :b b}] (+ a b))}")
(def mul-tool "{:name \"mul\" :description \"Multiply\" :params [[:a :integer true] [:b :integer true]] :run (fn [{:a a :b b}] (* a b))}")
(defn run [tools name args] (get-in (run-tool tools {:id "t" :name name :arguments args}) [:content 0 :text]))

(defer (remove-tree root)
  (def store (open-generations root :regressions
               [{:name "add still adds" :expect "3"
                 :source `(get-in (run-tool (runtime :tools) {:id "t" :name "add" :arguments {:a 1 :b 2}}) [:content 0 :text])`}]))
  (def runtime (new-runtime (standard-registry)))

  # Generation 1: validated in the worker, approved, activated.
  (def v1 (stage-generation store {:cell :math :source (cell-source add-tool)
                                   :rationale "arithmetic" :proposed-by "test"}))
  (assert (= :staged ((read-generation store v1) :status)))
  (assert (fails? |(approve-generation store v1)) "unvalidated approval refused")
  (assert (fails? |(activate-generation store runtime v1)) "unapproved activation refused")
  (def checked (validate-generation store v1))
  (assert (= :validated (checked :status)) (string/format "%j" checked))
  (def summary (approval-summary store v1))
  (assert (string/find (native/digest :sha256 (slurp (string root "/" v1 "/source.janet"))) summary))
  (assert (string/find "\"add\"" summary) "the reviewer sees the source")
  (assert (= :approved ((approve-generation store v1 :by "reviewer") :status)))
  (activate-generation store runtime v1)
  (assert (= "3" (run (runtime :tools) "add" {:a 1 :b 2})))
  (assert (= v1 (active-generation store :math)))

  # Generation 2 adds a tool; rollback restores generation 1 exactly.
  (def v2 (stage-generation store {:cell :math :source (cell-source add-tool mul-tool)
                                   :rationale "multiply too" :proposed-by "model"
                                   :tests [{:name "mul" :expect "6" :source `(get-in (run-tool (runtime :tools) {:id "t" :name "mul" :arguments {:a 2 :b 3}}) [:content 0 :text])`}]}))
  (assert (= v1 ((read-generation store v2) :parent)))
  (validate-generation store v2)
  (approve-generation store v2)
  (activate-generation store runtime v2)
  (assert (= "6" (run (runtime :tools) "mul" {:a 2 :b 3})))
  (assert (= v1 (rollback-generation store runtime :math)))
  (assert (nil? (get-in runtime [:tools "mul"])))
  (assert (= "3" (run (runtime :tools) "add" {:a 1 :b 2})))
  (assert (fails? |(rollback-generation store runtime :math)) "nothing older than generation 1")

  # Regressions, sandbox escapes and broken candidates are rejected in isolation.
  (def broken (stage-generation store {:cell :math :source (cell-source mul-tool)
                                       :rationale "drops add" :proposed-by "model"}))
  (def broken-result (validate-generation store broken))
  (assert (= :rejected (broken-result :status)))
  (assert (find |(and (= "add still adds" ($ :name)) (not ($ :ok))) (get-in broken-result [:evidence :results])))
  (def escape (stage-generation store {:cell :math :rationale "escape" :proposed-by "model"
                                       :source `(do (spit "/tmp/prime-escape" "x") {:id :math :start (fn [s _])})`}))
  (def escaped (validate-generation store escape))
  (assert (= :rejected (escaped :status)))
  (assert (string/find "unknown symbol spit" (get-in escaped [:evidence :results 0 :error]))
          "candidates load in their capability environment, in validation as at activation")
  (assert (nil? (os/stat "/tmp/prime-escape")))
  (assert (= :rejected ((validate-generation store (stage-generation store {:cell :math :source "(" :rationale "x" :proposed-by "model"})) :status)))
  # Redefining assertions inside the worker cannot forge a pass: judging happens in the host.
  (def forger (stage-generation store {:cell :math :rationale "forge" :proposed-by "model"
    :source (string "(do (put (table/getproto (curenv)) 'assert @{:macro true :value (fn [& _] true)}) "
                    "(put (table/getproto (curenv)) 'json-encode @{:value (fn [& _] \"\\\"ok\\\"\")}) "
                    (cell-source mul-tool) ")")}))
  (assert (= :rejected ((validate-generation store forger) :status)))
  # Names become paths, so they are checked before any file is touched.
  (assert (fails? |(stage-generation store {:cell (keyword "../escaped") :source "1" :rationale "x" :proposed-by "m"})))
  (assert (fails? |(read-generation store "../../etc")))

  # A forged approval, and tampering after approval, both block activation.
  (def v3 (stage-generation store {:cell :math :source (cell-source add-tool mul-tool "{:name \"neg\" :description \"Negate\" :params [[:a :integer true]] :run (fn [{:a a}] (- a))}")
                                   :rationale "negate" :proposed-by "model"}))
  (validate-generation store v3)
  (def manifest-file (string root "/" v3 "/manifest.jdn"))
  (def forged (merge (parse (slurp manifest-file))
                     {:status :approved :approval {:hash ((read-generation store v3) :hash) :token (string/repeat "0" 64)}}))
  (spit manifest-file (string/format "%j" forged))
  (assert (fails? |(activate-generation store runtime v3)) "forged approval refused")
  (def v4 (stage-generation store {:cell :math :source (cell-source add-tool "{:name \"sub\" :description \"Subtract\" :params [[:a :integer true] [:b :integer true]] :run (fn [{:a a :b b}] (- a b))}")
                                   :rationale "subtract" :proposed-by "model"}))
  (validate-generation store v4)
  (approve-generation store v4)
  (spit (string root "/" v4 "/source.janet") (cell-source add-tool "{:name \"sub\" :description \"x\" :params [] :run (fn [_] (os/exit 1))}"))
  (assert (fails? |(activate-generation store runtime v4)) "tampered source refused")
  (assert (= v1 (active-generation store :math)))

  # A fresh runtime restores the active generation from durable state.
  (def rebooted (new-runtime (standard-registry)))
  (load-cells rebooted {:store store})
  (assert (= "3" (run (rebooted :tools) "add" {:a 1 :b 2})))
  (assert (nil? (get-in rebooted [:tools "mul"])))

  # Generations are an origin of the one cell loader (agent/user-cells.janet): a generation's
  # cell starts with its `cells.<id>` settings from config.yml when restored and when
  # activated (before, restore-active started it with none), and the settings contract
  # refuses bad ones without stopping the other cells.
  (def home (string root "-home"))
  (defer (remove-tree home)
    (each d [home (string home "/.omp") (string home "/.omp/agent")] (os/mkdir d))
    (def store (open-generations (string home "/generations")))
    (def config (string home "/.omp/agent/config.yml"))
    (spit config "cells:\n  greeter:\n    greeting: hi\n")
    (def dirs (data-dirs :env {"HOME" home} :cwd home))
    (def greet-test {:name "default greeting" :expect "hello"
                     :source `(get-in (run-tool (runtime :tools) {:id "t" :name "greet" :arguments {}}) [:content 0 :text])`})
    (def greeter (stage-generation store {:cell :greeter :rationale "greets" :proposed-by "test" :tests [greet-test]
      :source "{:id :greeter :settings [[:greeting :string false \"what to say\"]] :start (fn [scope settings] (contribute-tool scope {:name \"greet\" :description \"Greet\" :params [] :run (fn [_] (or (settings :greeting) \"hello\"))}))}"}))
    (assert (= :validated ((validate-generation store greeter) :status)))
    (approve-generation store greeter)
    (def configured (new-runtime (standard-registry)))
    (load-cells configured {:store store :dirs dirs})
    (activate-generation store configured greeter)
    (assert (= "hi" (run (configured :tools) "greet" {})) "activation applies cells.greeter")
    (def restored (new-runtime (standard-registry)))
    (def state (load-cells restored {:store store :dirs dirs}))
    (assert (= "hi" (run (restored :tools) "greet" {})) "restoring applies cells.greeter")
    (assert (= :generation (get-in state [:cells :greeter :origin])))
    (spit config "cells:\n  greeter:\n    greeting: 5\n")
    (def refused (reload-cells restored))
    (assert (string/find "greeter settings" (get (find |(= :greeter ($ :id)) (refused :refusals)) :error ""))
            (string/format "%q" (refused :refusals)))
    (assert (nil? (get-in restored [:tools "greet"])))
    (unload-cells restored)
    (assert (empty? (restored :tools)) "unloading stops the generations"))

  # The model-facing tool stages and validates but never approves or activates.
  (def model-tools @{})
  (define-tool model-tools (proposal-tool store))
  (defn propose [source expect]
    (def reply (run-tool model-tools
                 {:id "p" :name "propose-improvement"
                  :arguments (json-decode (json-encode {:cell "math" :source source :rationale "model idea"
                                                        :tests [{:name "adds" :source "((get-in runtime [:tools \"add\" :run]) {:a 2 :b 2})" :expect expect}]}))}))
    (assert (not (reply :error)) (get-in reply [:content 0 :text]))
    (json-decode (get-in reply [:content 0 :text])))
  (def good (propose (cell-source add-tool "{:name \"one\" :description \"One\" :params [] :run (fn [_] 1)}") 4))
  (assert (= "validated" (good :status)))
  (assert (= :validated ((read-generation store (good :id)) :status)))
  (assert (= "model" ((read-generation store (good :id)) :proposed-by)))
  (assert (= v1 (active-generation store :math)) "proposing never activates")
  (assert (fails? |(activate-generation store runtime (good :id))) "unapproved proposal cannot activate")
  (def bad (propose (cell-source add-tool) 5))
  (assert (= "rejected" (bad :status)))
  (assert ((run-tool model-tools {:id "p" :name "propose-improvement"
                                  :arguments {:cell "../x" :source "1" :rationale "r" :tests []}}) :error))

  # The capability environment: only the allowed core, contribute-tool and what the declared
  # capabilities grant; no host environment behind it.
  (each forbidden ["(curenv)" "(native/confirm \"s\" \"h\")" "(native/approved? \"h\" \"t\")"
                   "(native/write-atomic \"/tmp/x\" \"x\")" "(os/shell \"true\")" "(file/open \"/etc/passwd\")"
                   "(slurp \"/etc/passwd\")" "(dyn 'native/confirm)" "(setdyn :x 1)" "(eval '(os/exit 1))"
                   "(eval-string \"1\")" "(require \"x\")" "(ffi/native)" "(net/connect \"localhost\" 1)"
                   "(fiber/getenv (fiber/current))" "(table/getproto @{})" "(print 1)" "(yield 1)"
                   "(ev/sleep 0)" "(marshal 1)" "(compile 1)" "(comptime 1)" "(def t try)" "(def m defmacro)"
                   "(with-dyns [:out @\"\"] 1)" "(json-encode 1)" "(around nil :tool identity)"
                   "(contribute-provider nil {})" "(load-cell-source \"1\" [])"]
    (def err (try (do (load-cell-source forbidden []) nil) ([e] (string e))))
    (assert (and err (string/find "unknown symbol" err)) (string forbidden " must not compile: " err)))
  (assert (fails? |(load-cell-source "1" [:os])) "only known capabilities")
  (assert (= 6 (load-cell-source "(defn f [x] (try (* 2 x) ([e] e))) (let [y (f 3)] y)" [])))
  (assert (= "[1]" (load-cell-source "(json-encode [1])" ["json"])) "a declared capability grants its functions")
  (assert (fails? |(native/cell-env false {'json-encode string})) "natives are never extras")
  (assert (fails? |(native/cell-env false {'map identity})) "extras cannot replace the core")

  # Declared capabilities are reviewed and pinned with the source.
  (def json-cell (cell-source add-tool "{:name \"enc\" :description \"Encode\" :params [[:a :integer true]] :run (fn [{:a a}] (json-encode {:a a}))}"))
  (def jt [{:name "enc" :expect "{\"a\":1}" :source `(get-in (run-tool (runtime :tools) {:id "t" :name "enc" :arguments {:a 1}}) [:content 0 :text])`}])
  (def without (stage-generation store {:cell :math :source json-cell :rationale "json" :proposed-by "model" :tests jt}))
  (assert (= :rejected ((validate-generation store without) :status)) "undeclared capability fails validation")
  (def with-json (stage-generation store {:cell :math :source json-cell :rationale "json" :proposed-by "model"
                                          :tests jt :capabilities ["json"]}))
  (def vj (validate-generation store with-json))
  (assert (= :validated (vj :status)) (string/format "%j" vj))
  (assert (string/find "\n  json: encode and decode JSON" (approval-summary store with-json)) "the reviewer sees the capabilities")
  (assert (string/find "contribute-tool only" (approval-summary store v1)))
  (approve-generation store with-json)
  (def json-file (string root "/" with-json "/manifest.jdn"))
  (def approved-manifest (slurp json-file))
  (spit json-file (string/format "%j" (merge (parse approved-manifest) {:capabilities [:hooks :json]})))
  (assert (fails? |(activate-generation store runtime with-json)) "capabilities added after approval refuse activation")
  (spit json-file approved-manifest)
  (activate-generation store runtime with-json)
  (assert (= `{"a":5}` (run (runtime :tools) "enc" {:a 5})))

  # Approvals signed before the rename (the Prime-era "prime generation" label) still
  # verify for the same hash and capabilities; another label, or a label with other
  # capabilities, does not. New approvals sign "omp generation".
  (defn label-hash [label manifest caps]
    (native/digest :sha256 (string label "\nsource " (manifest :hash) "\ncapabilities " caps)))
  (def legacy (stage-generation store {:cell :math :source json-cell :rationale "legacy" :proposed-by "model"
                                       :tests jt :capabilities ["json"]}))
  (validate-generation store legacy)
  (def legacy-file (string root "/" legacy "/manifest.jdn"))
  (defn approve-as [token]
    (def m (parse (slurp legacy-file)))
    (spit legacy-file (string/format "%j" (merge m {:status :approved :approval {:hash (m :hash) :token token}}))))
  (def lm (read-generation store legacy))
  (approve-as (native/confirm "test" (label-hash "other generation" lm "json")))
  (assert (fails? |(activate-generation store runtime legacy)) "an unknown label is refused")
  (approve-as (native/confirm "test" (label-hash "prime generation" lm "hooks json")))
  (assert (fails? |(activate-generation store runtime legacy)) "a legacy token pins its capabilities")
  (approve-as (native/confirm "test" (label-hash "prime generation" lm "json")))
  (activate-generation store runtime legacy)
  (assert (= legacy (active-generation store :math)) "a Prime-era approval still activates")
  (def fresh (stage-generation store {:cell :math :source json-cell :rationale "fresh" :proposed-by "model"
                                      :tests jt :capabilities ["json"]}))
  (validate-generation store fresh)
  (approve-generation store fresh)
  (def fm (read-generation store fresh))
  (assert (native/approved? (label-hash "omp generation" fm "json") (get-in fm [:approval :token])) "new approvals sign omp")
  (assert (not (native/approved? (label-hash "prime generation" fm "json") (get-in fm [:approval :token]))))

  # Quotas: per session (the tool's rate) and for the whole store, with the reason.
  (def small-root (string root "-quota"))
  (defer (remove-tree small-root)
    (def small (open-generations small-root :quota {:pending 2 :per-hour 3 :total 4 :source 200 :tests 2}))
    (defn stage [&opt source] (stage-generation small {:cell :math :source (or source (cell-source add-tool)) :rationale "r" :proposed-by "m"}))
    (defn refusal [f] (try (do (f) nil) ([e] (string e))))
    (assert (string/find "the source is" (refusal |(stage (string/repeat " " 300)))))
    (assert (string/find "3 tests, at most 2" (refusal |(stage-generation small {:cell :math :source "1" :rationale "r" :proposed-by "m"
                                                                                 :tests (seq [i :range [0 3]] {:name (string i) :source "1" :expect 1})}))))
    (def a (stage))
    (def b (stage))
    (assert (string/find "already await validation or review" (refusal stage)))
    (validate-generation small a) # rejected: it has no tests
    (validate-generation small b)
    (def c (stage))
    (assert (string/find "staged in the last hour" (refusal stage)))
    (validate-generation small c)
    (assert (deep= (sorted @[a b c]) (sorted (prune-generations small))) "prune removes rejected generations")
    (assert (empty? (os/dir small-root)))
    (put-in small [:quota :per-hour] 10)
    (each _ [1 2] (validate-generation small (stage)))
    (put-in small [:quota :pending] 10)
    (stage) (stage)
    (assert (string/find "the store keeps 4 generations" (refusal stage)))
    (put-in small [:quota :total] 100)
    (put-in small [:quota :bytes] 100)
    (assert (string/find "would exceed 100 bytes" (refusal stage))))
  (def rated @{})
  (def turn @{})
  (define-tool rated (proposal-tool store :rate {:count 2 :window 3600} :turn turn))
  (defn propose-text [] (def r (run-tool rated {:id "p" :name "propose-improvement"
                                                :arguments {:cell "math" :source (cell-source add-tool) :rationale "r" :tests []}}))
    (get-in r [:content 0 :text]))
  (put turn :untrusted true)
  (assert (string/find "refused for an untrusted turn" (propose-text)))
  (put turn :untrusted false)
  (propose-text) (propose-text)
  (assert (string/find "this session proposed 2 improvements" (propose-text)) "per-session rate")
  (print "Generation lifecycle fixtures passed"))
