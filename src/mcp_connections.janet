# The connections of the MCP service catalog's services (pa-core
# mcp/connection_store.rs, catalog_views.rs, catalog_status_views.rs,
# manager_catalog.rs, probe.rs): the durable connection records, the
# endpoint pins, each service's accounts and their states, the
# dispatchable integrations the catalog's services become, and the
# install of a pasted token.
#
# The records file, `<agent dir>/mcp-connections.json`, is the Rust
# release's, read and written the same way:
#   {"version": 1, "connections": {"<connectionId>": {"connectionId", "serviceId",
#    "endpoint", "label", "status": "connected"|"pending"|"error", "createdAt",
#    "updatedAt", "verifiedAt"?, "toolCount"?, "lastError"?, "attemptId"?}}}
# Tokens never live there (they are auth.json's `mcp:<connectionId>`). A
# record's endpoint is the ENDPOINT PIN: an installed connection keeps the
# endpoint it was verified against even when the catalog's URL moves, and a
# service that left the catalog keeps a definition pinned from its record.
# A record whose connectionId is not its serviceId is another account of
# the service (`acme-2`): its own dispatchable connection with its own
# credential. A file that does not parse whole is empty; a record that
# parses but is incomplete is dropped. Writes are a locked
# read-modify-write and an owner-only atomic replace.

(import ./std/json :as json)
(import ./locked_file :as locked-file)
(import ./auth :as auth)
(use ./std/deadline)

(def file-name "The records file in the agent dir." "mcp-connections.json")
(defn path "Where agent dir `dir` keeps its connection records." [dir] (string dir "/" file-name))

(def pinned-hint
  "A card's hint for a connection whose service a validated snapshot no longer defines."
  "This service's catalog source is unavailable; its connection keeps the pinned definition.")

(defn- now-ms [] (math/floor (* 1000 (os/time))))

# ------------------------------------------------------------------
# Records (connection_store.rs)

(def- required-fields [:connectionId :serviceId :endpoint :label :status :createdAt :updatedAt])
(def- field-order [;required-fields :verifiedAt :toolCount :lastError :attemptId])

(defn read-records
  ```The records at `file`, a table of connectionId to record (a struct with
  the file's camelCase keys). A missing or unparseable file, another
  version or a record of the wrong shape leave it empty; an incomplete
  record (an empty id, endpoint or label, a zero time) or one filed under
  another id is dropped.```
  [file]
  (def text (when (os/stat file) (slurp file)))
  (def document (when text (try (json/decode text) ([_] nil))))
  (def connections (when (dictionary? document) (get document :connections {})))
  (cond
    (not (and (dictionary? document) (= 1 (document :version)) (dictionary? connections)
              (all |(index-of $ [:version :connections]) (keys document))
              # Each record deserializes as the Rust record does: every required field, each of its type.
              (all (fn [r]
                     (and (dictionary? r)
                          (all |(string? (r $)) [:connectionId :serviceId :endpoint :label])
                          (index-of (r :status) ["connected" "pending" "error"])
                          (all |(and (number? (r $)) (>= (r $) 0) (= (r $) (math/floor (r $)))) [:createdAt :updatedAt])
                          (all |(or (index-of (r $) [nil :null]) (and (number? (r $)) (>= (r $) 0))) [:verifiedAt :toolCount])
                          (all |(or (index-of (r $) [nil :null]) (string? (r $))) [:lastError :attemptId])))
                   (values connections))))
    @{}
    (tabseq [[id r] :pairs connections
             :let [record (table/to-struct (tabseq [k :in field-order :when (not= :null (r k))] k (r k)))]
             :when (and (= (string id) (record :connectionId))
                        (all |(not (empty? (record $))) [:connectionId :serviceId :endpoint :label])
                        (pos? (record :createdAt)) (pos? (record :updatedAt)))]
      (string id) record)))

(defn render
  ```The records file's text for `records` (a table of id to record): the
  Rust writer's output byte for byte (serde_json's pretty form, two-space
  indent, connections by id, each record's fields in its struct order).```
  [records]
  (def ids (sort (keys records)))
  (def buf @"{\n  \"version\": 1,\n  \"connections\": ")
  (if (empty? ids)
    (buffer/push buf "{}")
    (do
      (buffer/push buf "{\n")
      (eachp [i id] ids
        (def r (records id))
        (def fields (filter |(not (nil? (r $))) field-order))
        (buffer/push buf "    " (json/encode-string id) ": {\n")
        (eachp [j k] fields
          (buffer/push buf "      " (json/encode-string k) ": " (json/encode-string (r k))
                       (if (< j (dec (length fields))) ",\n" "\n")))
        (buffer/push buf "    }" (if (< i (dec (length ids))) ",\n" "\n")))
      (buffer/push buf "  }")))
  (buffer/push buf "\n}")
  (string buf))

(defn- change-records
  "Under the file's lock: read the records, (f records), write them back; returns f's value."
  [file f]
  (locked-file/with-lock file
    (fn []
      (def records (read-records file))
      (def r (f records))
      (locked-file/write-private file (render records))
      r)))

(defn pending-record
  "A fresh pending record for one connection; verification fills the rest."
  [connection-id service-id label endpoint]
  (def now (now-ms))
  {:connectionId connection-id :serviceId service-id :endpoint endpoint :label label
   :status "pending" :createdAt now :updatedAt now})

(defn upsert "Insert or replace one record." [file record]
  (change-records file |(put $ (record :connectionId) record)))

(defn remove "Remove one record entirely (a disconnect keeps nothing behind)." [file connection-id]
  (change-records file |(put $ connection-id nil)))

(defn apply-verify-result
  ```Apply one verification outcome: a fresh install creates the record, and a
  record no login owns is replaced; a stale probe (`still-current` false) or
  a record a pending login owns is left alone. Whether it was committed.```
  [file record still-current]
  (change-records file
                  (fn [records]
                    (def existing (records (record :connectionId)))
                    (when (and still-current (or (nil? existing) (nil? (existing :attemptId))))
                      (put records (record :connectionId) record)
                      true))))

# ------------------------------------------------------------------
# Services, credentials and eligibility (catalog_views.rs)

(defn endpoint
  ```A catalog entry's concrete endpoint: an http or sse transport's URL (an
  http entry with an empty `url` has none); nil for the rest.```
  [e]
  (case (get-in e [:transport :type])
    "http" (unless (empty? (get e :url "")) (get-in e [:transport :url]))
    "sse" (get-in e [:transport :url])
    nil))

(defn uses-oauth? "Whether a service signs in by OAuth (its strategy is oauth or unknown)." [e]
  (truthy? (index-of (get-in e [:auth :strategy]) ["oauth" "unknown"])))

(def- endpoint-url
  (peg/compile ~{:host (+ (* "[" (thru "]")) (some (if-not (set ":/?#@") 1)))
                 :main (* (<- (+ "https" "http")) "://" (<- :host) (opt (* ":" (some (range "09"))))
                          (any (if-not (set "#@") 1)) -1)}))

(defn concrete-oauth-endpoint?
  ```A concrete, safe OAuth endpoint: an absolute https URL (or http on a
  loopback host) without credentials, a fragment or template placeholders.```
  [url]
  (when-let [[scheme host] (and (string? url) (not (string/find "{" url)) (not (string/find "}" url))
                                (peg/match endpoint-url url))]
    (or (= scheme "https") (truthy? (index-of host ["localhost" "127.0.0.1" "[::1]"])))))

(defn paste-credential
  ```The one credential a paste collects for service `e`: {:field :field-ids},
  the required bearer-token or api-key fields when they all name one
  credential (a shared `credentialSet`); nil otherwise.```
  [e]
  (def fields (filter |(and ($ :required) (index-of ($ :kind) ["bearer-token" "api-key"]))
                      (get-in e [:setup :fields] [])))
  (unless (or (empty? fields) (> (length (distinct (map |(or ($ :credentialSet) ($ :id)) fields))) 1))
    {:field (first fields) :field-ids (map |($ :id) fields)}))

(def- field-label-acronyms
  # Tokens that stay uppercase in a derived label: real acronyms, not shouty
  # ids ("DD" is deliberately absent: a branding abbreviation).
  ["api" "aws" "ci" "sdk" "cli" "id"])

(defn field-prompt-label
  ```The human prompt label for credential `field` of service `e`
  (catalog_views.rs `mcp_credential_field_prompt_label`): the service's
  label, then the field id's words without the service's own words, "mcp",
  a leading branding prefix of the service id or a short shouty one; PAT
  reads as personal access token, an acronym upper case, the rest lower
  case (the field's label when no word is left). Display copy only.```
  [e field]
  (defn words [text] (filter |(not (empty? $)) (map string/ascii-lower (string/split " " (peg/replace-all ~(if-not (+ (range "az" "AZ" "09")) 1) " " text)))))
  (def strip @{"mcp" true})
  (each w [;(words (e :server)) ;(words (get e :label ""))] (put strip w true))
  (def service (string/ascii-lower (e :server)))
  (def kept @[])
  (each token (filter |(not (empty? $)) (string/split " " (peg/replace-all ~(set "_-") " " (field :id))))
    (def lower (string/ascii-lower token))
    (unless (or (strip lower)
                (and (empty? kept)
                     (or (string/has-prefix? lower service)
                         (and (<= (length token) 3) (= token (string/ascii-upper token)) (peg/match ~(* (some (range "AZ")) -1) token)
                              (not (index-of lower field-label-acronyms))
                              (string/has-prefix? (string/slice lower 0 1) service)))))
      (array/push kept token)))
  (def noun (if (empty? kept)
              (get field :label "")
              (string/replace-all "token token" "token"
                                  (string/join (map |(cond (= $ "PAT") "personal access token"
                                                           (index-of (string/ascii-lower $) field-label-acronyms) (string/ascii-upper $)
                                                           (string/ascii-lower $))
                                                    kept) " "))))
  (string (get e :label "") " " (string/trim noun)))

(defn pasteable?
  "Whether service `e` takes a pasted token: an endpoint, setup required, exactly one credential."
  [e]
  (and (endpoint e) (= "requires-setup" (get-in e [:setup :status])) (truthy? (paste-credential e))))

(defn fresh-login-allowed?
  ```Whether a fresh OAuth login may discover service `e`: a concrete http
  endpoint, an oauth or unknown strategy, setup ready, and not a definition
  pinned from a record.```
  [e]
  (and (= "http" (get-in e [:transport :type])) (concrete-oauth-endpoint? (endpoint e)) (uses-oauth? e)
       (= "ready" (get-in e [:setup :status])) (not (e :pinnedFromRecord))))

(defn oauth-grant-problem
  ```Why `credential` (an auth.json entry) is not a usable OAuth grant at
  `url`: :missing, :wrong-type, :empty-access, :unbound, :cross-endpoint or
  :expired-no-refresh; nil when it is usable.```
  [credential url]
  (cond
    (not (dictionary? credential)) :missing
    (not= "oauth" (credential "type")) :wrong-type
    (empty? (string (get credential "access" ""))) :empty-access
    (not (string? (credential "endpoint"))) :unbound
    (not= url (credential "endpoint")) :cross-endpoint
    (and (<= (get credential "expires" 0) (now-ms)) (empty? (string (or (credential "refresh") ""))))
    :expired-no-refresh))

(defn static-token-problem
  ```Why `credential` is not a usable pasted token at `url`: :missing,
  :wrong-type, :empty-bearer, :unbound or :cross-endpoint; nil when usable.```
  [credential url]
  (cond
    (not (dictionary? credential)) :missing
    (not= "mcp_static_token" (credential "type")) :wrong-type
    (empty? (string (get credential "bearer" ""))) :empty-bearer
    (not (string? (credential "endpoint"))) :unbound
    (not= url (credential "endpoint")) :cross-endpoint))

(def- conflict-hint
  "This name belongs to a built-in service. Rename or remove the conflicting server settings; saved accounts remain available for removal.")

(defn reserved-ownership
  ```Who owns a legacy built-in's id under the user's settings entry `config`
  for it: :canonical (no shadow, or one that mirrors the built-in),
  :disabled, or [:conflict hint].```
  [e config]
  (cond
    (not (and e (e :legacyBuiltin) config)) :canonical
    (nil? (config :url)) [:conflict conflict-hint]
    (= false (config :enabled)) :disabled
    (and (= (endpoint e) (config :url)) (= true (config :oauth)) (nil? (config :bearerTokenEnvVar))
         (empty? (or (config :headers) {})))
    :canonical
    [:conflict conflict-hint]))

(defn login-eligibility
  ```Whether a fresh login may run for connection `id` of service `e` (no
  user settings for it, not adding an account): {:allowed :endpoint :hint
  :repair}. The ENDPOINT PIN: the connection's own record (connected and
  verified) or its bound OAuth credential proves the endpoint it approved,
  which wins over the catalog's URL (`:repair`).```
  [id e record credential]
  (defn deny [hint] {:allowed false :hint hint :repair false})
  (def bound (when (and (dictionary? credential) (= "oauth" (credential "type"))
                        (not (empty? (string (get credential "access" ""))))
                        (concrete-oauth-endpoint? (credential "endpoint")))
               (credential "endpoint")))
  (def exact (when (and record (= id (record :connectionId)) (= (e :server) (record :serviceId))) record))
  (def verified (when (and exact (= "connected" (exact :status)) (pos? (get exact :verifiedAt 0)))
                  (exact :endpoint)))
  (def repair (if exact
                (or (when (= bound (exact :endpoint)) bound) (when (= verified (exact :endpoint)) verified))
                bound))
  (cond
    (get record :attemptId) (deny "Login in progress. Finish it or remove the account to cancel.")
    (not (uses-oauth? e))
    (deny (or (get-in e [:setup :reason]) "This service does not use automatic OAuth login."))
    (= "requires-setup" (get-in e [:setup :status]))
    (deny (or (get-in e [:setup :reason]) "This service requires setup before OAuth login."))
    (concrete-oauth-endpoint? repair) {:allowed true :endpoint repair :repair true}
    (fresh-login-allowed? e) {:allowed true :endpoint (endpoint e) :repair false}
    (deny (if (e :pinnedFromRecord)
            "The catalog source is unavailable. Only an approved saved account endpoint can be repaired; remove this account or restore its source."
            "This service requires a concrete OAuth endpoint and supported setup before it can be connected."))))

# ------------------------------------------------------------------
# Accounts and their states (catalog_status_views.rs)

(defn- record-driven [record missing-hint]
  (case (get record :status)
    "connected" {:status "connected"}
    "pending" {:status "pending" :hint (record :lastError)}
    "error" {:status "error" :hint (record :lastError)}
    {:status "pending" :hint missing-hint}))

(defn connection-status
  ```The state of connection `id` at `url` from its `credentials` (auth.json)
  and `records`: {:status :hint :login-pending}, status "connected",
  "pending", "error" or "not_connected". `kind` is :oauth or :static-token
  (else the connection has no credential this rule reads).```
  [id url kind credentials records]
  (def record (records id))
  (def credential (get credentials (string "mcp:" id)))
  (cond
    (get record :attemptId)
    {:status "pending" :login-pending true :hint "Login in progress. Finish it or remove the account to cancel."}
    (= kind :oauth)
    (case (oauth-grant-problem credential url)
      nil (record-driven record "Credentials stored; connection verification pending.")
      :unbound {:status "error" :hint "Stored credentials are not bound to this endpoint. Reconnect required."}
      :cross-endpoint {:status "error" :hint "Stored credentials are not bound to this endpoint. Reconnect required."}
      :expired-no-refresh {:status "error" :hint "Stored credentials expired without a refresh token. Reconnect required."}
      (cond
        (and record (= "pending" (record :status)))
        {:status "not_connected" :hint "Account settings kept. Connect to finish setup, or remove the account."}
        record {:status "error" :hint "Stored credentials are missing. Reconnect required."}
        {:status "not_connected"}))
    (= kind :static-token)
    (case (static-token-problem credential url)
      nil (record-driven record "Bearer token present; connection verification pending.")
      :unbound {:status "error" :hint "Stored credentials are not bound to this endpoint. Reconnect required."}
      :cross-endpoint {:status "error" :hint "Stored credentials are not bound to this endpoint. Reconnect required."}
      (if record
        {:status "error" :hint "Stored credentials are missing. Reconnect required."}
        {:status "not_connected"}))
    {:status "not_connected"}))

(defn accounts
  ```Every account of service `e` (its own id first, then the other accounts
  its records name, sorted), each {:connectionId :endpoint :status :hint
  :login-pending :toolCount :verifiedAt}, leaving out an account that is
  not connected and has no record.```
  [e credentials records]
  (when-let [url (endpoint e)]
    (def kind (cond (uses-oauth? e) :oauth (pasteable? e) :static-token))
    (def others (sort (seq [r :in records :when (and (= (r :serviceId) (e :server)) (not= (r :connectionId) (e :server)))]
                        (r :connectionId))))
    (seq [id :in [(e :server) ;others]
          # The endpoint its record or bound credential pins, else the catalog's.
          :let [eligibility (login-eligibility id e (records id) (get credentials (string "mcp:" id)))
                pinned (or (when (and (eligibility :repair) (records id)) (eligibility :endpoint)) url)
                state (connection-status id pinned kind credentials records)]
          :when (or (not= "not_connected" (state :status)) (records id))]
      (merge state {:connectionId id :endpoint pinned
                    :toolCount (get-in records [id :toolCount]) :verifiedAt (get-in records [id :verifiedAt])}))))

# ------------------------------------------------------------------
# Integrations: the catalog's services as dispatchable connections
# (manager_catalog.rs `resolve_integrations_over_catalog`, mod.rs `is_authed`)

(defn generic-name?
  "Whether `name` may be served through the generic kernel API (letters, digits, `_` and `-`, at most 64)."
  [name]
  (truthy? (peg/match ~(* (+ (range "az" "AZ" "09")) (between 0 63 (+ (range "az" "AZ" "09") (set "_-"))) -1) name)))

(defn integrations
  ```The catalog's services that can be dispatched, by connection id: every
  service with an endpoint under its own id, and every other account its
  records name. Each is {:server :label :service (the entry) :config (the
  server settings a session opens it with) :static-token :credential-free
  :blocked (why it never dispatches)}. A connection's URL is the endpoint
  its verified record pins, else the catalog's. A user's `servers` entry for
  a legacy built-in's id never replaces it: it disables it, or blocks it
  when it does not mirror the built-in.```
  [services records servers]
  (def out @{})
  (defn add [id label e]
    (def eligibility (login-eligibility id e (records id) nil))
    (def url (if (and (eligibility :repair) (records id)) (eligibility :endpoint) (endpoint e)))
    (def static-token (pasteable? e))
    (def ownership (reserved-ownership e (get servers (e :server))))
    (def blocked (case ownership :canonical nil :disabled "Disabled in settings." (ownership 1)))
    (put out id {:server id :label label :service e :static-token static-token
                 :credential-free (and (= "none" (get-in e [:auth :strategy])) (= "ready" (get-in e [:setup :status])))
                 :blocked blocked
                 :config (table/to-struct
                           (merge @{:url url}
                                  (if blocked
                                    {:enabled false}
                                    (merge (if (uses-oauth? e) {:oauth true} {})
                                           (if static-token {:credentialSource "static-token"} {})))))}))
  (each e services (when (endpoint e) (add (e :server) (e :label) e)))
  (each r (sort-by |($ :connectionId) (values records))
    (def e (find |(= ($ :server) (r :serviceId)) services))
    (when (and e (endpoint e) (not= (r :connectionId) (r :serviceId)) (nil? (out (r :connectionId))))
      (add (r :connectionId) (string (e :label) " (" (r :connectionId) ")") e)))
  out)

(defn authed?
  ```Whether `integration` may dispatch with `credentials` (auth.json's
  entries): not blocked, and a usable OAuth grant bound to its URL, a usable
  pasted token, or a public no-login service.```
  [integration credentials]
  (def config (integration :config))
  (def credential (get credentials (string "mcp:" (integration :server))))
  (cond
    (or (integration :blocked) (= false (config :enabled))) false
    (config :oauth) (nil? (oauth-grant-problem credential (config :url)))
    (integration :credential-free) true
    (integration :static-token) (nil? (static-token-problem credential (config :url)))
    false))

# ------------------------------------------------------------------
# Verification and the paste install (probe.rs, manager_catalog.rs)

(def probe-timeout "Seconds the verification handshake may take." 15)
(def- max-probe-reply "The most bytes of one handshake reply the probe reads." (* 8 1024 1024))

(defn probe
  ```Verify `token` at `url` with a real handshake through `open` (std/http
  `open`'s shape): initialize, the initialized notification, tools/list.
  [:ok tool-count] or [:error category], the category one of
  "verification-timeout", "http-unauthorized", "network-unreachable",
  "server-rejected-handshake", "http-error", "invalid-response".```
  [open url token]
  (defn post [session body]
    (def res (try (open "POST" url {:headers (merge {"Content-Type" "application/json"
                                                     "Accept" "application/json, text/event-stream"}
                                                    (if (empty? token) {} {"Authorization" (string "Bearer " token)})
                                                    (if session {"mcp-session-id" session} {}))
                                    :body (json/encode body)})
                ([_] (error [:error "network-unreachable"]))))
    (defer ((res :close))
      (def body @"")
      (while (def chunk ((res :next-chunk)))
        (buffer/push body chunk)
        (when (> (length body) max-probe-reply) (error [:error "invalid-response"])))
      (def header (fn [name] (some (fn [[k v]] (when (= (string/ascii-lower k) name) v)) (pairs (res :headers)))))
      (def payload
        (if (string/find "text/event-stream" (or (header "content-type") ""))
          (do (var parsed nil)
            (each line (string/split "\n" body)
              (def line (string/trimr line "\r"))
              (when (string/has-prefix? "data:" line)
                (when-let [v (try (json/decode (string/trim (string/slice line 5))) ([_] nil))] (set parsed v))))
            parsed)
          (try (json/decode body) ([_] nil))))
      [(res :status) (header "mcp-session-id") payload]))
  (defn checked [[status _ payload]]
    (when (index-of status [401 403]) (error [:error "http-unauthorized"]))
    (unless (<= 200 status 299) (error [:error "http-error"]))
    (unless (dictionary? payload) (error [:error "invalid-response"]))
    (when (payload :error) (error [:error "server-rejected-handshake"]))
    payload)
  (def outcome
    (within probe-timeout
            (fn []
              (try
                (let [initialize (post nil {:jsonrpc "2.0" :id 1 :method "initialize"
                                            :params {:protocolVersion "2025-06-18" :capabilities {}
                                                     :clientInfo {:name "prime-agent" :version "mcp-verify"}}})
                      session (initialize 1)]
                  (checked initialize)
                  (when (index-of ((post session {:jsonrpc "2.0" :method "notifications/initialized" :params {}}) 0) [401 403])
                    (error [:error "http-unauthorized"]))
                  (def tools (get-in (checked (post session {:jsonrpc "2.0" :id 2 :method "tools/list" :params {:cursor :null}}))
                                     [:result :tools]))
                  [:ok (if (indexed? tools) (length tools) 0)])
                ([err fib] (if (and (tuple? err) (= :error (first err))) err (propagate err fib)))))))
  (if (= outcome :timed-out) [:error "verification-timeout"] outcome))

(defn install-static-token
  ```Install `token` (pasted) for the pasteable service `e` in agent dir
  `dir`: store it in auth.json bound to the service's endpoint (the pin),
  verify it with `probe` through `open`, and keep the outcome as the
  connection's record, unless the stored credential changed meanwhile.
  {:endpoint :verified :toolCount :error}, error a fixed category.```
  [dir open e token]
  (def token (string/trim (or token "")))
  (when (empty? token) (error "The pasted token is empty."))
  (unless (pasteable? e)
    (errorf "%s does not collect a single credential; it is not pasteable." (e :server)))
  (def id (e :server))
  (def url (endpoint e))
  (def auth-file (auth/auth-path dir))
  (auth/set-credential auth-file (string "mcp:" id) {"type" "mcp_static_token" "bearer" token "endpoint" url})
  (def [outcome value] (probe open url token))
  (def record (merge (pending-record id id (e :label) url)
                     (cond
                       (= outcome :ok) {:status "connected" :verifiedAt (now-ms) :toolCount value}
                       (= value "http-unauthorized") {:status "error" :lastError value}
                       {:lastError value})))
  (def current (get (auth/load auth-file) (string "mcp:" id)))
  (def still-current (and (dictionary? current) (= "mcp_static_token" (current "type"))
                          (= token (current "bearer")) (= url (current "endpoint"))))
  (def file (path dir))
  (if (apply-verify-result file record still-current)
    (let [kept ((read-records file) id)]
      {:endpoint url :verified (= "connected" (get kept :status)) :toolCount (get kept :toolCount)
       :error (get kept :lastError)})
    {:endpoint url :verified false :error "credential-changed"}))

(defn remove-connection
  ```Remove connection `id` in agent dir `dir`: its credential and its record
  (the durable endpoint pin) together. Whether a credential was stored.```
  [dir id]
  (def auth-file (auth/auth-path dir))
  (def stored (not (nil? (get (auth/load auth-file) (string "mcp:" id)))))
  (when stored (auth/remove-credential auth-file (string "mcp:" id)))
  (remove (path dir) id)
  stored)
