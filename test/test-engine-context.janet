# Ported from pa-core session_engine/context_edits/tests.rs and turn_boundary.
(use ./harness)
(import ../src/engine/context-edits :as ce)
(import ../src/agent :as agent)
(import ../src/types :as types)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-context-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def conversation
  [{:role :user :text "go"}
   {:role :assistant :text "" :calls [{:id "call_a" :code "1"} {:id "call_b" :code "2"}]}
   {:role :tool :id "call_a" :text "a long dead end\nmore"}
   {:role :tool :id "call_b" :text "the useful result"}])

(deftest handles-are-stable-eight-hex-digits
  # FNV-1a 32 test vectors.
  (is= ["811c9dc5" "e40c292c" "bf9cf968"] [(ce/handle "") (ce/handle "a") (ce/handle "foobar")])
  (is= (ce/handle "call_a") (ce/handle "call_a"))
  (is (not= (ce/handle "call_a") (ce/handle "call_b")))
  (is (peg/match ~(* (8 (range "09" "af")) -1) (ce/handle "call_a"))))

(deftest edits-change-only-the-view
  (def e (ce/make-edits))
  (def [ha hb] [(ce/handle "call_a") (ce/handle "call_b")])
  (is= {:enabled true :dropped @[ha] :notes {ha "wrong file"}}
       ((ce/apply-edit e conversation {:drop ha :note "wrong file"}) :status))
  (ce/apply-edit e conversation {:note "checked twice" :at "call_b"})
  (is= @[(string "[dropped " ha ": a long dead end; note: wrong file] ((context-edit :restore [\"" ha "\"]) brings it back)")
         (string "the useful result\n[note] checked twice\n[result " hb "]")]
       (map |($ :text) (filter |(= ($ :role) :tool) (ce/view e conversation))))
  # The conversation itself keeps every result whole.
  (is= "a long dead end\nmore" ((conversation 2) :text))
  (ce/apply-edit e conversation {:restore [ha] :note "" :at ha})
  (is= {:enabled true :dropped @[] :notes {hb "checked twice"}} (ce/status e conversation)))

(deftest an-edit-is-refused-when-off-or-the-handle-unknown
  (throws (ce/apply-edit (ce/make-edits false) conversation {:drop "call_a"}) "context-edit is off")
  (throws (ce/apply-edit (ce/make-edits) conversation {:drop "deadbeef"})
          "no result in the context has the handle deadbeef")
  (throws (ce/apply-edit (ce/make-edits) conversation {:note "x"}) ":note needs :at")
  (throws (ce/apply-edit (ce/make-edits) conversation {}) "name results to :drop or :restore"))

(deftest a-cell-drops-a-result-from-the-next-request
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[]}))
  (defer (agent/close-session s)
    # The model reads a handle from the result it re-reads; here the test names it.
    (put s :script @[{:code `(string/repeat "noise " 3)`}
                     {:code (string `(context-edit :drop "` (ce/handle "c1") `")`)}
                     {:text "done"}])
    (put s :messages @[{:role :user :text "earlier"} {:role :assistant :text "" :calls [{:id "c1" :code "1"}]}
                       {:role :tool :id "c1" :text "an old result"}
                       {:role :assistant :text "ok" :calls []}])
    (is= "done" ((agent/run-turn s "go") :text))
    (is= "an old result" (get-in s [:messages 2 :text]))
    (is (string/has-prefix? "[dropped " ((first (filter |(= ($ :role) :tool) (ce/view (s :context-edits) (s :messages)))) :text)))))

(deftest a-compaction-a-cell-asks-for-runs-after-the-steps-cells
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :compact-keep-tokens 1
            :script @[{:code ["(compact :focus \"names\")" "(+ 1 2)"]}
                      {:text "summary of the earlier part"}
                      {:text "after"}]}))
  (defer (agent/close-session s)
    (put s :messages @[{:role :user :text "first question"} {:role :assistant :text "first answer" :calls []}])
    (is= "after" ((agent/run-turn s "go") :text))
    # Both results stand together before the compaction; nothing came between a call and its result.
    (def roles (map |($ :role) (s :messages)))
    (is= @[:user :user :assistant :tool :tool :user :assistant] roles)
    (is (string/find "Compacted" (get-in s [:messages 5 :text])))))

(report)
