# The launch flags that pick where a run's sessions and daemon are:
# --session-dir, --daemon-socket, and --no-session in the TUI (its own
# runtime over a scratch store, driven through src/runtime/local_client.janet).
(import ./harness :prefix "")
(import ../src/std/json :as json)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/daemon :as daemon)
(import ../src/runtime/local_client :as local-client)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cli-launch-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))

(defn run-cli
  "Run bin/prime-agent with `args` and the agent dir `dir`: {:code :out :err}."
  [args dir]
  (def p (os/spawn [(or (dyn *executable*) "janet") bin ;args] :pe
                   (merge (os/environ) {"PRIME_AGENT_DIR" dir "HOME" tmp} {:out :pipe :err :pipe :in :pipe})))
  (:close (p :in))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

(deftest a-session-dir-addresses-new-sessions-and-scopes-continue
  (def dir (string tmp "/sd"))
  (def script (string tmp "/sd-script.json"))
  (spit script (json/encode [{:text "ok"}]))
  (def sessions-a (string tmp "/sessions-a"))
  (def base ["-p" "--model" "faux" "--script" script "--cwd" tmp])
  (is= {:code 0 :out "ok\n" :err ""} (run-cli [;base "--session-dir" sessions-a "one"] dir))
  # -c continues only a session addressed under the same directory.
  (is= {:code 0 :out "ok\n" :err ""} (run-cli [;base "--session-dir" (string tmp "/sessions-b") "-c" "two"] dir))
  (is= {:code 0 :out "ok\n" :err ""} (run-cli [;base "--session-dir" sessions-a "-c" "three"] dir))
  (def st (log/open (string dir "/agent.wal")))
  (def rows (sort (map |[(string/slice ($ :locator) 0 (length sessions-a))
                         (length (filter |(= "user" (get-in $ [:message :role])) (session/transcript-rows st ($ :id))))]
                       (session/list-sessions st))))
  (log/close st)
  # The continued session holds its two prompts (the kernel-reset notice
  # between them is a harness row, not a user message).
  (is= @[[sessions-a 2] [(string tmp "/sessions-b") 1]] rows))

(deftest a-daemon-socket-names-the-endpoint-files
  (def dir (string tmp "/ds"))
  # The endpoint's directory does not exist yet (install-rust.sh's launcher
  # names ${TMPDIR}/prime-agent-rust-<uid>/daemon.sock): the daemon makes it,
  # its owner's only.
  (def endpoint (string tmp "/elsewhere/agent"))
  (def d (daemon/start dir :port 0 :endpoint endpoint))
  (defer ((d :stop))
    (is= [true true false "rwx------"]
         [(truthy? (os/stat (string endpoint ".port"))) (truthy? (os/stat (string endpoint ".token")))
          (truthy? (os/stat (string dir "/daemon.port"))) (os/stat (string tmp "/elsewhere") :permissions)])
    (def c (daemon/connect dir endpoint))
    (is= "prime-agent" (get-in c [:welcome :daemon]))
    ((c :close))
    # Every daemon command reaches it there: the global flag, or its own --socket.
    (def none "{\n  \"sessions\": []\n}\n")
    (is= [0 none 0 none (string endpoint ".port") false]
         (let [l (run-cli ["--daemon-socket" endpoint "list" "--json"] dir)
               s (run-cli ["sessions" "--json" "--socket" endpoint] dir)
               st (json/decode ((run-cli ["status" "--json" "--daemon-socket" endpoint] dir) :out))]
           [(l :code) (l :out) (s :code) (s :out) (get-in st [0 :socketPath]) (get-in st [0 :isDefault])]))
    # The store's commands reach it there too, rather than taking its lease.
    (is= {:code 0 :out (string "Exported 0 session file(s) to " tmp "/ds-export (0 already there, 0 failed).\n") :err ""}
         (run-cli ["export-jsonl" "--all" "--out" (string tmp "/ds-export") "--daemon-socket" endpoint] dir))
    (is= 1 ((run-cli ["list"] dir) :code)))
  (is= [nil nil] [(os/stat (string endpoint ".port")) (os/stat (string endpoint ".token"))]))

(deftest a-local-client-serves-the-daemon-methods-in-process
  (def dir (string tmp "/ns"))
  (os/mkdir dir)
  (def rt (runtime/make-runtime dir :store-path (string tmp "/ns-scratch.wal") :kept-nowhere true))
  (defer (runtime/shutdown rt)
    (def c (local-client/connect rt))
    (def id ((c :call) "session.create" {:cwd tmp :model "faux" :script [{:text "hello back"}]}))
    ((c :call) "subscribe" {:topic (string "agent/" (id :id) "/stream")})
    ((c :call) "session.prompt" {:id (id :id) :text "hi"})
    # The run's end comes through the client's events as the wire's JSON.
    (var ended nil)
    (while (not ended)
      (def e (ev/take (c :events)))
      (when (= "agent_end" (get-in e [:data :type])) (set ended (e :data))))
    (is= "hello back" (get-in (last (ended :messages)) [:content 0 :text]))
    ((c :close)))
  # Nothing of the run is in the agent dir: no store, no workspace
  # checkpoint, no session lease.
  (is= [nil nil nil] [(os/stat (string dir "/agent.wal")) (os/stat (string dir "/checkpoints"))
                      (os/stat (string dir "/session-leases"))]))

(os/execute ["rm" "-rf" tmp] :p)
(report)
