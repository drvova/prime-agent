(use ./harness)
(import ../src/runtime/keeper :as keeper)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-keeper-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def janet (dyn *executable*))
(def fast {:initial-backoff 0.01 :max-backoff 0.04 :give-up-after 5 :stable-lifetime 30})

(defn lines [path] (filter |(not (empty? $)) (string/split "\n" (slurp path))))

(deftest the-restart-policy-backs-off-and-gives-up
  (is= {:restart true :consecutive 1 :backoff 0.25} (keeper/judge keeper/policy 0 1))
  (is= {:restart true :consecutive 3 :backoff 1} (keeper/judge keeper/policy 2 1))
  (is= {:restart true :consecutive 4 :backoff 2} (keeper/judge keeper/policy 3 1))
  (is= {:give-up true :consecutive 5} (keeper/judge keeper/policy 4 1))
  (is= {:restart true :consecutive 1 :backoff 0.25} (keeper/judge keeper/policy 4 31))
  (is= {:restart true :consecutive 3 :backoff 0.04} (keeper/judge fast 2 1)))

(deftest a-crash-loop-is-restarted-then-given-up-with-each-death-recorded
  (def dir (string tmp "/loop"))
  # The stand-in daemon appends the death it was started after, then crashes.
  (def seen (string tmp "/loop-seen"))
  (def prog (string "(with [f (file/open \"" seen "\" :a)] (file/write f (or (os/getenv \"" keeper/death-env "\") \"none\") \"\\n\")) (os/exit 3)"))
  (is= 1 (keeper/run dir [janet "-e" prog] (merge (os/environ) {keeper/keeper-env "1"}) :policy-override fast))
  (def deaths (map json/decode (lines (string dir "/" keeper/death-log))))
  (is= @[1 2 3 4 5] (map |($ :consecutive) deaths))
  (is= @[false false false false true] (map |($ :gaveUp) deaths))
  (is= @[3 3 3 3 3] (map |($ :exitCode) deaths))
  (def handed (lines seen))
  (is= "none" (first handed))
  (is= (map |($ :pid) (slice deaths 0 4)) (map |((json/decode $) :pid) (slice handed 1)))
  (is (not (os/stat (string dir "/" keeper/owner-file)))))

(deftest a-deliberate-end-is-not-restarted
  (def dir (string tmp "/clean"))
  (is= 0 (keeper/run dir [janet "-e" "(os/exit 0)"] (os/environ) :policy-override fast))
  (is (not (os/stat (string dir "/" keeper/death-log))))
  # A stop that escalated to a kill records its intent first.
  (def dir2 (string tmp "/intent"))
  (os/mkdir dir2)
  (def prog (string "(spit \"" dir2 "/" keeper/stop-intent-file "\" (string (math/floor (* 1000 (os/clock :realtime))))) (os/exit 9)"))
  (is= 0 (keeper/run dir2 [janet "-e" prog] (os/environ) :policy-override fast))
  (is (not (os/stat (string dir2 "/" keeper/death-log))))
  # An intent left over from before the lifetime began is not this stop's.
  (def dir3 (string tmp "/stale"))
  (os/mkdir dir3)
  (spit (string dir3 "/" keeper/stop-intent-file) "1000")
  (is= 1 (keeper/run dir3 [janet "-e" "(os/exit 9)"] (os/environ) :policy-override fast)))

(deftest another-keeper-owning-the-dir-restarts-nothing
  (def dir (string tmp "/owned"))
  (os/mkdir dir)
  (def prog (string "(spit \"" dir "/" keeper/owner-file "\" \"other\") (os/exit 7)"))
  (is= 0 (keeper/run dir [janet "-e" prog] (os/environ) :policy-override fast))
  (is (not (os/stat (string dir "/" keeper/death-log)))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
