# Signing in from the TUI (pa-tui `onboarding.rs`, `onboarding_flow.rs`,
# `auth_panel/`, `provider_auth.rs`): `/login [provider]` and the first-run
# flow.
#
# The login screen lists the providers a person can sign in to
# (src/provider_sign_in.janet `providers`, read off the paint path as the
# screen opens): OAuth sign-ins first, then the API-key providers, a
# signed-in one marked ✓; typing filters. Enter on an OAuth provider starts
# its sign-in on a fiber of the run loop (src/tui.janet's [:sign-in]
# effect): the authorization URL (or the device code) and its progress
# show in the screen, and a redirect URL pasted there finishes a sign-in
# whose browser cannot reach this machine. Enter on an API-key provider asks
# for the key (typed masked) and stores it in auth.json. Esc goes back (a
# running sign-in is given up before it writes).
#
# The first run (no `onboardingShown` in the settings, and a model whose
# provider has no credential) opens the welcome first:
#
#   Welcome to Prime Agent
#   A self-improving RLM harness with persistent context, ...
#   claude-sonnet-5-5 needs a sign-in to Anthropic (Claude subscription).
#   › Sign in to Anthropic (Claude subscription)
#     Choose another provider
#     Continue without signing in
#   You can add providers anytime with /login.
#
# Any way out of it (a sign-in, or continuing) records `onboardingShown`, so
# the welcome shows once; later runs say how to sign in as a chat notice.
# Telemetry: `onboarding completed`, `agent credential added` (kinds and
# outcomes only), and the `login` feature's counters on `tui exit`.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./clipboard :as clipboard)
(import ../telemetry/session_events :as session-events)

(kb/define "app.clipboard.copyLoginUrl" ["c" "alt+c"] "Copy login URL" :login)

(def welcome-paragraphs
  "The welcome's description (pa-tui's WELCOME_DESCRIPTION_PARAGRAPHS)."
  ["A self-improving RLM harness with persistent context, recursive subagents, and direct swarm communication."
   "It learns from its history by refining its own memories, skills, prompts, and subagent specifications."])

(def providers-note "The welcome's footnote." "You can add providers anytime with /login.")

(defn- finish-onboarding
  # The welcome is over: recorded once (`onboardingShown`), and its outcome reported.
  [app outcome auth provider]
  (when-let [started (app :onboarding-started)]
    (put app :onboarding-started nil)
    (screens/effect app :sign-in :onboarded)
    (screens/effect app :track "onboarding completed"
                    {:duration_ms (math/floor (* 1000 (- (os/clock :monotonic) started))) :outcome outcome
                     :auth_category auth :provider_category (session-events/provider-category provider)})))

(defn- matching [self]
  (def q (string/ascii-lower (self :query)))
  (def all (get self :providers []))
  (if (empty? q) all (filter |(string/find q (string/ascii-lower (string ($ :name) " " ($ :id)))) all)))

(defn- start
  # Begin provider row `p`'s sign-in on screen `self`.
  [self app p]
  (screens/count-use app :feature_login_initiated_count)
  (put self :provider p)
  (put self :lines @[])
  (put self :input "")
  (if (= (p :method) :api-key)
    (put self :mode :key)
    (do (put self :mode :oauth)
      (def paste (ev/chan 4))
      (put self :paste paste)
      (put self :cancel @{:cancelled false})
      (screens/effect app :sign-in :oauth (p :id) paste (self :cancel)))))

(defn- the-screen [app] (screens/named app "login"))

(defn providers-loaded
  ```The providers list arrived (or failed to read: `ok` false, `r` the
  error): the login screen shows it, or starts the provider it was opened
  for.```
  [app ok r]
  (when-let [self (the-screen app)]
    (if (not ok)
      (do (put self :mode :error) (put self :message (string "the providers could not be read: " r)))
      (do (put self :providers r)
        (if-let [wanted (self :wanted)
                 p (find |(= ($ :id) wanted) r)]
          (start self app p)
          (do (put self :mode :list)
            (when-let [wanted (self :wanted)]
              (put self :message (string wanted " has no sign-in here; pick a provider")))))))))

(defn sign-in-note
  "A line the running sign-in shows (its URL, device code or progress)."
  [app text]
  (when-let [self (the-screen app)]
    (when (= (self :mode) :oauth) (array/push (self :lines) text))))

(defn sign-in-url
  "The running sign-in's authorization URL: the copy key copies it."
  [app url]
  (when-let [self (the-screen app)]
    (when (= (self :mode) :oauth) (put self :url url))))

(defn finished
  ```Provider `provider`'s sign-in ended with `result` (:ok, :cancelled or
  [:failed reason]) by `kind` ("oauth" or "api_key"): the screen closes on
  success, else says why; the chat and the counters hear of it.```
  [app provider kind result]
  (def surface (if (app :onboarding-started) "onboarding" "login"))
  (match result
    :ok (do (screens/count-use app :feature_login_completed_count)
          (screens/close-named app "login")
          (screens/notice app (string "Signed in to " provider ". Send your prompt to use it."))
          (finish-onboarding app "success" kind provider))
    :cancelled (screens/count-use app :feature_login_canceled_count)
    [:failed reason] (do (screens/count-use app :feature_login_failed_count)
                       (when-let [self (the-screen app)]
                         (put self :mode :list)
                         (put self :message (string "✖ " provider ": " reason)))))
  (screens/effect app :track "agent credential added"
                  {:kind kind :slot "default" :surface surface
                   :outcome (match result :ok "saved" :cancelled "cancelled" _ "failed")}))

(screens/register "login"
  (fn [app arg]
    (screens/effect app :sign-in :providers)
    @{:mode :loading :query "" :selected 0 :wanted (get arg :provider) :providers nil :lines @[] :input ""
      :render
      (fn login-render [self app w h]
        (def p (self :provider))
        (def out @[@[["Log in" :accent-bold]
                     ;(case (self :mode)
                        :list (if (empty? (self :query)) [["  type to filter" :dim]] [["  " nil] [(self :query) :text]])
                        :key [[(string "  " (p :name)) :text]]
                        :oauth [[(string "  " (p :name)) :text]]
                        [])]])
        (case (self :mode)
          :loading (array/push out @[["  loading the providers…" :dim]])
          :error (array/push out @[[(string "  " (self :message)) :error]])
          :list
          (let [shown (matching self)
                sel (min (self :selected) (max 0 (dec (length shown))))
                room (max 1 (- h 3))
                first-row (screens/window-start (length shown) sel room)
                name-w (min (div w 2) (max 0 ;(map |(width/str-width ($ :name)) shown)))]
            (for i first-row (min (length shown) (+ first-row room))
              (def row (shown i))
              (def on (= i sel))
              (array/push out (width/truncate-line
                                @[[(if on "› " "  ") :accent] [(row :name) (if on :accent-bold :text)]
                                  [(string/repeat " " (- name-w (width/str-width (row :name)))) nil]
                                  [(if (row :connected) "  ✓ signed in" (if (= (row :method) :oauth) "  sign in" "  API key"))
                                   (if (row :connected) :success :dim)]]
                                w)))
            (when (empty? shown) (array/push out @[["  no provider matches" :dim]])))
          :key (array/push out @[["  Enter API key: " :accent] [(string/repeat "•" (length (self :input))) :text] ["▏" :accent]])
          :oauth (do (each line (self :lines)
                       (each row (width/wrap-line [[(width/clean line) :text]] (- w 2)) (array/push out @[["  " nil] ;row])))
                   (array/push out @[["  Paste the redirect URL here if the browser cannot reach this machine: " :dim]
                                     [(self :input) :text] ["▏" :accent]])))
        (array/push out (if-let [m (and (= (self :mode) :list) (self :message))]
                          @[[m :warning]]
                          (screens/footer app w (case (self :mode)
                                                  :list [["move" "tui.select.up"] ["sign in" "tui.select.confirm"] ["close" "tui.select.cancel"]]
                                                  :key [["save" "tui.select.confirm"] ["back" "tui.select.cancel"]]
                                                  :oauth [["send the pasted URL" "tui.select.confirm"]
                                                          # The paste field takes typed characters: the hint names a copy key that is not one.
                                                          ;(if-let [_ (self :url)
                                                                    k (find |(> (length $) 1) (get-in app [:keymap :by-action "app.clipboard.copyLoginUrl"] []))]
                                                             [(string (kb/key-label k) " copy the URL")] [])
                                                          ["give up" "tui.select.cancel"]]
                                                  [["close" "tui.select.cancel"]]))))
        out)
      :key
      (fn login-key [self app k]
        (def km (app :keymap))
        (def typed? (and (string? k) (= 1 (length (width/graphemes k)))))
        (case (self :mode)
          :list
          (let [shown (matching self)]
            (put self :message nil)
            (cond
              (kb/bound? km "tui.select.cancel" k)
              (if (empty? (self :query)) :close (do (put self :query "") (put self :selected 0)))
              (kb/bound? km "tui.select.confirm" k) (when-let [p (get shown (self :selected))] (start self app p))
              (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
              (kb/bound? km "tui.select.down" k) (put self :selected (min (max 0 (dec (length shown))) (inc (self :selected))))
              (= k "backspace") (do (put self :query (string/slice (self :query) 0 (max 0 (dec (length (self :query))))))
                                  (put self :selected 0))
              typed? (do (put self :query (string (self :query) k)) (put self :selected 0))
              nil))
          :key
          (cond
            (kb/bound? km "tui.select.cancel" k) (do (put self :mode :list) (put self :input ""))
            (kb/bound? km "tui.select.confirm" k)
            (unless (empty? (string/trim (self :input)))
              (screens/effect app :sign-in :api-key (get-in self [:provider :id]) (self :input))
              (put self :input ""))
            (= k "backspace") (put self :input (string/slice (self :input) 0 (max 0 (dec (length (self :input))))))
            typed? (put self :input (string (self :input) k))
            (and (dictionary? k) (k :paste)) (put self :input (string (self :input) (string/trim (k :paste))))
            nil)
          :oauth
          (cond
            # The copy key copies the URL shown; a character key types into
            # the paste field instead (pa-tui: only a non-text key copies there).
            (and (self :url) (not typed?) (kb/bound? km "app.clipboard.copyLoginUrl" k))
            (clipboard/copy app (self :url))
            (kb/bound? km "tui.select.cancel" k)
            (do (put (self :cancel) :cancelled true)
              (ev/chan-close (self :paste))
              (put self :mode :list))
            (kb/bound? km "tui.select.confirm" k)
            (unless (empty? (string/trim (self :input)))
              (ev/give (self :paste) (string/trim (self :input)))
              (put self :input ""))
            (= k "backspace") (put self :input (string/slice (self :input) 0 (max 0 (dec (length (self :input))))))
            typed? (put self :input (string (self :input) k))
            (and (dictionary? k) (k :paste)) (put self :input (string (self :input) (string/trim (k :paste))))
            nil)
          (when (kb/bound? km "tui.select.cancel" k) :close)))}))

(screens/register "onboarding"
  (fn [app arg]
    (put app :onboarding-started (os/clock :monotonic))
    @{:selected 0
      :choices [;(if (arg :provider) [[(string "Sign in to " (get arg :name (arg :provider))) :provider]] [])
                ["Choose another provider" :choose] ["Continue without signing in" :continue]]
      :render
      (fn onboarding-render [self app w h]
        (def out @[@[["Welcome to Prime Agent" :accent-bold]] @[]])
        (each para welcome-paragraphs
          (each row (width/wrap-line [[para :dim]] (min w 60)) (array/push out row)))
        (array/push out @[])
        (array/push out @[[(string (arg :model) " needs a sign-in to " (get arg :name (arg :provider)) ".") :text]])
        (eachp [i [label]] (self :choices)
          (array/push out @[[(if (= i (self :selected)) "› " "  ") :accent] [label (if (= i (self :selected)) :accent-bold :text)]]))
        (array/push out @[[providers-note :dim]])
        out)
      :key
      (fn onboarding-key [self app k]
        (def km (app :keymap))
        (def n (length (self :choices)))
        (cond
          (kb/bound? km "tui.select.up" k) (put self :selected (max 0 (dec (self :selected))))
          (kb/bound? km "tui.select.down" k) (put self :selected (min (dec n) (inc (self :selected))))
          (kb/bound? km "tui.select.cancel" k) (do (finish-onboarding app "aborted" "none" nil) :close)
          (kb/bound? km "tui.select.confirm" k)
          (do
            (def choice (get-in self [:choices (self :selected) 1]))
            (screens/close app)
            (case choice
              :continue (finish-onboarding app "aborted" "none" nil)
              :choose (screens/open app "login" {})
              :provider (screens/open app "login" {:provider (arg :provider)}))
            true)
          nil))}))

(commands/define "login" {:usage "/login [provider]" :doc "sign in to a provider (a subscription or an API key)"
                          :to (fn [args _] {:screen "login" :arg (if (empty? args) {} {:provider (first args)})})})
