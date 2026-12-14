# /logout (pa-tui `provider_auth.rs`'s logout selector, pa-cli
# `provider_login.rs` `logout_rows_blocking`, `logout_blocking`): one row
# per stored credential, the providers' default slots in auth.json first,
# then each named credential of auth-accounts.json ("Anthropic (Claude
# subscription) · work"); Enter removes the row's credential and says so.
# Only what a sign-in stored goes: environment variables and models.json are
# not touched, which the empty store's answer says. The files are read and
# written off the paint path.

(import ./commands :as commands)
(import ./screens :as screens)
(import ../auth :as auth)
(import ../provider_sign_in :as provider-sign-in)

(def web-search-names
  "The web search providers' stored keys, by the names /mcp lists them under (pa-core `KEYED_CREDENTIALS`)."
  {"serper" "Serper (web search)" "eco" "You.com Eco (web search)" "brave" "Brave Search (web search)"
   "tavily" "Tavily (web search)" "exa" "Exa (web search)" "kagi" "Kagi (web search)"
   "perplexity" "Perplexity (web search)" "parallel" "Parallel (web search)" "jina" "Jina (web search)"
   "firecrawl" "Firecrawl (web search)"})

(def empty-store-text
  "What /logout says when nothing is stored."
  "No stored credentials to remove. /logout only removes credentials saved by /login; environment variables and models.json config are unchanged.")

(defn- display-name [id] (get provider-sign-in/names id id))

(defn- kind-of [credential] (if (= "oauth" (get credential "type")) :oauth :api-key))

(defn options
  ```The credentials agent dir `dir` stores, as the selector's rows:
  [{:id :name :kind (:oauth or :api-key) :named {:id :label} (a named one)}].```
  [dir]
  (def stored (auth/load (auth/auth-path dir)))
  [;(seq [id :in (sort (keys stored))
          :let [c (stored id)]
          :when (dictionary? c)]
      {:id id :kind (kind-of c)
       :name (or (web-search-names id)
                 (when (string/has-prefix? "mcp:" id) (string/slice id 4))
                 (display-name id))})
   ;(seq [[id accounts] :in (sort (pairs (auth/load-accounts (auth/accounts-path dir))))
          a :in accounts]
      {:id id :kind (kind-of (get a "credential")) :named {:id (a "id") :label (a "label")}
       :name (string (display-name id) " · " (a "label"))})])

(defn log-out
  "Remove row `row`'s credential from agent dir `dir`: the text that says what happened."
  [dir row]
  (if-let [named (row :named)]
    (do
      (var found false)
      (auth/update-file (auth/accounts-path dir)
                        (fn [d]
                          (def kept (filter |(not= ($ "id") (named :id)) (get-in d ["providers" (row :id)] [])))
                          (set found (< (length kept) (length (get-in d ["providers" (row :id)] []))))
                          (put d "providers" (merge (get d "providers" {}) {(row :id) kept}))))
      (if found
        (string "Removed credential \"" (named :label) "\" for " (display-name (row :id)) ".")
        (string "Credential \"" (named :label) "\" for " (display-name (row :id)) " is not stored.")))
    (let [path (auth/auth-path dir)]
      (cond
        (nil? (get (auth/load path) (row :id))) (string (row :name) " is not configured.")
        (do (auth/remove-credential path (row :id))
          (if (= (row :kind) :oauth)
            (string "Logged out of " (row :name))
            (string "Removed stored API key for " (row :name)
                    ". Environment variables and models.json config are unchanged.")))))))

(screens/register "logout"
  (fn [app rows]
    (screens/picker
      {:title "Log out · Choose a credential to remove."
       :items (map |(merge $ {:label ($ :name) :detail "configured"}) rows)
       :empty "No providers logged in. Use /login first."
       :on-pick (fn [app row]
                  (screens/work app |(log-out ($ :agent-dir) row)
                                (fn [app [ok text]]
                                  (if ok (screens/notice app text) (screens/notice app (string "Logout failed: " text) :error)))))})))

(commands/define "logout"
  {:usage "/logout" :doc "remove a credential /login stored"
   :to (fn [args _]
         (if (empty? args)
           {:local (fn [app]
                     (screens/work app |(options ($ :agent-dir))
                                   (fn [app [ok rows]]
                                     (cond (not ok) (screens/notice app (string rows) :error)
                                           (empty? rows) (screens/notice app empty-store-text)
                                           (screens/open app "logout" rows)))))}
           {:error "Usage: /logout"}))})
