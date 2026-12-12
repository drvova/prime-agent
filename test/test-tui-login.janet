# Signing in from the TUI (pa-tui `onboarding.rs`, `auth_panel/`,
# `provider_auth.rs`): the providers a person can sign in to, the `/login`
# screen's key and OAuth flows, and the first-run welcome, pure: what the
# screens draw, the effects they ask the run loop for, and what they report.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/screens :as screens)
(import ../src/tui/commands :as commands)
(import ../src/tui/login_view :as login-view)
(import ../src/provider_sign_in :as provider-sign-in)
(import ../src/auth :as auth)

(defn- texts "Each line's text." [lines] (map |(string/join (map first $)) lines))
(defn- top-lines [a]
  (def s (last (a :screens)))
  (texts ((s :render) s a 80 12)))
(defn- last-notice [a] (get (last (get-in a [:chat :entries])) :text))

(def rows
  [{:id "anthropic" :name "Anthropic (Claude subscription)" :method :oauth :connected false}
   {:id "openai-codex" :name "ChatGPT (Codex)" :method :oauth :connected true}
   {:id "openai" :name "OpenAI" :method :api-key :connected false}])

(defn- fresh []
  (def a (app/make {:cwd "/tmp" :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux"})
  (app/take-effects a)
  a)

(deftest the-login-screen-lists-the-providers-and-saves-an-api-key
  (is= {:screen "login" :arg {:provider "openai"} :name "login"} (commands/parse "/login openai"))
  (def a (fresh))
  (screens/open a "login" {})
  (is= @[[:sign-in :providers]] (app/take-effects a))
  (is= "  loading the providers…" ((top-lines a) 1))
  (login-view/providers-loaded a true rows)
  (is= @["Log in  type to filter"
         "› Anthropic (Claude subscription)  sign in"
         "  ChatGPT (Codex)                  ✓ signed in"
         "  OpenAI                           API key"]
       (array/slice (top-lines a) 0 4))
  # Typing filters (ChatGPT's id matches too); Enter on an API-key provider asks for the key, shown masked.
  (each k ["o" "p" "e" "n" "a" "i" "down" "enter" "s" "k"] (app/key a k))
  (is= "  Enter API key: ••▏" ((top-lines a) 1))
  (app/key a {:paste "-1 "})
  (app/key a "enter")
  (is= @[[:sign-in :api-key "openai" "sk-1"]] (app/take-effects a))
  # The save's outcome closes the screen and says so; only kinds are reported.
  (login-view/finished a "openai" "api_key" :ok)
  (is= nil (screens/named a "login"))
  (is= "Signed in to openai. Send your prompt to use it." (last-notice a))
  (is= @[[:track "agent credential added" {:kind "api_key" :slot "default" :surface "login" :outcome "saved"}]]
       (app/take-effects a))
  (is= {:initiated 1 :completed 1}
       {:initiated (get-in a [:counters :feature_login_initiated_count])
        :completed (get-in a [:counters :feature_login_completed_count])}))

(deftest the-first-run-welcome-starts-the-models-sign-in-and-is-recorded-once
  (def a (fresh))
  (screens/open a "onboarding" {:model "claude-sonnet" :provider "anthropic" :name "Anthropic (Claude subscription)"})
  (def lines (top-lines a))
  (is= ["Welcome to Prime Agent" "claude-sonnet needs a sign-in to Anthropic (Claude subscription)." "› Sign in to Anthropic (Claude subscription)"
        "  Choose another provider" "  Continue without signing in" login-view/providers-note]
       [(lines 0) ;(array/slice lines -6)])
  # Its first choice opens the login screen on the model's provider: an OAuth sign-in.
  (app/key a "enter")
  (is= @[[:sign-in :providers]] (app/take-effects a))
  (login-view/providers-loaded a true rows)
  (def [[_ _ provider paste cancel]] (app/take-effects a))
  (is= "anthropic" provider)
  (login-view/sign-in-note a "Complete login in your browser.")
  (login-view/sign-in-note a "https://claude.ai/oauth/authorize?x=1")
  (is= @["Log in  Anthropic (Claude subscription)" "  Complete login in your browser." "  https://claude.ai/oauth/authorize?x=1"]
       (array/slice (top-lines a) 0 3))
  # A pasted redirect URL goes to the sign-in; Esc gives it up before it writes.
  (app/key a {:paste "http://localhost/callback?code=c"})
  (app/key a "enter")
  (is= "http://localhost/callback?code=c" (ev/take paste))
  (app/key a "escape")
  (is= [true nil] [(cancel :cancelled) (ev/take paste)])
  # The sign-in that ends records the welcome and its outcome.
  (login-view/finished a "anthropic" "oauth" :ok)
  (def effects (app/take-effects a))
  (is= [[:sign-in :onboarded] "onboarding completed" {:outcome "success" :auth_category "oauth" :provider_category "anthropic" :duration_ms 0}
        [:track "agent credential added" {:kind "oauth" :slot "default" :surface "onboarding" :outcome "saved"}]]
       [(effects 0) (get-in effects [1 1]) (struct ;(kvs (merge (get-in effects [1 2]) {:duration_ms 0}))) (effects 2)])
  # Continuing without signing in records it too, as aborted.
  (screens/open a "onboarding" {:model "claude-sonnet" :provider "anthropic"})
  (each k ["down" "down" "enter"] (app/key a k))
  (def effects (app/take-effects a))
  (is= [[:sign-in :onboarded] {:outcome "aborted" :auth_category "none" :provider_category "unknown" :duration_ms 0}]
       [(effects 0) (struct ;(kvs (merge (get-in effects [1 2]) {:duration_ms 0})))])
  (is= 0 (length (a :screens))))

(deftest the-providers-are-the-sign-ins-then-the-api-keys-and-a-key-is-stored
  (def dir (string (os/getenv "TMPDIR" "/tmp") "/pa-login-" (os/time) (math/floor (* 1e6 (os/clock)))))
  (os/mkdir dir)
  (defer (os/execute ["rm" "-rf" dir] :p)
    (auth/set-credential (auth/auth-path dir) "openai" {"type" "api_key" "key" "sk-old"})
    (def listed (provider-sign-in/providers dir {"GROQ_API_KEY" "gsk"}))
    (is= @[{:id "anthropic" :name "Anthropic (Claude subscription)" :method :oauth :connected false}
          {:id "groq" :name "Groq" :method :api-key :connected true}
          {:id "openai" :name "OpenAI" :method :api-key :connected true}]
         (filter |(index-of ($ :id) ["anthropic" "groq" "openai"]) listed))
    (is= :oauth ((first listed) :method))
    (provider-sign-in/save-api-key dir "mistral" "  mk-1\n")
    (is= {"type" "api_key" "key" "mk-1"} (get (auth/load (auth/auth-path dir)) "mistral"))
    (is= "the API key is empty" (last (protect (provider-sign-in/save-api-key dir "mistral" " "))))))

(report)
