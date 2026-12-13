# Starting a new session from the window (pa-tui `start_new_session`,
# `new_session_command.rs`): `/new [--name <name>] [[--] <prompt>]`, its
# no-argument alias `/clear`, the `app.session.new` key (unbound by
# default) and the agents view's Ctrl+N all create a session in this
# window's folder on its model (the client names its id, so a retry opens
# the same one) and follow it. `/new` then clears the prompt history, says
# `started session <id>`, names the session and sends its prompt once
# attached.

(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.session.new" [] "Start a new session")

(defn- separator
  # Spaces and tabs, then at most one newline, consumed from `value`: the
  # rest, or the error `message` when nothing was.
  [value message]
  (def t (string/triml value " \t"))
  (def off (- (length value) (length t)))
  (def off (cond (string/has-prefix? "\r\n" t) (+ off 2)
                 (or (string/has-prefix? "\n" t) (string/has-prefix? "\r" t)) (+ off 1)
                 off))
  (when (zero? off) (error message))
  (string/slice value off))

(defn- token? [value token]
  (and (string/has-prefix? token value)
       (let [rest (string/slice value (length token))]
         (or (empty? rest) (index-of (rest 0) (string/bytes " \t\r\n"))))))

(defn- first-word [value] (first (string/split " " (first (string/split "\n" value)))))

(defn- prompt-after-dashes [value]
  (def p (separator value "Missing prompt after /new \"--\""))
  (when (empty? (string/trim p)) (error "Missing prompt after /new \"--\""))
  p)

(defn parse
  ```The text after `/new` as typed: {:name :prompt} (either may be nil), or
  an error raised with pa-tui's words.```
  [raw]
  (if (empty? raw) {}
    (let [args (separator raw "Expected whitespace after /new")]
      (cond
        (not (string/has-prefix? "-" args)) {:prompt args}
        (token? args "--") {:prompt (prompt-after-dashes (string/slice args 2))}
        (not (token? args "--name")) (errorf "Unknown /new option: %s" (first-word args))
        (let [rest (separator (string/slice args 6) "Missing value for /new option \"--name\"")]
          (when (token? rest "--name") (error "Duplicate /new option: \"--name\""))
          (when (or (empty? rest) (string/has-prefix? "-" rest)) (error "Missing value for /new option \"--name\""))
          # A quoted name keeps its spaces; else the first word.
          (def [name after]
            (if (index-of (rest 0) (string/bytes "\"'"))
              (if-let [close (string/find (string/from-bytes (rest 0)) rest 1)]
                [(string/slice rest 1 close) (string/slice rest (inc close))]
                (error "Unterminated quote in /new --name"))
              (let [end (or (find-index |(index-of $ (string/bytes " \t\r\n")) rest) (length rest))]
                [(string/slice rest 0 end) (string/slice rest end)])))
          (when (empty? (string/trim name)) (error "/new option \"--name\" cannot be empty"))
          (if (empty? after) {:name name}
            (let [rest (separator after "Expected \"--\" before the /new prompt")]
              (cond
                (token? rest "--name") (error "Duplicate /new option: \"--name\"")
                (token? rest "--") {:name name :prompt (prompt-after-dashes (string/slice rest 2))}
                (string/has-prefix? "-" rest) (errorf "Unknown /new option: %s" (first-word rest))
                (error "Expected \"--\" before the /new prompt")))))))))

(defn create
  ```Create a session in this window's folder on its model, under agent
  `parent` (nil: a root), on the account the model picker chose for new
  sessions; `(done app ok answer)` gets the answer after the `new`
  feature's counters are bumped.```
  [app parent done]
  (screens/count-use app :feature_new_initiated_count)
  (screens/call app "session.create"
                {:id (string "session_" (string/join (map |(string/format "%02x" $) (os/cryptorand 8))))
                 :cwd (get-in app [:info :cwd]) :model (get-in app [:status :model])
                 :env (get-in app [:info :env] {})
                 :parent parent
                 :credential (app :new-session-credential)
                 # The profile /profile picked, else the launch's (src/tui/profile_command.janet).
                 :launch (when-let [p (if (has-key? app :profile) (app :profile) (get-in app [:info :launch :profile]))]
                           {:profile p})}
                (fn [app ok r]
                  (screens/count-use app (if ok :feature_new_completed_count :feature_new_failed_count))
                  (done app ok r))))

(defn start
  ```The `/new` flow: create a root session and follow it; the prompt
  history starts over, the session is named `name` and `prompt` is sent once
  it is attached.```
  [app &opt name prompt]
  (create app nil
          (fn [app ok r]
            (if-not ok
              (screens/notice app (string "error: " r) :error)
              (let [ed (app :editor)]
                (screens/switch-to app (r :id))
                (array/clear (ed :history))
                (put ed :hindex nil)
                (editor/clear ed)
                (screens/notice app (string "started session " (r :id)))
                (when name
                  (screens/call app "session.rename" {:id (r :id) :name name}
                                (fn [app ok r] (unless ok (screens/notice app (string "the session was not named: " r) :warning)))))
                (when prompt (array/push (app :pending) prompt)))))))

(commands/define "new" {:usage "/new [--name <name>] [[--] <prompt>]" :doc "start a new session in this folder"
                        :raw true
                        :to (fn [_ raw]
                              (def [ok r] (protect (parse raw)))
                              (if ok {:local |(start $ (r :name) (r :prompt))} {:error r}))})
(commands/define "clear" {:usage "/clear" :doc "start a new session (as /new)"
                          :to (fn [args _] (if (empty? args) {:local start} {:error "Usage: /clear"}))})

(put screens/actions "app.session.new" (fn [app] (start app) true))
