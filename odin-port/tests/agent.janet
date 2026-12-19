# Agent loop over normalized messages with a scripted model.
(defn text-message [text] {:role :user :content [{:type :text :text text}]})
(defn assistant [stop & content]
  {:role :assistant :content content :stop stop :usage (usage :input 10 :output 2)})
(defn call [id name args] {:type :tool-call :id id :name name :arguments args})

# Exact recall survives eviction; the projection keeps tool calls paired.
(def ctx (new-context))
(def first-id (record-entry ctx (text-message "retain exact text")))
(evict-entry ctx first-id)
(assert (empty? (visible-messages ctx)))
(assert (= "retain exact text" (get-in (recall-entry ctx first-id) [:message :content 0 :text])))
(restore-entry ctx first-id)
(assert (= 1 (length (visible-messages ctx))))
(def call-id (record-entry ctx {:role :assistant :content [(call "c1" "eval" {:code "1"})]}))
(def result-id (record-entry ctx {:role :tool-result :id "c1" :name "eval"
                                   :content [{:type :text :text "a very long result"}]}))
(evict-entry ctx result-id)
(def stubbed (last (visible-messages ctx)))
(assert (= "c1" (stubbed :id)))
(assert (string/find (string "recall history entry " result-id) (get-in stubbed [:content 0 :text])))
(assert (= "a very long result" (get-in (recall-entry ctx result-id) [:message :content 0 :text])))
(evict-entry ctx call-id)
(assert (= 1 (length (visible-messages ctx))) "orphaned results are not projected")
(assert (fails? |(record-entry ctx {:role :user :content "not blocks"})))

# Tool declarations derive both schema and validation.
(def tools @{})
(define-tool tools {:name "add" :description "Add two integers"
                    :params [[:a :integer true "left"] [:b :integer true]]
                    :run (fn [{:a a :b b}] (+ a b))})
(def env (table/clone (curenv)))
(define-tool tools (eval-tool |(eval-string $ env)))
(assert (= (string `[{"description":"Add two integers","name":"add","parameters":{"additionalProperties":false,`
  `"properties":{"a":{"description":"left","type":"integer"},"b":{"type":"integer"}},"required":["a","b"],"type":"object"}},`
  `{"description":"Evaluate Janet source and return the result.","name":"eval","parameters":{"additionalProperties":false,`
  `"properties":{"code":{"description":"Janet source to evaluate","type":"string"},`
  `"timeout":{"description":"seconds this cell may run (1-600)","type":"integer"}},"required":["code"],"type":"object"}}]`)
  (json-encode (tool-specs tools))))
(assert (= "5" (get-in (run-tool tools (call "x" "add" {:a 2 :b 3})) [:content 0 :text])))
(assert ((run-tool tools (call "x" "add" {:a 2})) :error))
(assert ((run-tool tools (call "x" "add" {:a 2 :b 3 :c 4})) :error))
(assert ((run-tool tools (call "x" "missing" {})) :error))
# A typed field's default is part of its schema and fills an absent argument.
(def defaults @{})
(define-tool defaults {:name "greet" :description "Greet"
                       :params [[:name :string true] [:times :integer false "repeat count" 2]]
                       :run (fn [{:name n :times t}] (string/repeat n t))})
(assert (= `{"default":2,"description":"repeat count","type":"integer"}`
           (json-encode (get-in (tool-specs defaults) [0 :parameters :properties :times]))))
(assert (= "abab" (get-in (run-tool defaults (call "x" "greet" {:name "ab"})) [:content 0 :text])))
(assert (= "ab" (get-in (run-tool defaults (call "x" "greet" {:name "ab" :times 1})) [:content 0 :text])))

# A scripted model drives a multi-step turn: eval, add, then answer.
(def requests @[])
(def replies @[(assistant :tool-use (call "t1" "eval" {:code "(def learned 41)"}))
               (assistant :tool-use {:type :text :text "adding"} (call "t2" "add" {:a 41 :b 1})
                          (call "t3" "eval" {:code "(error :expected)"}))
               (assistant :stop {:type :text :text "42"})])
(defn scripted [request on-event]
  (array/push requests request)
  (def reply (replies (dec (length requests))))
  (when on-event (each block (reply :content) (on-event block)))
  reply)
(def agent @{:context (new-context) :call scripted :model "m" :system "be exact"
             :tools tools :budget 5})
(def seen @[])
(def outcome (agent-turn agent "learn and add" :on-event |(array/push seen $)))
(assert (= :complete (outcome :status)))
(assert (= 3 (outcome :steps)))
(assert (= "42" (get-in outcome [:message :content 0 :text])))
(assert (deep= (usage :input 30 :output 6) (outcome :usage)))
(assert (= 5 (length (filter |(not= :tool-result ($ :type)) seen))))
(assert (deep= @["eval" "add" "eval"] (seq [e :in seen :when (= :tool-result (e :type))] (e :name)))
        "each tool result is announced after it runs")
(def final-request (last requests))
(assert (= "be exact" (final-request :system)))
(assert (= 2 (length (final-request :tools))))
(def results (filter |(= :tool-result ($ :role)) (final-request :messages)))
(assert (= ["41" "42"] (tuple ;(map |(get-in $ [:content 0 :text]) (array/slice results 0 2)))))
(assert ((last results) :error))
(assert (= "expected" (get-in (last results) [:content 0 :text])))
# Every request is valid for the shared protocol layer.
(each request requests (model-request request))

# Budget, failures and retries.
(defn looping [request on-event] (assistant :tool-use (call "l" "add" {:a 1 :b 1})))
(def budget (agent-turn @{:context (new-context) :call looping :model "m" :tools tools :budget 2} "loop"))
(assert (= :budget (budget :status)))
(assert (= 2 (budget :steps)))
(var attempts 0)
(defn flaky [request on-event]
  (if (< (++ attempts) 3)
    {:role :assistant :content [] :stop :error :usage (usage)
     :failure {:kind :rate-limit :retryable true} :error-message "slow down"}
    (assistant :stop {:type :text :text "ok"})))
(def retried (agent-turn @{:context (new-context) :call flaky :model "m" :tools @{} :budget 1
                           :retries 2 :backoff 0} "retry"))
(assert (= :complete (retried :status)))
(assert (= 3 attempts))
(set attempts 0)
(def gave-up (agent-turn @{:context (new-context) :call flaky :model "m" :tools @{} :budget 1
                           :retries 1 :backoff 0} "retry"))
(assert (= :error (gave-up :status)))
(assert (= :rate-limit (get-in gave-up [:failure :kind])))
# A signed thinking block is bound to everything before it: after the first hidden entry,
# assistant messages are projected without their thinking blocks (else Anthropic answers
# 400 "Invalid `signature` in `thinking` block"); before it, and with nothing hidden, they
# keep them. The benchmark's context-pressure task hit this (bench/RESULTS.md).
(let [ctx (new-context)
      think (fn [n] {:type :thinking :text (string "plan " n) :signature (string "sig" n)})
      thoughts (fn [m] (length (filter |(= :thinking ($ :type)) (m :content))))]
  (record-entry ctx (text-message "go"))
  (record-entry ctx {:role :assistant :content [(think 1) (call "t1" "eval" {:code "1"})] :stop :tool-use})
  (def r1 (record-entry ctx {:role :tool-result :id "t1" :name "eval" :content [{:type :text :text "big"}]}))
  (record-entry ctx {:role :assistant :content [(think 2) (call "t2" "eval" {:code "2"})] :stop :tool-use})
  (record-entry ctx {:role :tool-result :id "t2" :name "eval" :content [{:type :text :text "small"}]})
  (record-entry ctx {:role :assistant :content [(think 3)] :stop :stop})
  (assert (deep= @[0 1 0 1 0 1] (map |(if (= :assistant ($ :role)) (thoughts $) 0) (visible-messages ctx))))
  (evict-entry ctx r1)
  (def projected (visible-messages ctx))
  (assert (deep= @[0 1 0 0 0 1] (map |(if (= :assistant ($ :role)) (thoughts $) 0) projected))
          "thinking after the hidden result is dropped; a thinking-only message keeps its block")
  (assert (= "t2" (get-in projected [3 :content 0 :id])) "the call itself stays")
  (assert (= 1 (thoughts (get-in (recall-entry ctx 3) [:message]))) "the history keeps the block")
  (assert (= (projected 3) ((visible-messages ctx) 3)) "the projection is stable (size cache)")
  (restore-entry ctx r1)
  (assert (deep= @[0 1 0 1 0 1] (map |(if (= :assistant ($ :role)) (thoughts $) 0) (visible-messages ctx)))))
# code-points decodes with client.janet's strict utf8-at: each byte of an overlong or
# truncated sequence is U+FFFD.
(assert (deep= @[0x41 0xe9 0x1f600 0xfffd 0xfffd 0xfffd] (code-points "A\u00e9\U01f600\xc0\x80\xe2")))
# Characters are counted and cut one way (client.janet): one per byte that is not a UTF-8
# continuation byte, as Rust's chars() counts valid text. The context estimate (chars/4,
# rounded up) counts them so, as does the todo limit (tests/todo.janet).
(def mixed "a\u00e9\u6f22\U01f600b") # 1 + 2 + 3 + 4 + 1 bytes, 5 characters
(assert (= 5 (utf8-length mixed)))
(assert (= "a\u00e9\u6f22" (take-chars mixed 3)))
(assert (= mixed (take-chars mixed 9)))
(assert (= "\U01f600b" (utf8-tail mixed 2)))
(assert (= mixed (utf8-tail mixed 5)))
(assert (= mixed (utf8-tail mixed 9)))
(assert (= "" (utf8-tail mixed 0)))
(assert (= 2 (estimate-message {:content [{:type :text :text (string/repeat "\u00e9" 5)}]})) "5 characters, not 10 bytes")

# The system prompt's function block lists exactly cell-api.janet's public functions (but
# those it deliberately leaves out), and README.md names each one it lists.
(def cell-api-public
  (seq [form :in (parse-all (slurp "agent/cell-api.janet"))
        :when (and (tuple? form) (index-of (first form) ['def 'defn 'defmacro 'var]))]
    (string (form 1))))
(def listed (mapcat first cell-function-lines))
(assert (= (length listed) (length (distinct listed))) "each function is introduced once")
(assert (deep= (sort (array ;listed ;unlisted-cell-functions)) (sort (array ;cell-api-public)))
        (string/format "prompt %q vs cell-api %q" (sort (array ;listed ;unlisted-cell-functions)) (sort (array ;cell-api-public))))
(each [names line] cell-function-lines
  (each name names (assert (peg/find ~(* "(" ,name (set " )")) line) name))
  (assert (string/find line default-system-prompt) line))
(def readme (slurp "README.md"))
(each name listed
  (assert (peg/find ~(* "`" ,name (+ "`" " ")) readme) (string "README.md names " name)))

(print "Agent loop and exact recall tests passed")
