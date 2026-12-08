(use ./harness)
(import ../src/kernel/worker :as w)
(import ../src/kernel/persistent_shells :as persistent)
(import ../src/kernel/processes :as processes)
(import ../src/types :as types)
(import ../src/agent :as agent)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-pshells-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def home (string tmp "/persistent-shells"))

(defn open []
  (w/open-kernel {:scope (types/make-scope :cwd tmp :session-id "ps1" :env {"PATH" "/usr/bin:/bin"})
                  :tool-modules agent/default-tool-modules :persistent-home home}))

(defn value [k code]
  (def r (w/kernel-eval k code :timeout 30))
  (if (= (r :status) :ok) (parse (r :value)) (error (r :error))))

(defn wait-until [what f]
  (ev/with-deadline 10 (while (not (f)) (ev/sleep 0.02)))
  (is (f) what))

(deftest a-persistent-shell-outlives-its-kernel-and-is-killed-on-request
  (def k (open))
  (def started (value k `(bash "echo hi; exec sleep 600" :persistent true)`))
  (def id (started :id))
  (wait-until "the shell printed" |(= "hi" (value k (string/format "(shell-tail %j)" id))))
  (is= @["running"] (map |($ :status) (value k "(shell-list)")))
  (w/close-kernel k)
  (is (processes/running? (started :pid)) "the shell outlived its kernel")
  (def k2 (open))
  (is= @[[id "running"]] (map |[($ :id) ($ :status)] (value k2 "(shell-list)")))
  (is= "finished" ((value k2 (string/format "(shell-kill %j)" id)) :status))
  (wait-until "the shell ended" |(not (processes/running? (started :pid))))
  (is= @[] (value k2 "(shell-list)"))
  (w/close-kernel k2))

(deftest a-shell-records-its-exit-whatever-its-command-did
  (def k (open))
  (def id ((value k `(bash "echo done; set -e; false; echo never" :persistent true)`) :id))
  (wait-until "the shell finished" |(= "finished" (get-in (value k "(shell-list)") [0 :status])))
  (is= {:status "finished" :exit 1} (let [r (first (value k "(shell-list)"))] {:status (r :status) :exit (r :exit)}))
  (is= "done" (value k (string/format "(shell-tail %j)" id)))
  (value k (string/format "(shell-kill %j)" id))
  (w/close-kernel k))

(deftest a-recycled-pid-is-never-signalled
  (def sleeper (os/spawn ["/usr/bin/setsid" "/bin/sleep" "600"] :p))
  (spit (string home "/shell-recycled.json")
        (json/encode {:id "shell-recycled" :pid (sleeper :pid) :startId "proc:1" :command "sleep 600"
                      :startedAt "2026-01-01T00:00:00Z" :sessionId "ps1"}))
  (spit (string home "/shell-recycled.out") "")
  (is= @["unverified"] (map |($ :status) (persistent/rows home "ps1")))
  (throws (persistent/kill home "shell-recycled") "cannot verify persistent shell group ownership")
  (is (processes/running? (sleeper :pid)))
  (os/proc-kill sleeper true)
  (persistent/forget home "shell-recycled"))

(deftest a-session-without-a-home-keeps-no-persistent-shells
  (def k (w/open-kernel {:scope (types/make-scope :cwd tmp) :tool-modules agent/default-tool-modules}))
  (is (string/find "this session keeps no persistent shells"
                   ((w/kernel-eval k `(bash "sleep 1" :persistent true)`) :error)))
  (w/close-kernel k))

(os/execute ["rm" "-rf" tmp] :p)
(report)
