# A stand-in for an earlier product's daemon (the TypeScript daemon, or the
# Rust build's) on a unix socket, for the installer's and the update's
# handoff tests: it greets every connection with a `daemon_hello`, answers
# protocol-7 command envelopes (`list`, `prepare_update_restart`,
# `shutdown`) and records each one. Its supervisor is a child process of the
# test's own that exits once the daemon stops, so a caller waiting for the
# predecessor to exit sees it go; nothing is signalled.

(import ../src/std/json :as json)
(import ../src/std/natives :as natives)

(def- unix-listen (get-in (native (string (natives/native-dir) "/fs.so")) ['unix-listen :value]))

(defn serve
  ```Serve socket `path` (its directory is made) as a daemon whose hello
  carries `schema`. Options: :build (the runtime build id), :sessions (what
  `list` answers), :manifest (what `prepare_update_restart` answers; nil
  refuses it), :stops (false: a shutdown is answered but the daemon keeps
  serving), :anonymous (true: the hello names no supervisor pid), :silent
  (true: it greets no connection), :lose-reply (a path: the manifest is
  written there, as the old daemon commits it, and the prepare's connection
  closed unanswered). Returns @{:requests [command ...] :pid n
  :close f}; :close stops it if it still serves and waits for its
  supervisor.```
  [path schema &named build sessions manifest stops anonymous silent lose-reply]
  (def dir (string/slice path 0 (last (string/find-all "/" path))))
  (os/execute ["mkdir" "-p" dir] :p)
  (def supervisor (os/spawn ["sh" "-c" "read x"] :p {:in :pipe}))
  (def server (unix-listen path))
  (def d @{:requests @[] :pid (supervisor :pid)})
  (var serving true)
  (defn stop []
    (when serving
      (set serving false)
      (:close server)
      (os/rm path)
      (:close (supervisor :in))))
  (defn reply [conn id body] (ev/write conn (string (json/encode (merge {:type "response" :id id} body)) "\n")))
  (ev/go (fn []
           (net/accept-loop
             server
             (fn [conn]
               (defer (:close conn)
                 (unless silent
                   (ev/write conn (string (json/encode {:type "daemon_hello" :schemaId schema
                                                        :runtime (if build {:buildId build} {})
                                                        :supervisorPid (unless anonymous (supervisor :pid))
                                                        :supervisorProcessStartId "fake-start"
                                                        :supervisorGeneration "fake-generation"
                                                        :appVersion "0.9.8"
                                                        :protocol {:name "prime-agent.daemon" :version 7}})
                                          "\n")))
                 (def buf @"")
                 (var lost false)
                 (while (def chunk (unless lost (ev/read conn 4096)))
                   (buffer/push buf chunk)
                   (while (def i (string/find "\n" buf))
                     (def m (json/decode (string/slice buf 0 i) :string))
                     (def rest (buffer/slice buf (inc i)))
                     (buffer/clear buf)
                     (buffer/push buf rest)
                     (def c (m "command"))
                     (array/push (d :requests) c)
                     (case (c "type")
                       "list" (reply conn (m "id") {:success true :data {:sessions (or sessions [])}})
                       "prepare_update_restart"
                       (cond
                         lose-reply (do (os/execute ["mkdir" "-p" (string/slice lose-reply 0 (last (string/find-all "/" lose-reply)))] :p)
                                      (spit lose-reply (string (json/encode manifest) "\n"))
                                      (set lost true)
                                      (:close conn))
                         manifest
                         (reply conn (m "id") {:success true :data manifest})
                         (reply conn (m "id") {:success false :error "preparation refused"}))
                       "shutdown" (do (reply conn (m "id") {:success true :data {:stopping true}})
                                    (unless (= stops false) (stop)))
                       (reply conn (m "id") {:success false :error "unknown command"}))))))))
         nil (ev/chan 1))
  (put d :close (fn [] (stop) (os/proc-wait supervisor)))
  d)
