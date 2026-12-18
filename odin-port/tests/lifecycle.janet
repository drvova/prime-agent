# Cell lifecycle: registration scopes, unwind, dependencies, settings and around-hooks.
(def registry (new-provider-registry))
(define-protocol registry :toy
  {:request (fn [req] {:path "/toy" :body @{:model (req :model)}})
   :decode (fn [state payload _] [])
   :auth {:header "authorization" :prefix "Bearer "}})
(def rt (new-runtime registry))
(defn tool [name text] {:name name :description name :params [] :run (fn [_] text)})
(defn provider [id] {:id id :protocol :toy :endpoint "https://toy.invalid"})
(defn active? [id] (not (nil? (get-in rt [:active id]))))
(defn hook-count [key] (length (get-in rt [:hooks key])))
(def ok? |(nil? ($ :error)))

# Start contributes tools, providers and hooks; stop removes them; stop is idempotent.
(declare-cell rt {:id :base :start (fn [scope _]
  (contribute-tool scope (tool "ping" "pong"))
  (contribute-provider scope (provider :toy-one))
  (around scope :tool (fn [next call] (next call))))})
(assert (ok? (start-cell rt :base)))
(assert (get-in rt [:tools "ping"]))
(assert (get-in registry [:providers :toy-one]))
(assert (= 1 (hook-count :tool)))
(assert (ok? (start-cell rt :base)) "starting an active cell is a no-op")
(assert (= 1 (hook-count :tool)))
(assert (deep= {:id :base} (stop-cell rt :base)))
(assert (nil? (get-in rt [:tools "ping"])))
(assert (nil? (get-in registry [:providers :toy-one])))
(assert (= 0 (hook-count :tool)))
(assert (deep= {:id :base} (stop-cell rt :base)))
(assert (deep= {:id :never-declared} (stop-cell rt :never-declared)))

# Failure midway through :start unwinds only that cell; another active cell is intact.
(assert (ok? (start-cell rt :base)))
(declare-cell rt {:id :broken :start (fn [scope _]
  (contribute-tool scope (tool "half" "x"))
  (contribute-provider scope (provider :toy-two))
  (around scope :model-request (fn [next req on-event] (next req on-event)))
  (contribute-tool scope (tool "ping" "duplicate")))})
(def refusal (start-cell rt :broken))
(assert (= :broken (refusal :id)))
(assert (string/find "duplicate tool ping" (refusal :error)))
(assert (not (active? :broken)))
(assert (nil? (get-in rt [:tools "half"])))
(assert (nil? (get-in registry [:providers :toy-two])))
(assert (= 0 (hook-count :model-request)))
(assert (= "pong" (((get-in rt [:tools "ping"]) :run) {})))
(assert (get-in registry [:providers :toy-one]))
(assert (= 1 (hook-count :tool)))
(assert (active? :base))
# An error raised by :start itself is also a refusal and unwinds the partial scope.
(declare-cell rt {:id :raises :start (fn [scope _]
  (contribute-tool scope (tool "a" "a"))
  (contribute-tool scope (tool "b" "b"))
  (error "boom"))})
(assert (string/find "boom" ((start-cell rt :raises) :error)))
(assert (deep= @["ping"] (keys (rt :tools))))
# A scope is closed after unwind: late contributions are refused.
(var leaked-scope nil)
(declare-cell rt {:id :leaky :start (fn [scope _] (set leaked-scope scope))})
(assert (ok? (start-cell rt :leaky)))
(stop-cell rt :leaky)
(assert (fails? |(contribute-tool leaked-scope (tool "late" "x"))))
(assert (nil? (get-in rt [:tools "late"])))

# Dependencies start first; a required cell refuses to stop while its dependent is active.
(def started @[])
(defn recording [id & requires]
  (declare-cell rt {:id id :requires requires :start (fn [_ _] (array/push started id))}))
(recording :d1)
(recording :d2 :d1)
(recording :d3 :d1 :d2)
(assert (ok? (start-cell rt :d3)))
(assert (deep= @[:d1 :d2 :d3] started))
(def held (stop-cell rt :d1))
(assert (string/find "required by d2, d3" (held :error)))
(assert (active? :d1))
(assert (ok? (stop-cell rt :d3)))
(assert (ok? (stop-cell rt :d2)))
(assert (ok? (stop-cell rt :d1)))

# Cycles and unknown dependencies are refused before anything starts.
(array/clear started)
(recording :c1 :c2)
(recording :c2 :c1)
(assert (string/find "cycle" ((start-cell rt :c1) :error)))
(recording :lonely :d1 :ghost)
(assert (string/find "unknown cell ghost" ((start-cell rt :lonely) :error)))
(assert (string/find "unknown cell" ((start-cell rt :ghost) :error)))
(assert (empty? started))
(assert (not (active? :d1)))
(assert (fails? |(declare-cell rt {:id :bad :requires ["not-a-keyword"] :start identity})))
(assert (fails? |(declare-cell rt {:id :bad :start identity :extra true})))
(assert (fails? |(declare-cell rt {:id "bad" :start identity})))

# Settings are validated by the cell's contract before :start runs.
(var seen-settings nil)
(declare-cell rt {:id :configured :settings [[:greeting :string true]]
                  :start (fn [_ settings] (set seen-settings settings))})
(assert (string/find "missing field greeting" ((start-cell rt :configured) :error)))
(assert (string/find "invalid field" ((start-cell rt :configured {:greeting 1}) :error)))
(assert (string/find "unknown" ((start-cell rt :configured {:greeting "hi" :x 1}) :error)))
(assert (nil? seen-settings))
(assert (ok? (start-cell rt :configured {:greeting "hi"})))
(assert (= "hi" (seen-settings :greeting)))
# An absent optional setting takes its declared default; a given one is still checked.
(var defaulted nil)
(declare-cell rt {:id :defaulted :settings [[:greeting :string false "what to say" "hello"]
                                            [:loud :boolean false nil false]]
                  :start (fn [_ settings] (set defaulted settings))})
(assert (ok? (start-cell rt :defaulted)))
(assert (deep= @{:greeting "hello" :loud false} defaulted))
(stop-cell rt :defaulted)
(assert (ok? (start-cell rt :defaulted {:greeting "hi"})))
(assert (= "hi" (defaulted :greeting)))
(stop-cell rt :defaulted)
(assert (string/find "invalid field" ((start-cell rt :defaulted {:loud "yes"}) :error)))
# A default must fit its field, and a required field has none.
(assert (fails? |(contract-decode [[:n :integer false nil "x"]] {})))
(assert (fails? |(contract-decode [[:n :integer true nil 1]] {})))
(assert (fails? |(contract-schema [[:n :integer false nil "x"]])))
# A dependency whose settings are required cannot be started implicitly.
(recording :needs-configured :configured)
(stop-cell rt :configured)
(assert (string/find "configured settings" ((start-cell rt :needs-configured) :error)))

# Hooks compose newest outermost, are removed on stop, and only declared points exist.
(defn tagger [id tag]
  (declare-cell rt {:id id :start (fn [scope _]
    (around scope :tool (fn [next x] (string tag "(" (next x) ")"))))}))
(tagger :outer-old "old")
(tagger :outer-new "new")
(stop-cell rt :base)
(start-cell rt :outer-old)
(start-cell rt :outer-new)
(assert (= "new(old(x))" (run-hook rt :tool string "x")))
(stop-cell rt :outer-new)
(assert (= "old(x)" (run-hook rt :tool string "x")))
(stop-cell rt :outer-old)
(assert (= "x" (run-hook rt :tool string "x")))
(assert (fails? |(run-hook rt :transport string "x")))
(declare-cell rt {:id :sneaky :start (fn [scope _] (around scope :credentials identity))})
(assert (string/find "unknown hook point" ((start-cell rt :sneaky) :error)))

# Live redefinition: re-declare and restart replaces behaviour.
(declare-cell rt {:id :greeter :start (fn [scope _] (contribute-tool scope (tool "greet" "v1")))})
(start-cell rt :greeter)
(declare-cell rt {:id :greeter :start (fn [scope _] (contribute-tool scope (tool "greet" "v2")))})
(assert (= "v1" (((get-in rt [:tools "greet"]) :run) {})) "takes effect on restart")
(stop-cell rt :greeter)
(start-cell rt :greeter)
(assert (= "v2" (((get-in rt [:tools "greet"]) :run) {})))
(stop-cell rt :greeter)

# An agent turn with a runtime: a :model-request hook adds a system line and a
# :tool hook rewrites a result; the runtime's tools are used when :tools is absent.
(declare-cell rt {:id :assistant-tools :start (fn [scope _]
  (contribute-tool scope {:name "add" :description "Add" :params [[:a :integer true] [:b :integer true]]
                          :run (fn [{:a a :b b}] (+ a b))})
  (around scope :model-request
    (fn [next request on-event]
      (next (merge request {:system (string (request :system) "\ncells are active")}) on-event)))
  (around scope :tool
    (fn [next call]
      (def result (next call))
      (merge result {:content [{:type :text :text (string "sum=" (get-in result [:content 0 :text]))}]}))))})
(assert (ok? (start-cell rt :assistant-tools)))
(def requests @[])
(def replies [{:role :assistant :stop :tool-use :usage (usage)
               :content [{:type :tool-call :id "t1" :name "add" :arguments {:a 2 :b 3}}]}
              {:role :assistant :stop :stop :usage (usage) :content [{:type :text :text "5"}]}])
(defn scripted [request on-event]
  (array/push requests request)
  (replies (dec (length requests))))
(def outcome (agent-turn @{:context (new-context) :call scripted :model "m" :system "base"
                           :runtime rt :budget 3} "add"))
(assert (= :complete (outcome :status)))
(assert (= "base\ncells are active" ((first requests) :system)))
(assert (= "add" (get-in (first requests) [:tools 0 :name])))
(def tool-result (find |(= :tool-result ($ :role)) ((last requests) :messages)))
(assert (= "sum=5" (get-in tool-result [:content 0 :text])))
(each request requests (model-request request))
# After stop the same agent runs without hooks or tools.
(stop-cell rt :assistant-tools)
(array/clear requests)
(def plain (agent-turn @{:context (new-context)
                         :call (fn [request _] (array/push requests request) (replies 1))
                         :model "m" :system "base" :runtime rt :budget 1} "hi"))
(assert (= :complete (plain :status)))
(assert (= "base" ((first requests) :system)))
(assert (nil? ((first requests) :tools)))
(assert (empty? (rt :tools)))
(assert (= 0 (hook-count :tool)))
(assert (= 0 (hook-count :model-request)))
(print "Cell lifecycle and around-hook tests passed")
