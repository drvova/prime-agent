# /update (pa-tui `session_ui/commands.rs`, `share.rs`): install the latest
# Prime Agent build from the window. A confirm says what it touches; once
# confirmed the run loop runs `prime-agent update` as a child (its output
# captured, PRIME_AGENT_INTERACTIVE_SELF_UPDATE=1) off the paint path, and
# its outcome lands as a row: "updated to <version> — restart prime-agent to
# run it", the up-to-date answer, or the update's own error. The update
# restarts the daemon as an update's restart (src/cli/self_update.janet),
# which the window waits for and reattaches to (src/tui/reconnect.janet).
# One update at a time.

(import ./commands :as commands)
(import ./screens :as screens)
(import ./keybindings :as kb)
(import ./width :as width)
(import ../cli/self_update :as self-update)

(def confirm-title "Update Prime Agent")
(def confirm-text
  (string "Update installs the latest Prime Agent build;\nyour sessions and configuration (~/.prime/agent) are never touched.\n\n"
          "The update runs in the background — restart prime-agent after it\nfinishes to run the new build."))

(commands/define "update"
                 {:usage "/update" :doc "install the latest Prime Agent build"
                  :to (fn [args _]
                        (if (empty? args)
                          {:local (fn [app]
                                    (if (app :update-running)
                                      (screens/notice app "An update is already running; its outcome lands here when it finishes." :warning)
                                      (screens/open app "update")))}
                          {:error "Usage: /update"}))})

(screens/register "update"
  (fn [app _]
    @{:render
      (fn update-render [self app w h]
        (def out @[@[[confirm-title :accent-bold]]])
        (each l (string/split "\n" confirm-text) (array/push out @[[(width/truncate l w) :text]]))
        (array/push out (screens/footer app w ["y update" "n cancel"]))
        (if (> (length out) h) (array/slice out 0 h) out))
      :key
      (fn update-key [self app k]
        (def km (app :keymap))
        (cond
          (or (= k "y") (kb/bound? km "tui.select.confirm" k))
          (do (put app :update-running true)
            (screens/notice app "Updating — downloading and installing the latest build…")
            (screens/effect app :self-update)
            :close)
          (or (= k "n") (kb/bound? km "tui.select.cancel" k)) :close
          nil))}))

(defn run
  ```Run the update `command` (argv) with launch environment `env`: its
  [exit-code stdout stderr], the child's output captured so nothing reaches
  the frame.```
  [command env]
  (with [null (os/open "/dev/null" :r)]
    (with [p (os/spawn command :pe (merge env {self-update/interactive-env "1" :in null :out :pipe :err :pipe}))
           os/proc-close]
      (def [out err] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
      [(os/proc-wait p) (string (or out "")) (string (or err ""))])))

(defn outcome
  ```The row an update's [code out err] lands as: [text role]. Exit 0 names
  the build installed, 75 (nothing to install) says so, anything else is
  the update's error.```
  [[code out err]]
  (def version (get (peg/match ~(thru (* (+ "Updated to " "Installed ") (<- (some (if-not :s 1))))) out) 0))
  (case code
    0 [(string "updated to " (or version "the latest build") " — restart prime-agent to run it") :text]
    75 [(string/trim (first (string/split "\n" out))) :text]
    [(string/trim (string out err)) :error]))
