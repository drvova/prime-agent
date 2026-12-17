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
  (assert (string/find (native/sha256 (slurp (string root "/" v1 "/source.janet"))) summary))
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
  (assert (string/find "forbidden by sandbox" (get-in escaped [:evidence :results 0 :error])))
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
  (restore-active store rebooted)
  (assert (= "3" (run (rebooted :tools) "add" {:a 1 :b 2})))
  (assert (nil? (get-in rebooted [:tools "mul"])))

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
  (print "Generation lifecycle fixtures passed"))
