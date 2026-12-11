# `prime-agent login <provider>` and `logout <provider>` (pa-cli
# `descriptor_login.rs`, `subscription_login.rs`). `login` signs in a
# models.json provider whose `auth` block declares the `oauth` strategy
# (src/ai/descriptor_oauth.janet): in the browser, or with a device code when
# the provider has a device endpoint and no browser can open here; the URL
# or the code is always printed. Without such a descriptor, the subscription
# sign-ins: Claude (`anthropic`) and ChatGPT (`openai-codex`) print the
# authorization URL and finish on the browser's redirect or a pasted
# redirect URL; GitHub Copilot (`github-copilot`, which first asks for an
# Enterprise domain) and xAI (`xai`) print a device code to enter at the
# printed URL. `logout` removes a provider's stored credential of any kind.

(import ../auth :as auth)
(import ../types :as types)
(import ../ai/descriptor_oauth :as descriptor)
(import ../telemetry :as tm)

(defn- open-in-browser
  # Fire-and-forget like the Rust opener: the URL is printed beside it, so a
  # failed launch never fails the sign-in. Only where a browser can reach the
  # user (a display), so a headless host starts no opener at all.
  [url env]
  (when (and (not= :windows (os/which)) (descriptor/can-open-browser? env))
    (def null (os/open "/dev/null" :rw))
    (def [ok proc] (protect (os/spawn ["xdg-open" url] :p {:in null :out null :err null})))
    (:close null)
    (when ok (ev/spawn (os/proc-wait proc)))))

(defn- terminal-ui
  # The terminal as the sign-in's surface: the URL (or the device code) is
  # always printed, and the browser opens beside it.
  [env]
  {:show-url (fn [url]
               (print "Open this URL to sign in (opening your browser):\n\n  " url "\n")
               (flush)
               (open-in-browser url env))
   :show-device-code (fn [url code]
                       (print "Open " url " on any device and enter the code:\n\n  " code "\n")
                       (flush))
   :progress (fn [text] (print text) (flush))
   # Ctrl-C ends the command, and the credential write with it.
   :cancelled? (fn [] false)})

(defn login
  ```Run `login <args>` for agent dir `dir`; `paste` is a channel of lines the
  person pastes (nil when there are none). Returns the exit code.```
  [args dir env paste]
  (def provider (case (length args)
                  1 (unless (string/has-prefix? "-" (args 0)) (args 0))
                  2 (cond (and (= (args 1) "--device") (not (string/has-prefix? "-" (args 0)))) (args 0)
                          (and (= (args 0) "--device") (not (string/has-prefix? "-" (args 1)))) (args 1))))
  (unless provider
    (eprint "Usage: prime-agent login <provider> [--device]")
    (break 2))
  (def path (auth/auth-path dir))
  (def ui {:on-auth (fn [url message] (print message "\n" url) (flush))
           :on-progress (fn [text] (print text) (flush))
           :manual paste
           :prompt (fn [message] (print message) (flush) (when paste (ev/take paste)))})
  # A descriptor's sign-in is reported (`agent provider oauth login`), after
  # its outcome is printed: the event never delays it.
  (var attempt nil)
  (def started (os/clock :monotonic))
  (def [ok err]
    (cond
      # A models.json descriptor names the provider's sign-in before the
      # subscription sign-ins; any other provider is the descriptor's to refuse.
      (and (= provider "anthropic") (not (index-of provider (descriptor/oauth-providers dir))))
      (protect (auth/login-anthropic path ui :env env))
      (and (auth/subscription-logins provider) (not (index-of provider (descriptor/oauth-providers dir))))
      (protect (auth/login-subscription path provider ui :env env))
      (match ((set attempt (descriptor/sign-in dir provider (if (= 2 (length args)) :device-code :auto) (terminal-ui env)
                                                :scope (types/make-scope :cwd (os/cwd) :env env)
                                                :resolve-config-value auth/resolve-config-value
                                                :store |(auth/set-credential path provider $)))
               :result)
        :ok [true nil]
        :cancelled [false "the sign-in was cancelled"]
        [:failed reason] [false reason])))
  (if ok
    (print "Signed in to " provider ". Credentials saved to " path)
    (eprint "Error: could not sign in to " provider ": " err))
  (when attempt
    (def client (tm/build-client dir env "cli" :cwd (os/cwd)))
    (tm/track client "agent provider oauth login"
              {:surface "cli"
               :flow (case (attempt :method) :browser "browser" :device-code "device_code" "none")
               :outcome (match (attempt :result) :ok "completed" :cancelled "canceled" _ "failed")
               :duration_ms (math/floor (* 1000 (- (os/clock :monotonic) started)))})
    (tm/shutdown client))
  (if ok 0 1))

(defn logout
  "Run `logout <args>` for agent dir `dir`. Returns the exit code."
  [args dir]
  (unless (= 1 (length args))
    (eprint "Usage: prime-agent logout <provider>")
    (break 2))
  (def provider (args 0))
  (def path (auth/auth-path dir))
  (def [ok err] (protect
                  (if (get (auth/load path) provider)
                    (do (auth/remove-credential path provider) true)
                    false)))
  (cond
    (not ok) (do (eprint "Error: logout failed: " err) 1)
    err (do (print "Logged out of " provider ".") 0)
    (do (print provider " is not signed in.") 0)))
