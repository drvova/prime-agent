(use ./harness)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cli-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))

(defn run-cli
  ```Run the build with `args`; its stdin is `stdin` (none by default), then
  closed: never the runner's own, which a pipe left open would make the
  print run wait out its idle window and say so on stderr.```
  [args env &opt stdin]
  (def p (os/spawn [(or (dyn *executable*) "janet") bin ;args] :pe (merge (os/environ) env {:out :pipe :err :pipe :in :pipe})))
  (when stdin (:write (p :in) stdin))
  (:close (p :in))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

(def script (string tmp "/script.json"))
(spit script (json/encode [{:code "(+ 40 2)"} {:text "answer 42"}]))

(deftest print-mode-runs-a-turn
  (def r (run-cli ["-p" "--model" "faux" "--script" script "what?"] {"PRIME_AGENT_DIR" (string tmp "/p")}))
  # stderr is in the comparison so a failure shows why.
  (is= {:code 0 :out "answer 42\n" :err ""} r))

(deftest rpc-mode-answers-lines
  (def dir (string tmp "/r"))
  (def r (run-cli ["--mode" "rpc"] {"PRIME_AGENT_DIR" dir}
                  (string (json/encode {:id 1 :method "sessions.list" :params {}}) "\n")))
  (is= 0 (r :code))
  (is= {:id 1 :result []} (json/decode (first (string/split "\n" (r :out))))))

(deftest daemon-starts-reports-and-shuts-down
  (def dir (string tmp "/d"))
  (os/mkdir dir)
  (def env (merge (os/environ) {"PRIME_AGENT_DIR" dir}))
  (def d (os/spawn [(or (dyn *executable*) "janet") bin "--mode" "daemon"] :pe (merge env {:out :pipe :err :pipe})))
  (var up false)
  (for _ 0 200 (when (os/stat (string dir "/daemon.port")) (set up true) (break)) (ev/sleep 0.05))
  (is up)
  (def s (run-cli ["status"] {"PRIME_AGENT_DIR" dir}))
  (is= 0 (s :code))
  (is (string/find "current" (s :out)))
  (is= 0 ((run-cli ["shutdown" "--force"] {"PRIME_AGENT_DIR" dir}) :code))
  (is= 0 (os/proc-wait d))
  (is= "No background services found.\n" ((run-cli ["status"] {"PRIME_AGENT_DIR" dir}) :out)))

(report)
