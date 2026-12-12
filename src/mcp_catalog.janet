# The MCP service catalog (pa-core mcp/service_catalog.rs, catalog_schema.rs,
# local_catalog.rs, remote_source.rs, fetch_lane.rs, catalog_plugin_views.rs):
# what `(mcp-list :kind "catalog")` pages and searches.
#
# The catalog merges, first source winning per id: the compiled built-ins
# (their ids reserved), the user's local source `<agent dir>/mcp-services.json`
# (version 1, at most 50 entries and 256 KiB, provenance "user" only, never
# reviewed nor ready by its own say, never a built-in's id), and the remote
# plugins catalog, a discovery-only snapshot the background refresh keeps in
# `<agent dir>/mcp-service-catalog.v2.json` (served at any age, only when it
# is a snapshot of this catalog's URL), else the bundled snapshot the release
# ships beside the binary (`mcp-services.bundled.json` in the package
# directory: `PI_PACKAGE_DIR`, else the release root holding `src/`; a bare
# catalog document, generated at build time by
# scripts/release/bundle_catalog.py). The refresh runs at the daemon's
# start and hourly after (`start`); a fetch that fails or a catalog that does
# not validate keeps the last good snapshot. A catalog file validates whole
# or not at all. At most 500 entries are kept, built-ins first.
#
# Each entry is a card for the cell: {:serviceId :label :connectionStatus
# :connectable :usesOauth :source :connectionIds ...}, the user's own
# `mcpServers` included, connected first, then by label. A catalog service
# counts as connected when auth.json holds its `mcp:<id>` credential bound to
# its endpoint; no secret is ever in a card.
#
# Not ported: connection records and their pinned definitions, multiple
# accounts per service (the Janet catalog's services are not dispatchable
# connections yet: a session dispatches only its declared servers).

(import ./std/json :as json)
(import ./auth :as auth)
(import ./locked_file :as locked-file)
(import ./ai/live-catalog :as live-catalog)

(def catalog-url
  "The published plugins catalog."
  "https://raw.githubusercontent.com/PrimeIntellect-ai/prime-agent-catalog/main/plugins/catalog.v2.json")
(def cache-file "The remote snapshot's file in the agent dir." "mcp-service-catalog.v2.json")
(def local-file "The user's local source in the agent dir." "mcp-services.json")
(def bundled-file "The bundled snapshot's file in the package directory." "mcp-services.bundled.json")
(def release-root
  "The directory holding the sources (`src/`): the release root, where the bundled snapshot ships."
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string/slice abs 0 (- (length abs) (length "/src/mcp_catalog.janet")))))
(def max-entries "The merged catalog's bound." 500)
(def max-local-entries 50)
(def max-local-bytes (* 256 1024))
(def- public-scope "public")

# ------------------------------------------------------------------
# Entries (catalog_schema.rs)

(def builtins
  "The compiled services, available offline."
  [{:server "linear" :service "linear" :label "Linear" :url "https://mcp.linear.app/mcp"
    :description "Search, create and update Linear issues, projects, and initiatives. Draft PRDs, write updates, analyze customer requests, and keep plans up to date — all from within ChatGPT"
    :category "Productivity" :publisher "Linear" :homepage "https://linear.app/"
    :privacyUrl "https://linear.app/privacy" :supportUrl "https://linear.app/contact"
    :aliases ["linear-app"] :transport {:type "http" :url "https://mcp.linear.app/mcp"}
    :auth {:strategy "oauth" :clientRegistration "dynamic"} :setup {:status "ready" :readiness "oauth-ready"}
    :verification {:status "metadata-reviewed"} :legacyBuiltin true :provenance [{:source "prime"}]
    :oauth {:kind "oauth"}}
   {:server "notion" :service "notion" :label "Notion" :url "https://mcp.notion.com/mcp"
    :description "Notion workflows for implementation planning, research synthesis, meeting preparation, and knowledge capture."
    :category "Productivity" :publisher "Notion" :homepage "https://www.notion.so/"
    :privacyUrl "https://www.notion.com/help/privacy" :aliases ["notion-workspace"]
    :transport {:type "http" :url "https://mcp.notion.com/mcp"}
    :auth {:strategy "oauth" :clientRegistration "dynamic"} :setup {:status "ready" :readiness "oauth-ready"}
    :verification {:status "metadata-reviewed"} :legacyBuiltin true :provenance [{:source "prime"}]
    :oauth {:kind "oauth"}}
   {:server "slack" :service "slack" :label "Slack" :url "https://mcp.slack.com/mcp"
    :description "Search Slack, read channels and threads, and work with messages, files, and canvases."
    :category "Productivity" :publisher "Slack" :homepage "https://slack.com/"
    :docsUrl "https://docs.slack.dev/ai/slack-mcp-server/connect-to-harnesses/" :aliases []
    :transport {:type "http" :url "https://mcp.slack.com/mcp"}
    :auth {:strategy "oauth" :clientRegistration "pre-registered"} :setup {:status "ready" :readiness "oauth-ready"}
    :verification {:status "metadata-reviewed"} :legacyBuiltin false :provenance [{:source "prime"}]
    :oauth {:kind "oauth"}}
   {:server "cua" :service "cua" :label "Cua Driver" :url ""
    :description "See and operate the desktop apps on this computer: screenshots, clicks, typing, and scrolling in native windows on Windows, Linux, and macOS."
    :category "Computer use" :publisher "Cua" :homepage "https://github.com/trycua/cua"
    :aliases ["computer-use" "cua-driver"]
    :transport {:type "stdio" :servers [{:name "cua" :command "cua-driver" :args ["mcp"]}]}
    :auth {:strategy "none" :clientRegistration "unknown"} :setup {:status "ready" :requirement "local-runtime"}
    :verification {:status "metadata-reviewed"} :legacyBuiltin false :provenance [{:source "prime"}]}])

(defn- private-host?
  "Whether `host` is a literal loopback, private, link-local or unspecified address (url_checks.rs)."
  [host]
  (def bare (string/ascii-lower (string/trim host "[]")))
  (def quad (when-let [m (peg/match ~(* (<- (some (range "09"))) "." (<- (some (range "09"))) "." (<- (some (range "09"))) "." (<- (some (range "09"))) -1) bare)]
              (map scan-number m)))
  (cond
    (or (= bare "localhost") (string/has-suffix? ".localhost" bare)) true
    quad (let [[a b] quad]
           (or (some |(> $ 255) quad) (= a 127) (= a 10) (= a 0) (and (= a 172) (<= 16 b 31))
               (and (= a 192) (= b 168)) (and (= a 169) (= b 254))))
    (string/find ":" bare)
    (or (index-of bare ["::" "::1"]) (string/has-prefix? "fe8" bare) (string/has-prefix? "fe9" bare)
        (string/has-prefix? "fea" bare) (string/has-prefix? "feb" bare)
        (string/has-prefix? "fc" bare) (string/has-prefix? "fd" bare) (string/has-prefix? "::ffff:" bare))
    false))

(def- https-url
  (peg/compile ~{:main (* "https://" (! (to "@")) (<- (some (if-not (set "/?#") 1))) (any (if-not "#" 1)) -1)}))

(defn validate
  ```Raise the catalog's message when `entry` (keyword keys, as decoded) is
  not a valid service entry (`validateMcpServiceEntry`).```
  [entry]
  (def server (get entry :server))
  (def at (if (and (string? server) (> (length server) 64)) (string (string/slice server 0 64) "…") server))
  (defn bad [& parts] (error (string "catalog entry " at ": " ;parts)))
  (defn text [field v] (unless (and (string? v) (not (empty? v))) (bad field " must be a non-empty string")) v)
  (unless (dictionary? entry) (error "catalog entry is not an object"))
  (text "server" server)
  (unless (peg/match ~(* (range "az" "09") (between 0 63 (+ (range "az" "09") "-")) -1) server)
    (bad "server id must match ^[a-z0-9][a-z0-9-]{0,63}$"))
  (text "label" (entry :label))
  (text "service" (entry :service))
  (def url (entry :url))
  (unless (string? url) (bad "url must be a string"))
  (def transport (entry :transport))
  (unless (dictionary? transport) (bad "transport must be an object"))
  (case (transport :type)
    "http" (let [u (text "transport.url" (transport :url))
                 host (first (or (peg/match https-url u) (bad "transport.url must be an absolute HTTPS URL without credentials or a fragment")))]
             (when (private-host? (first (string/split ":" host)))
               (bad "transport.url must not be a literal loopback, private, link-local or unspecified endpoint"))
             (unless (= url u) (bad "url must equal transport.url")))
    "sse" (let [u (text "transport.url" (transport :url))]
            (unless (peg/match https-url u) (bad "transport.url must be an absolute HTTPS URL without credentials or a fragment"))
            (unless (= url u) (bad "url must equal transport.url")))
    "http-template" (do (text "transport.template" (transport :template))
                      (when (empty? (get transport :variables [])) (bad "http-template transports need at least one variable"))
                      (unless (empty? url) (bad "url must be empty for http-template transports")))
    "stdio" (do (when (empty? (get transport :servers [])) (bad "stdio transports need at least one server"))
              (each s (transport :servers)
                (text "transport.servers[].name" (get s :name))
                (text "transport.servers[].command" (get s :command)))
              (unless (empty? url) (bad "url must be empty for stdio transports")))
    (bad "transport.type is not one of http, http-template, sse, stdio"))
  (def strategy (get-in entry [:auth :strategy]))
  (unless (index-of strategy ["oauth" "api_key" "none" "unknown"]) (bad "auth.strategy is not a known strategy"))
  (unless (index-of (get-in entry [:auth :clientRegistration]) ["dynamic" "pre-registered" "unknown"])
    (bad "auth.clientRegistration is not a known registration"))
  (def setup (get entry :setup))
  (unless (index-of (get setup :status) ["ready" "requires-setup"]) (bad "setup.status is not ready or requires-setup"))
  (when (and (= (setup :status) "requires-setup") (not (and (string? (setup :reason)) (not (empty? (setup :reason))))))
    (bad "requires-setup entries need a reason"))
  (unless (index-of (get-in entry [:verification :status]) ["metadata-reviewed" "unverified"])
    (bad "verification.status is not metadata-reviewed or unverified"))
  (unless (boolean? (entry :legacyBuiltin)) (bad "legacyBuiltin must be a boolean"))
  (when (and (entry :oauth) (not= strategy "oauth")) (bad "oauth is only allowed on oauth-strategy entries"))
  (def aliases (get entry :aliases))
  (unless (and (indexed? aliases) (all string? aliases)) (bad "aliases must be an array of strings"))
  (each a aliases
    (when (or (not= a (string/ascii-lower a)) (= a server))
      (bad "aliases must be lowercase strings distinct from the server id")))
  (for i 1 (length aliases)
    (unless (< (aliases (dec i)) (aliases i)) (bad "aliases must be sorted and unique")))
  (when (empty? (get entry :provenance [])) (bad "provenance must be a non-empty array"))
  entry)

(defn parse
  ```A plugins catalog document (`text`): {:version :entries}, its entries
  sorted by id. Fail-closed: one invalid entry, a duplicate id or another
  version rejects the whole file, naming why (never quoting the input).```
  [text]
  (def document (try (json/decode text) ([_] (error "catalog is not a valid catalog document"))))
  (unless (and (dictionary? document) (indexed? (document :entries))) (error "catalog is not a valid catalog document"))
  (unless (index-of (document :version) [1 2]) (errorf "catalog has unsupported version %v" (document :version)))
  (def seen @{})
  (each e (document :entries)
    (try (validate e) ([err] (errorf "%s (rejected)" err)))
    (when (seen (e :server)) (errorf "catalog contains duplicate server id %s" (e :server)))
    (put seen (e :server) true))
  {:version (document :version) :entries (sort-by |($ :server) (array ;(document :entries)))})

(defn read-local
  ```The user's local source at `path`: its entries, nil when there is no
  file; raises the reason it is refused.```
  [path]
  (when-let [st (os/stat path)]
    (unless (= (st :mode) :file)
      (errorf "Local service source %s is not a regular file; directories, FIFOs and devices are refused" path))
    (when (> (st :size) max-local-bytes)
      (errorf "Local service source %s exceeds the maximum of %d bytes" path max-local-bytes))
    (def document (try (json/decode (slurp path)) ([_] (errorf "Local service source %s is not valid JSON" path))))
    (unless (= 1 (get document :version)) (errorf "Local service source %s has an unsupported version; expected 1" path))
    (def entries (get document :entries []))
    (when (> (length entries) max-local-entries)
      (errorf "Local service source %s has %d entries; the maximum is %d" path (length entries) max-local-entries))
    (def ids @{})
    (eachp [i e] entries
      (def at (string/format "Local service source %s, entry %d" path i))
      (try (validate e) ([err] (errorf "%s: %s" at err)))
      (def id (e :server))
      (unless (all |(= ($ :source) "user") (e :provenance))
        (errorf "%s (%s): local entries may only carry provenance source \"user\"" at id))
      (when (e :legacyBuiltin)
        (errorf "%s (%s): local entries cannot claim legacyBuiltin; it is reserved for Prime built-ins" at id))
      (unless (= "unverified" (get-in e [:verification :status]))
        (errorf "%s (%s): local entries cannot claim \"%s\"; local sources are always unverified" at id
                (get-in e [:verification :status])))
      (when (get-in e [:setup :readiness])
        (errorf "%s (%s): local entries cannot claim setup.readiness; readiness is a Prime audit assessment" at id))
      (when (ids id) (errorf "%s: duplicate local id \"%s\"" at id))
      (put ids id true)
      (when-let [b (find |(= ($ :server) id) builtins)]
        (errorf "%s: id \"%s\" collides with the bundled catalog entry for \"%s\"; local sources cannot shadow or rebind built-ins — pick another id"
                at id (b :label))))
    entries))

# ------------------------------------------------------------------
# The remote snapshot and its refresh (remote_source.rs, fetch_lane.rs)

(defn- snapshot-path [dir] (string dir "/" cache-file))

(defn read-snapshot
  ```The remote catalog's entries from agent dir `dir`'s snapshot, when it is a
  snapshot of `url` (default the published catalog) that validates; else nil.
  The primary path wins; when it is missing or unusable, the historical
  locations beside the agent files and under their `catalog/` directory serve
  (remote_source.rs cache_candidates).```
  [dir &opt url]
  (def parent (let [d (string/trimr dir "/") cut (last (string/find-all "/" d))]
                (when cut (string/slice d 0 (if (zero? cut) 1 cut)))))
  (def candidates (if parent
                    [(snapshot-path dir) (snapshot-path parent)
                     (snapshot-path (string parent "/catalog"))]
                    [(snapshot-path dir)]))
  (some (fn [path]
          (def [ok entries]
            (protect
              (let [stored (json/decode (slurp path) :string)]
                (when (and (= (stored "url") (or url catalog-url)) (= (stored "scope") public-scope)
                           (number? (stored "fetchedAt")))
                  ((parse (json/encode (stored "payload"))) :entries)))))
          (when ok entries))
        candidates))

(defn read-bundled
  ```The bundled snapshot's entries (remote_source.rs bundled_plugins_snapshot):
  `package-dir`'s `mcp-services.bundled.json` when it validates; else nil.```
  [package-dir]
  (def [ok catalog] (protect (parse (slurp (string package-dir "/" bundled-file)))))
  (when ok (catalog :entries)))

(defn make-refresher
  ```The background refresh of agent dir `dir`'s remote snapshot. Options:
  :url (default the published catalog), :fetcher (live-catalog's `fetch`
  shape: (fn [url etag env] -> {:body :etag} or {:not-modified true})).```
  [dir &named url fetcher]
  @{:dir dir :url (or url catalog-url) :fetch (or fetcher live-catalog/fetch)})

(defn refresh
  ```Fetch the catalog once and keep it as the snapshot when it validates:
  whether a new snapshot was written. A failed fetch, a 304 or an invalid
  catalog keeps the last good one. Offline (`PI_OFFLINE`), nothing is fetched.```
  [r env]
  (unless (live-catalog/offline? env)
    (def path (snapshot-path (r :dir)))
    (def etag (when (read-snapshot (r :dir) (r :url))
                (get (try (json/decode (slurp path) :string) ([_] {})) "etag")))
    (def [ok got] (protect ((r :fetch) (r :url) etag env)))
    (when (and ok (got :body) (first (protect (parse (got :body)))))
      (locked-file/write-private
        path (json/encode (merge {"url" (r :url) "scope" public-scope
                                  "fetchedAt" (math/floor (* 1000 (os/time)))
                                  "payload" (json/decode (got :body) :string)}
                                 (if (got :etag) {"etag" (got :etag)} {}))))
      true)))

(defn start
  ```On a background fiber: refresh at once, then hourly, until `stop` (a
  channel) is given a value or closed. Nothing waits on it; it never raises.```
  [r env stop]
  (ev/go (fn []
           (protect (refresh r env))
           (while (not (first (protect (ev/with-deadline (/ live-catalog/refresh-interval-ms 1000) (ev/take stop)))))
             (protect (refresh r env))))
         nil (ev/chan 1)))

# ------------------------------------------------------------------
# Resolution and cards (service_catalog.rs, catalog_plugin_views.rs)

(defn resolve
  ```The merged services of agent dir `dir` (nil: the built-ins alone):
  {:services [entry ...] :diagnostics [text ...] :remote (whether a remote
  snapshot served)}. The remote source is the kept snapshot, else the
  bundled one in `env`'s `PI_PACKAGE_DIR` (the release root when unset).```
  [dir &opt env]
  (def out @[])
  (def diagnostics @[])
  (defn add [e local]
    (if (find |(= ($ :server) (e :server)) out)
      (array/push diagnostics (string/format "Duplicate MCP service id \"%s\"; the first source wins." (e :server)))
      (array/push out (merge e {:local local}))))
  (each e builtins (add e false))
  (def local-path (when dir (string dir "/" local-file)))
  (def [ok local] (protect (when local-path (read-local local-path))))
  (if ok
    (each e (or local []) (add e true))
    (array/push diagnostics (string/format "MCP catalog source failed to load: %s: %s" local-path
                                           (string/slice (string local) 0 (min 200 (length (string local)))))))
  (def package-dir (let [v (get env "PI_PACKAGE_DIR")] (if (or (nil? v) (empty? v)) release-root v)))
  (def remote (when dir (or (read-snapshot dir) (read-bundled package-dir))))
  (each e (or remote []) (add e false))
  (when (> (length out) max-entries)
    (array/push diagnostics
                (string/format "MCP service catalog discovery capped at %d entries; %d entries were ignored. Installed connections and built-in services are always kept."
                               max-entries (- (length out) max-entries)))
    (array/remove out max-entries (length out)))
  {:services out :diagnostics diagnostics :remote (not (nil? remote))})

(defn- endpoint [e] (when (index-of (get-in e [:transport :type]) ["http" "sse"]) (get-in e [:transport :url])))

(defn- fresh-login-allowed? [e]
  (def url (endpoint e))
  (and url (= "http" (get-in e [:transport :type])) (not (string/find "{" url))
       (index-of (get-in e [:auth :strategy]) ["oauth" "unknown"])
       (= "ready" (get-in e [:setup :status]))))

(defn- not-connected-card [e program-found?]
  (def http (endpoint e))
  (def strategy (get-in e [:auth :strategy]))
  (def ready (= "ready" (get-in e [:setup :status])))
  (def stdio (when (and (not (e :local)) (= strategy "none") (= "stdio" (get-in e [:transport :type])))
               (let [servers (get-in e [:transport :servers])]
                 (when (= 1 (length servers)) ((first servers) :command)))))
  (def installed (when stdio (program-found? stdio)))
  (def hint
    (cond
      (and stdio (not installed))
      (if-let [url (or (e :docsUrl) (e :homepage))] (string "Install " stdio " first: " url) (string "Install " stdio " first."))
      stdio nil
      (not ready) (or (get-in e [:setup :reason]) "This service requires manual setup before it can be connected.")
      (nil? http) "This service uses a stdio adapter or a tenant URL template. Add it manually with /mcp add."
      (= strategy "api_key") "This service requires an API key. Add it manually with /mcp add."
      (= strategy "none") "No login required. Add it manually with /mcp add to use it."
      (not= "metadata-reviewed" (get-in e [:verification :status]))
      "OAuth support has not been verified. Connect checks capabilities and asks for approval before login."))
  (def status
    (cond
      stdio (if installed "not_connected" "setup_required")
      (and (or (not ready) (nil? http)) (not= strategy "none")) "setup_required"
      (= strategy "api_key") "setup_required"
      "not_connected"))
  (table/to-struct
    @{:serviceId (e :server) :label (e :label) :connectionStatus status
      :connectable (if stdio (truthy? installed) (truthy? (fresh-login-allowed? e)))
      :addAccountAllowed (truthy? (fresh-login-allowed? e))
      :usesOauth (truthy? (index-of strategy ["oauth" "unknown"])) :source "catalog" :connectionIds []
      :aliases (unless (empty? (e :aliases)) (e :aliases)) :description (e :description)
      :category (e :category) :publisher (e :publisher) :docsUrl (e :docsUrl) :setupHint hint
      :unverified (when (not= "metadata-reviewed" (get-in e [:verification :status])) true)}))

(defn- stored-for [credentials id url]
  (def c (get credentials (string "mcp:" id)))
  (and (dictionary? c) (= (get c "endpoint") url)))

(defn- user-card [name config credentials env]
  (def disabled (= false (get config :enabled)))
  (def base {:serviceId name :label name :source "user" :connectable false :usesOauth false})
  (if-not (get config :url)
    (merge base {:connectionStatus (if disabled "disabled" "connected")
                 :connectionIds (if disabled [] [name])
                 :setupHint (when disabled "Disabled in settings.")})
    (let [oauth (= true (get config :oauth))
          variable (get config :bearerTokenEnvVar)
          connected (cond
                      oauth (stored-for credentials name (config :url))
                      variable (not (empty? (string/trim (get env variable ""))))
                      (= (get config :credentialSource) "static-token") (stored-for credentials name (config :url))
                      true)
          status (cond disabled "disabled" connected "connected" "not_connected")]
      (merge base {:connectionStatus status :usesOauth oauth
                   :connectable (and oauth (not disabled) (not connected))
                   :connectionIds (if (= status "connected") [name] [])
                   :setupHint (cond disabled "Disabled in settings."
                                    (not connected) (string "Not connected: run /mcp login " name "."))}))))

(defn cards
  ```The catalog's cards over the user's `servers` (the settings'
  `mcpServers`), with stored `credentials` (auth.json's entries) and the
  session's `env`: connected first, then by label and id. A user server
  never shadows a built-in. `program-found?` (fn [command]) says whether a
  local service's program is on the PATH.```
  [resolved servers credentials env program-found?]
  (def builtin-ids (tabseq [e :in builtins :when (e :legacyBuiltin)] (e :server) true))
  (def users (tabseq [[name config] :pairs (or servers {}) :unless (builtin-ids (string name))]
               (string name) (user-card (string name) config credentials env)))
  (def out @[])
  (each e (resolved :services)
    (def id (e :server))
    (cond
      (and (not (e :legacyBuiltin)) (users id)) nil
      (and (endpoint e) (stored-for credentials id (endpoint e)))
      (array/push out (merge (not-connected-card e program-found?)
                             {:connectionStatus "connected" :connectable false :connectionIds [id] :setupHint nil}))
      (array/push out (not-connected-card e program-found?))))
  (array/concat out (values users))
  (defn rank [c]
    (cond (= (c :connectionStatus) "connected") 0 (c :connectable) 3 (not (empty? (c :connectionIds))) 4 5))
  (sort out (fn [a b]
              (def key-a [(rank a) (string/ascii-lower (a :label)) (a :serviceId)])
              (def key-b [(rank b) (string/ascii-lower (b :label)) (b :serviceId)])
              (< key-a key-b))))

(defn search
  ```The cards matching `query` (in an id, label, alias, account, description,
  category, publisher or docs URL; case ignored), at most `limit`.```
  [cards query limit]
  (def needle (string/ascii-lower (string/trim query)))
  (take limit
        (if (empty? needle)
          cards
          (filter (fn [c]
                    (some |(string/find needle (string/ascii-lower $))
                          (filter string? [(c :serviceId) (c :label) (c :category) (c :description) (c :publisher)
                                           (c :docsUrl) ;(or (c :aliases) []) ;(c :connectionIds)])))
                  cards))))

(defn page
  ```One page of `cards`: those of `status` (an exact connection status) when
  given, from `cursor` (digits; nil for the first page), at most `limit`:
  {:plugins :nextCursor}, nextCursor nil on the last page.```
  [cards status cursor limit]
  (def at (cond (or (nil? cursor) (empty? cursor)) 0
                (peg/match ~(* (some (range "09")) -1) cursor) (scan-number cursor)
                (error "mcp.list_plugins received an invalid cursor")))
  (def shown (if status (filter |(= ($ :connectionStatus) status) cards) cards))
  (if (>= at (length shown))
    {:plugins [] :nextCursor nil}
    {:plugins (tuple/slice shown at (min (length shown) (+ at limit)))
     :nextCursor (when (< (+ at limit) (length shown)) (string (+ at limit)))}))
