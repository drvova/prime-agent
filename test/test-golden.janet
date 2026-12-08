# Replays test/golden/cases.janet in fresh kernels and compares each cell's
# result with test/golden/expected.jsonl; BLESS=1 rewrites the record.
(use ./harness)
(import ../src/kernel/worker :as worker)
(import ../src/types :as types)
(import ../src/agent :as agent)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-golden-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def expected-path "test/golden/expected.jsonl")
(def cases (eval-string (slurp "test/golden/cases.janet")))

(defn result-of [r]
  # What a cell answered, without what varies between runs.
  (def out @{:status (string (r :status))})
  (each k [:value :error :output] (when-let [v (r k)] (unless (= v "") (put out k v))))
  (table/to-struct out))

(defn run-case [[name cells]]
  (def k (worker/open-kernel {:scope (types/make-scope :cwd tmp :session-id "golden")
                              :tool-modules agent/default-tool-modules}))
  (defer (worker/close-kernel k)
    {:case name
     :cells (tuple/slice (map |{:in $ :out (result-of (worker/kernel-eval k $ :timeout 20))} cells))}))

(def actual (map run-case cases))
(def text (string/join (map |(string (json/encode $) "\n") actual)))

(if (os/getenv "BLESS")
  (do (spit expected-path text) (print "  blessed " (length actual) " cases"))
  (let [want (if (os/stat expected-path) (map json/decode (filter |(not= $ "") (string/split "\n" (slurp expected-path)))) @[])]
    (deftest the-golden-record-has-every-case
      (is= (tuple/slice (map |($ :case) actual)) (tuple/slice (map |($ :case) want))))
    (each a actual
      (def w (find |(= ($ :case) (a :case)) want))
      (deftest (string "golden: " (a :case))
        (is w (string "no recorded result; run BLESS=1"))
        (is= (length (a :cells)) (length (get w :cells [])))
        (each [ac wc] (map tuple (a :cells) (get w :cells []))
          (is= (json/decode (json/encode (ac :out))) (wc :out)))))))

(report)
