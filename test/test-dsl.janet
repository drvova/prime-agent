(use ./harness)
(import ../src/dsl :as dsl)
(import ../src/types :as types)
(import ../src/telemetry :as tm)
(use ../src/dsl)

(def-tool add-up
  "Add numbers, optionally scaled."
  [a :number b :number &named scale [:number 1] label :string]
  (def sum (* scale (+ a b)))
  (if label (string label "=" sum) sum))

(def-tool touch
  "Pretend to write a file under the session's directory."
  {:effect :write}
  [path :string]
  (types/scope-path (ctx :scope) path))

(def-tool joined "Join strings." [sep :string & parts] (string/join parts sep))

(def-tool listing "List a server's entries." [&opt server :string &named kind [:string "tools"]]
  [server kind])

(def env (curenv))
(def scope (types/make-scope :cwd "/work/proj"))

(deftest contract-and-defaults
  (def f (dsl/bind-tool add-up {:scope scope}))
  (is= 3 (f 1 2))
  (is= 9 (f 1 2 :scale 3))
  (is= "s=6" (f 1 2 :label "s" :scale 2))
  (throws (f 1) "add-up: expected 2 arguments, got 1")
  (throws (f 1 2 :nope 1) "add-up: unknown option :nope")
  (throws (f 1 2 :scale 1 :scale 2) "given twice")
  (throws (f 1 2 :scale) "needs a value")
  (throws (f 1 "x") "add-up: b expected number"))

(deftest optional-positionals-may-be-left-out
  (def f (dsl/bind-tool listing {}))
  (is= [nil "tools"] (f))
  (is= ["a" "prompts"] (f "a" :kind "prompts"))
  (is= [nil "prompts"] (f :kind "prompts"))
  (throws (f "a" "b") "listing: expected 0 to 1 arguments, got 2")
  (throws (f 5) "listing: server expected string")
  (is= "(listing [server] :kind \"tools\")\n  List a server's entries." (dsl/tool-doc listing)))

(deftest rest-parameters-are-exempt
  (is= "a-b-c" ((dsl/bind-tool joined {}) "-" "a" "b" "c")))

(deftest policy-is-asked-before-the-body-runs
  (def asked @[])
  (def ctx {:scope scope
            :policy (fn [call] (array/push asked call)
                      (if (= (call :effect) :write)
                        (string "refused for an untrusted turn: " (call :call)) true))})
  (throws ((dsl/bind-tool touch ctx) "x.txt") `refused for an untrusted turn: (touch "x.txt")`)
  (is= 3 ((dsl/bind-tool add-up ctx) 1 2))
  (is= [:write :pure] (tuple/slice (map |($ :effect) asked))))

(deftest tool-sees-its-session-scope
  (is= "/work/proj/a/b" ((dsl/bind-tool touch {:scope scope}) "a/./c/../b")))

(deftest docs-and-schema-are-generated
  (is= "(add-up a b :scale 1 :label string)\n  Add numbers, optionally scaled." (dsl/tool-doc add-up))
  (is= {:type "object"
        :properties {"a" {:type "number"} "b" {:type "number"} "label" {:type "string"}
                     "scale" {:type "number"}}
        :required ["a" "b"]}
       ((dsl/tool-json-schema add-up) :input_schema)))

(deftest environment-is-the-registry
  (is= @["add-up" "joined" "listing" "touch"] (map |($ :name) (dsl/tools-in env))))

(def-skill greeter "Says hello." (defn greet [who] (string "hello " who)))
(def-agent reviewer "Reviews a diff." {:reach :read-only :max-turns 4} [diff]
  (string "Review:\n" diff))
(def-source nightly "Nightly sweep." {:kind :timer :every "1d"} [ev] [:fired ev])

(deftest skills-agents-sources-are-data
  (is= '((defn greet [who] (string "hello " who))) (greeter :forms))
  (is= "Review:\nd" ((reviewer :prompt) "d"))
  (is= [:fired 1] ((nightly :handler) 1))
  (throws (eval '(def-agent bad "x" {:reach :everything} [] "") env) "reach"))

(deftest scope-is-immutable-data
  (def s2 (types/scope-with scope :cwd "sub" :env {"A" "1"}))
  (is= "/work/proj/sub" (s2 :cwd))
  (is= "/work/proj" (scope :cwd))
  (is= "1" (types/scope-getenv s2 "A"))
  (throws (types/make-scope :cwd "relative") "absolute")
  (throws (types/scope-with scope :trust :root) "trust"))

(tm/defevent kernel-deprecated-alias-used {:alias :string})

(deftest telemetry-never-waits-on-a-hanging-sink
  # Red-first guard: a sink that never returns must not delay the emitter.
  (def em (tm/emitter (fn [_] (ev/sleep 1e9)) :capacity 4))
  (def t0 (os/clock :monotonic))
  (for i 0 100 (tm/emit em kernel-deprecated-alias-used {:alias "x"}))
  (is (< (- (os/clock :monotonic) t0) 0.05) "emit waited on the sink")
  (is (> (em :dropped) 0))
  (throws (tm/emit em kernel-deprecated-alias-used {:alias @"buf"}) "must be string")
  (throws (tm/emit em kernel-deprecated-alias-used {:prompt "x"}) "undeclared")
  (tm/stop em))

(deftest telemetry-delivers-in-the-background
  (def got @[])
  (def em (tm/emitter (fn [batch] (array/concat got batch))))
  (tm/emit em kernel-deprecated-alias-used {:alias "rz-open"})
  (ev/sleep 0.01)
  (is= ["kernel deprecated alias used"] (tuple/slice (map |($ :event) got)))
  (tm/stop em))

(report)
