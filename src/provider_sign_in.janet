# Signing a provider in, for every surface that offers it: `prime-agent
# login` (src/cli/sign_in.janet) and the TUI's `/login` and first-run flow
# (src/tui/login_view.janet). pa-cli `descriptor_login.rs` and
# `subscription_login.rs`, pa-tui `provider_auth.rs`.
#
# The providers a person can sign in to (`providers`): the Claude
# subscription (`anthropic`), the subscription sign-ins of `auth`
# (ChatGPT, GitHub Copilot, xAI), every models.json provider whose `auth`
# block declares the `oauth` strategy (src/ai/descriptor_oauth.janet), and
# every catalog provider that takes an API key (stored in auth.json as
# {"type" "api_key" "key" ...}). A models.json descriptor names its
# provider's sign-in before the subscription sign-ins.
#
# `sign-in` runs one OAuth sign-in through a surface's `ui`:
#   :show-url (fn [url message])    the authorization URL to open
#   :show-device-code (fn [url code])  a device code to enter at `url`
#   :progress (fn [text])
#   :manual                         a channel of pasted redirect URLs (or nil)
#   :prompt (fn [message] answer)   a question (Copilot's Enterprise domain)
#   :cancelled? (fn [] bool)        the surface gave up (checked before the write)
# and returns {:method (:browser :device-code or nil) :result (:ok,
# :cancelled or [:failed reason])}. It writes the credential itself.

(import ./auth :as auth)
(import ./types :as types)
(import ./ai/models :as models)
(import ./ai/descriptor_oauth :as descriptor)

(def names
  "The names the sign-in lists show for the providers they know by name."
  {"anthropic" "Anthropic (Claude subscription)" "openai-codex" "ChatGPT (Codex)" "github-copilot" "GitHub Copilot"
   "xai" "xAI" "prime-inference" "Prime Inference" "openai" "OpenAI" "google" "Google Gemini"
   "openrouter" "OpenRouter" "mistral" "Mistral" "groq" "Groq" "deepseek" "DeepSeek"})

(defn providers
  ```The providers a person can sign in to under agent dir `dir`, OAuth
  sign-ins first, then the API-key providers, each by name:
  [{:id :name :method (:oauth or :api-key) :connected}], :connected when
  auth.json holds a credential for it or `env` sets its key.```
  [dir env]
  (def stored (auth/load (auth/auth-path dir)))
  (def scope (types/make-scope :cwd dir :env env))
  (def oauth (sort (distinct ["anthropic" ;(keys auth/subscription-logins) ;(descriptor/oauth-providers dir)])))
  (def keyed (sort (seq [p :keys models/key-env-vars :let [id (string p)] :when (not (index-of id oauth))] id)))
  (defn row [id method]
    {:id id :name (get names id id) :method method
     :connected (truthy? (or (get stored id) (models/env-key scope (keyword id))))})
  [;(map |(row $ :oauth) oauth) ;(map |(row $ :api-key) keyed)])

(defn open-in-browser
  ```Open `url` in the browser, fire-and-forget like the Rust opener: every
  surface shows the URL beside it, so a failed launch never fails the
  sign-in. Only where a browser can reach the user (a display, `env`), so a
  headless host starts no opener at all.```
  [url env]
  (when (and (not= :windows (os/which)) (descriptor/can-open-browser? env))
    (def null (os/open "/dev/null" :rw))
    (def [ok proc] (protect (os/spawn ["xdg-open" url] :p {:in null :out null :err null})))
    (:close null)
    (when ok (ev/spawn (os/proc-wait proc)))))

(defn save-api-key
  "Store `key` as `provider`'s API key in agent dir `dir`'s auth.json."
  [dir provider key]
  (def key (string/trim key))
  (when (empty? key) (error "the API key is empty"))
  (auth/set-credential (auth/auth-path dir) provider {"type" "api_key" "key" key}))

(defn sign-in
  ```Sign `provider` in under agent dir `dir` through `ui` (see the module
  notes), in the scope's `env` and `cwd`. `flow` (:auto, or :device-code
  for `--device`) picks a descriptor's sign-in. Returns {:method :result}.```
  [dir provider ui &named env cwd flow]
  (def env (or env {}))
  (def path (auth/auth-path dir))
  # The subscription sign-ins speak the older ui shape: the URL with its
  # message, progress, the paste channel and the prompt.
  (def subscription-ui {:on-auth (ui :show-url) :on-progress (ui :progress) :manual (ui :manual) :prompt (ui :prompt)
                        :cancelled? (ui :cancelled?)})
  (defn subscription [f]
    (def [ok err] (protect (f)))
    {:method :browser :result (if ok :ok [:failed (string err)])})
  (def descriptors (descriptor/oauth-providers dir))
  (cond
    (and (= provider "anthropic") (not (index-of provider descriptors)))
    (subscription |(auth/login-anthropic path subscription-ui :env env))
    (and (auth/subscription-logins provider) (not (index-of provider descriptors)))
    (subscription |(auth/login-subscription path provider subscription-ui :env env))
    (descriptor/sign-in dir provider (or flow :auto)
                        {:show-url |((ui :show-url) $ "Open this URL to sign in:")
                         :show-device-code (ui :show-device-code) :progress (ui :progress)
                         :cancelled? (ui :cancelled?)}
                        :scope (types/make-scope :cwd (or cwd dir) :env env)
                        :resolve-config-value auth/resolve-config-value
                        :store |(auth/set-credential path provider $))))
