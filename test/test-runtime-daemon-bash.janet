# runtime_daemon_e2e's bash.rs against the Janet daemon: the user's `!`
# command streams on its session and its `bashExecution` row joins the
# transcript; an abort and a session's stop each kill the running command.
(use ./harness)
(use ./daemon_bed)

(defn bash-events
  "The `bash_*` events client `c` gets up to the first `bash_end`."
  [c]
  (map |(table/to-struct (put (merge ($ :data)) :sequence nil))
       (filter |(string/has-prefix? "bash_" (or (stream-type $) "")) (frames-until c |(= "bash_end" (stream-type $))))))

(defn session-in [call work]
  (def {:id sid} (call "session.create" {:cwd work :model "faux" :script []}))
  (call "subscribe" {:topic (string "agent/" sid "/stream")})
  sid)

(deftest a-bash-command-streams-on-its-session-and-joins-the-transcript
  (with-daemon [c call dir "bash"]
    (def sid (session-in call (fresh-dir "bash-work")))
    (is= {:started true} (call "session.bash" {:id sid :command "echo hi; exit 3"}))
    (is= @[{:type "bash_start" :command "echo hi; exit 3" :excluded false}
           {:type "bash_output" :chunk "hi\n"}
           {:type "bash_end" :command "echo hi; exit 3" :exitCode 3 :output "hi\n" :cancelled false
            :truncated false :excluded false}]
         (bash-events c))
    (def row (get-in (find |(= "bashExecution" (get-in $ [:message :role])) ((call "transcript.page" {:id sid :limit 500}) :messages))
                     [:message]))
    (is= {:role "bashExecution" :command "echo hi; exit 3" :output "hi\n" :exitCode 3 :cancelled false
          :truncated false :excludeFromContext false}
         (table/to-struct (put (merge row) :timestamp nil)))))

(deftest abort-and-stop-kill-the-running-bash-command
  (with-daemon [c call dir "bash-kill"]
    (def work (fresh-dir "bash-kill-work"))
    (def sid (session-in call work))
    (def sleep {:id sid :command "touch started; /bin/sleep 600; touch finished"})
    (call "session.bash" sleep)
    (wait-for |(os/stat (string work "/started")) "the command to start")
    (is= {:aborted true} (call "session.abort_bash" {:id sid}))
    (def ended (last (bash-events c)))
    (is= [true nil] [(ended :cancelled) (ended :exitCode)])
    (os/rm (string work "/started"))
    (call "session.bash" sleep)
    (wait-for |(os/stat (string work "/started")) "the second command to start")
    (call "session.stop" {:id sid})
    (is= true ((last (bash-events c)) :cancelled))
    (is (not (os/stat (string work "/finished"))))))

(remove-root)
(report)
