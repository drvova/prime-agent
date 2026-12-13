# The user's `!` commands on the daemon (pa_core::user_bash, the runtime
# daemon's `session.bash` and `session.abort_bash`): one command at a time per
# session, run on a shell process (never the built-in shell: the user's `!`
# commands always run on one) in the session's working directory and
# environment.
#
#   session.bash {id command excludeFromContext?}  answers {:started true}
#     at once; the run goes out on the session's stream as `bash_start
#     {command excluded}`, its output as it is read as `bash_output {chunk}`
#     (up to max-streamed), then `bash_end {command exitCode output cancelled
#     truncated excluded}`. Its `bashExecution` row is saved in the
#     transcript and joins the model's context (`!!`, excludeFromContext,
#     keeps it out); while a turn runs, the output is steered into it.
#     A `transient` run (a `!` typed in the `/btw` pane, pa-tui's side bash)
#     saves no row, joins no context and steers nothing: its events carry
#     `transient`. Any run's events echo the client's `runId` when given.
#   session.abort_bash {id}  {:aborted}: kills the running command's group;
#     its bash_end carries what it printed before.
#
# Stopping the session kills its running command (`stop-session`), and its
# row is not saved. A command that fails to run (not an abort) ends with
# exitCode null and the error as its output.

(import ../shell :as shell)
(import ../session :as session)
(import ../transcript :as transcript)
(import ../kernel/orphan_journal :as orphans)
(import ../types :as types)
(import ./runtime :as runtime)
(import ./lanes :as lanes)
(import ./entries :as entries)

(def max-output "Bytes of a command's output kept in its row." (* 64 1024))
(def max-streamed
  ```Bytes of a running command's output streamed as `bash_output`; past
  them the card waits for `bash_end`, which carries the output's tail.```
  (* 1024 1024))

(defn- entry-of [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (or (entries/live rt id) (errorf "no open session %s" id)))

(def methods
  "The user bash methods."
  @{"session.bash"
    (fn [rt conn p]
      (def command (string/trim (or (p :command) "")))
      (when (empty? command) (error "a command cannot be empty"))
      (def entry (entry-of rt p))
      (def transient (truthy? (p :transient)))
      (def excluded (or transient (truthy? (p :excludeFromContext))))
      # A run's events carry the client's `runId` when it gave one, and a
      # transient run's say so, for the pane that shows it (bash_identity).
      (def tag {:transient (if transient true) :runId (p :runId)})
      (when (entry :stopping) (errorf "Active session %s is closing" (entry :id)))
      (when (entry :user-bash) (error "A bash command is already running in this session"))
      (def id (entry :id))
      (def publish |(runtime/publish-stream rt id (merge $ tag)))
      (def run @{:command command})
      (var streamed 0)
      (def live @"")
      (put entry :user-bash run)
      (publish {:type "bash_start" :command command :excluded excluded})
      # A fiber not yet started is never cancelled (the error would end it
      # before its first form): it sees :aborted as it starts.
      (put run :abort (fn []
                        (put run :aborted true)
                        (unless (= :new (fiber/status (run :fiber))) (ev/cancel (run :fiber) "aborted"))))
      (put run :fiber
           (ev/go (fn []
                    # An abort before the fiber first ran is seen here.
                    (def [ok r] (if (run :aborted)
                                  [false "aborted"]
                                  (protect (shell/run ((entry :session) :scope) command
                                                      :journal (orphans/journal-path (rt :dir) id)
                                                      :on-output (fn [chunk]
                                                                   # A cancelled command keeps what it printed.
                                                                   (buffer/push live chunk)
                                                                   (when (> (length live) max-output)
                                                                     (buffer/blit live live 0 (- (length live) max-output))
                                                                     (buffer/popn live (- (length live) max-output)))
                                                                   (when (<= (+= streamed (length chunk)) max-streamed)
                                                                     (publish {:type "bash_output" :chunk chunk})))))))
                    (put entry :user-bash nil)
                    # Only an abort cancels a command; any other failure is the
                    # command's error, logged and shown as its output.
                    (def cancelled (truthy? (run :aborted)))
                    (def failed (and (not ok) (not cancelled)))
                    (when failed
                      (types/scope-log ((entry :session) :scope) :error "user bash command failed"
                                       {:command command :error (string r)}))
                    (def full (cond ok (string (r :stdout) (r :stderr)) failed (string "error: " r) (string live)))
                    (def truncated (or (> (length full) max-output) (and ok (pos? (r :truncated)))))
                    (def output (if (> (length full) max-output) (string/slice full (- (length full) max-output)) full))
                    (def exit-code (if ok (r :exit) nil))
                    # A stopped session's lifetime has ended: nothing of it writes.
                    (unless (or (entry :stopping) transient)
                      (def s (entry :session))
                      (def store (rt :store))
                      (if (and (not excluded) (get-in entry [:lane :running]))
                        # A running turn reads it as a steer.
                        (lanes/submit (entry :lane) "steer" (transcript/bash-context-text command output))
                        (do
                          (session/save-new-messages store s)
                          (def eid (transcript/new-entry-id (s :entry-ids)))
                          (def ms (transcript/now-ms))
                          (session/append-line store id
                                               (transcript/line {:type "message" :id eid :parentId (or (s :leaf) :null)
                                                                 :timestamp (transcript/iso-time ms)
                                                                 :message {:role "bashExecution" :command command :output output
                                                                           :exitCode exit-code :cancelled cancelled
                                                                           :truncated truncated :excludeFromContext excluded
                                                                           :timestamp ms}}))
                          (put (s :entry-ids) eid true)
                          (put s :leaf eid)
                          (unless excluded
                            (array/push (s :messages) {:role :user :text (transcript/bash-context-text command output)
                                                       :entry-id eid :bash true})
                            (put s :saved (length (s :messages)))))))
                    (publish {:type "bash_end" :command command :exitCode exit-code :output output
                              :cancelled cancelled :truncated truncated :excluded excluded}))
                  nil (ev/chan 1)))
      {:started true})
    "session.abort_bash"
    (fn [rt conn p]
      (def run ((entry-of rt p) :user-bash))
      {:aborted (if (and run (not (run :aborted))) (do ((run :abort)) true) false)})})
