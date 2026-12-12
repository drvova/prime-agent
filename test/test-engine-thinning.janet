# Ported from pa-core session_engine/context_thinning/tests.rs: the pressure
# gate, the protected results, the cache-stable boundary and the recall
# round trip.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/spill :as spill)
(import ../src/spill_preview :as preview)
(import ../src/ai/models :as models)
(import ../src/engine/context-thinning :as thinning)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-thinning-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn cell-output
  "A realistic cell body of `chars` characters: numbered lines."
  [seed chars]
  (def out @"")
  (var line 0)
  (while (< (length out) chars)
    (buffer/push out (string/format "[%d] line %d: value=%d\n" seed line (+ (* line 7) seed)))
    (++ line))
  (string (buffer/slice out 0 chars)))

(defn call [i &opt code] {:role :assistant :text "" :calls [{:id (string "call-" i) :code (or code (string/format "(run %j)" (string "call-" i)))}]})
(defn result [i text &opt error] {:role :tool :id (string "call-" i) :text text :error error})

(defn history [rounds chars]
  (def m @[{:role :user :text "fix the failing build"}])
  (for i 0 rounds (array/push m (call i) (result i (cell-output i chars))))
  m)

(defn thinned-text [text]
  # Its surprise-weighted preview (pinned by test-spill-preview.janet) within
  # the 360-char budget, then its handle.
  (string (preview/build text 360) "\n" (spill/thinned-marker text (length text))))

(def on (merge thinning/defaults {:enabled true}))

(defn expected [messages indexes]
  # The view with the results of rounds `indexes` thinned, and the stats.
  (def view (array ;messages))
  (var saved 0)
  (each i indexes
    (def at (+ 2 (* 2 i)))
    (def original ((messages at) :text))
    (def t (thinned-text original))
    (+= saved (- (length original) (count |(not= 0x80 (band $ 0xC0)) t)))
    (put view at (merge (messages at) {:text t})))
  {:messages view :thinned (length indexes) :chars-saved saved})

(deftest below-the-threshold-the-view-is-unchanged
  (def messages (history 20 4000))
  (is= {:messages messages :thinned 0 :chars-saved 0} (thinning/thin messages 1000000 on tmp)))

(deftest at-a-crossing-every-round-but-the-newest-thins
  # 20 rounds of ~4k chars in a 20k-token window: rounds 0..6 thin at the
  # first crossing and 6..11 at the second; the error result thins like the rest
  # and the small one never does.
  (def messages @[{:role :user :text "fix the failing build"}])
  (for i 0 20
    (case i
      2 (array/push messages (call 2 "(fs-edit \"a\" 'old: \"x\" 'new: \"y\")") (result 2 (cell-output 2 4000) true))
      4 (array/push messages (call 4) (result 4 (cell-output 4 300)))
      (array/push messages (call i) (result i (cell-output i 4000)))))
  (array/push messages {:role :assistant :text "the traceback in call-3 points at the parser" :calls []})
  (is= (expected messages [0 1 2 3 5 6 7 8 9 10]) (thinning/thin messages 20000 on tmp)))

(deftest at-a-crossing-a-read-a-later-cell-repeated-thins
  # Round 12 reads a.rs, which round 15 reads again before the second
  # crossing; round 13 reads b.rs once and stays whole.
  (def messages @[{:role :user :text "fix the failing build"}])
  (for i 0 20
    (def code (case i 12 "(fs-read \"/w/src/a.rs\")" 15 "(fs-read \"/w/src/a.rs\")" 13 "(fs-read \"/w/src/b.rs\")"))
    (array/push messages (call i code) (result i (cell-output i 4000))))
  (is= (expected messages [0 1 2 3 4 5 6 7 8 9 12]) (thinning/thin messages 20000 on tmp)))

(deftest a-result-past-two-mib-thins-to-its-head-and-tail
  # A preview's selection reads the whole text: past 2 MiB the plain cut.
  (def messages (history 20 4000))
  (def big (cell-output 0 (+ 1 (* 2 1024 1024))))
  (put messages 2 (result 0 big))
  (is= (string (string/slice big 0 240) "\n" (spill/thinned-marker big (length big)) "\n"
               (string/slice big (- (length big) 120)))
       (get-in (thinning/thin messages 20000 on tmp) [:messages 2 :text])))

(deftest on-a-large-window-the-ceiling-thins-before-the-percentage
  (def messages (history 50 16000))
  (is= [32 {:messages messages :thinned 0 :chars-saved 0}]
       [((thinning/thin messages 1000000 on tmp) :thinned)
        (thinning/thin messages 1000000 (merge on {:ceiling-tokens 0}) tmp)]))

(deftest a-long-session-rewrites-already-sent-results-only-at-a-crossing
  (def sizes [1800 9000 400 24000 3500 65536 700 12000])
  (def messages @[{:role :user :text "port the parser and make the suite pass"}])
  (def breaks @[])
  (def crossings @[])
  (var thinned 0)
  (var previous nil)
  (for i 0 120
    (array/push messages (merge (call i) {:text (string/format "as call-%d showed, next" (max 0 (- i 20)))})
                (result i (cell-output i (sizes (% i (length sizes))))))
    (def view (thinning/thin messages 200000 on tmp))
    (when (> (view :thinned) thinned) (array/push crossings i))
    (set thinned (view :thinned))
    # A break: a message the previous request sent changed.
    (when (and previous (not (deep= previous (array/slice (view :messages) 0 (length previous)))))
      (array/push breaks i))
    (set previous (array ;(view :messages))))
  (is= [crossings crossings] [breaks crossings])
  (is (>= (length crossings) 3)))

(deftest the-engine-sends-the-thinned-view-and-keeps-the-transcript-whole
  (def model ((models/register {:id "faux-thin" :provider :faux :context 2000 :max-output 100
                                :input-price 0 :output-price 0}) :id))
  (def big "(string/repeat \"ab\" 2000)")
  (def last-request @{:text "done"})
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp) :model model :auto-compact false
                              :spill-dir (string tmp "/spill")
                              :context-thinning {:enabled true :keepRecentRounds 1}
                              :script @[{:code big} {:code big} {:code big} last-request]}))
  (defer (agent/close-session s)
    (agent/run-turn s "print")
    (def stored (filter |(= ($ :role) :tool) (s :messages)))
    (def sent (filter |(= ($ :role) :tool) (last-request :seen)))
    (def whole ((stored 0) :text))
    (def thinned (thinned-text whole))
    # The oldest result went out thinned (the request tags it after); the
    # conversation keeps it whole and its handle reads it back.
    (is= [thinned whole]
         [(string/slice ((sent 0) :text) 0 (length thinned))
          (spill/read-handle (string tmp "/spill") (string spill/handle-prefix (spill/id-of whole)))])))

(report)
