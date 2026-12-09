# `prime-agent login <provider>` and `logout <provider>` (pa-cli
# `descriptor_login.rs`, `subscription_login.rs`). The subscription
# sign-ins: Claude (`anthropic`) and ChatGPT (`openai-codex`) print the
# authorization URL and finish on the browser's redirect or a pasted
# redirect URL; GitHub Copilot (`github-copilot`, which first asks for an
# Enterprise domain) and xAI (`xai`) print a device code to enter at the
# printed URL. Other providers have no sign-in here and are refused naming
# the provider. `logout` removes a provider's stored credential of any kind.

(import ../auth :as auth)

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
  (def [ok err]
    (protect
      (cond
        (= provider "anthropic") (auth/login-anthropic path ui :env env)
        (auth/subscription-logins provider) (auth/login-subscription path provider ui :env env)
        (errorf "%s has no sign-in in this build; store its API key in %s or its environment variable" provider path))))
  (if ok
    (do (print "Signed in to " provider ". Credentials saved to " path) 0)
    (do (eprint "Error: could not sign in to " provider ": " err) 1)))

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
