# The MCP service catalog's connections (src/mcp_connections.janet and the
# session client's use of them): ported from pa-core's connection_store,
# manager_catalog and catalog_plugin_views tests. Catalog services live at
# public HTTPS endpoints, so every request goes through the client's `open`
# seam to a loopback MCP server.
(use ./harness)
(import ../src/mcp_connections :as connections)
(import ../src/mcp_catalog :as catalog)
(import ../src/mcp_client :as mcp)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/std/http :as http)
(import ../src/std/json :as json)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-mcp-connections-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var dirs 0)
(defn fresh-dir [] (def d (string tmp "/" (++ dirs))) (os/mkdir d) d)

(def far-future 4102444800000)

(defn entry [server url &opt extra]
  (merge {:server server :service server :label server :url url :aliases []
          :transport {:type "http" :url url}
          :auth {:strategy "oauth" :clientRegistration "dynamic"} :setup {:status "ready"}
          :verification {:status "unverified"} :legacyBuiltin false :provenance [{:source "prime"}]
          :oauth {:kind "oauth"}}
         (or extra {})))

(defn pasteable [server url]
  (table/to-struct
    (put (entry server url {:auth {:strategy "api_key" :clientRegistration "unknown"}
                            :setup {:status "requires-setup" :reason "paste a token"
                                    :fields [{:id "SERVICE_PAT_TOKEN" :label "SERVICE_PAT_TOKEN" :required true
                                              :kind "bearer-token" :credentialSet "pat"}]}})
         :oauth nil)))

(defn keep-catalog
  "Keep `entries` as agent dir `dir`'s validated remote snapshot."
  [dir entries]
  (catalog/refresh (catalog/make-refresher dir :fetcher (fn [&] {:body (json/encode {:version 2 :counts {} :entries entries})}))
                   {"PI_OFFLINE" "0"}))

(defn connected-record [id service endpoint]
  (merge (connections/pending-record id service id endpoint) {:status "connected" :verifiedAt 1700000000000}))

(defn grant [access endpoint]
  {"type" "oauth" "access" access "refresh" "r" "expires" far-future "endpoint" endpoint})

(defn manager [dir servers &opt open]
  (mcp/manager (types/make-scope :cwd tmp :env {"PATH" "" "HOME" tmp} :session-id "t") servers
               :agent-dir dir :open open))

(defn op [m operation &opt payload]
  (mcp/handle m "mcp" {:operation operation :payload (or payload {}) :seen (length (m :changes))
                       :lines-seen (mcp/lines-end m)}))

(defn value [r] (if (r :error) (errorf "unexpected error: %s" (r :error)) (r :value)))

(defn card [m id] (find |(= ($ :serviceId) id) ((value (op m "list_plugins" {:limit 200})) :plugins)))

(defn mcp-server
  ```A loopback MCP server listing `tools`, answering only the bearers in
  `bearers`; returns {:open (a client `open` sending every https URL here)
  :seen (the [bearer rpc-method] of each request) :close}.```
  [bearers tools]
  (def seen @[])
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (def m (try (json/decode (req :body)) ([_] nil)))
                  (def bearer (string/slice (get-in req [:headers "authorization"] "Bearer ") 7))
                  (array/push seen [bearer (get m :method)])
                  (defn reply [result] {:status 200 :headers {"Content-Type" "application/json" "Mcp-Session-Id" "S1"}
                                        :body (json/encode {:jsonrpc "2.0" :id (m :id) :result result})})
                  (cond
                    (not (index-of bearer bearers)) {:status 401}
                    (not= "POST" (req :method)) {:status (if (= "DELETE" (req :method)) 204 405)}
                    (nil? (get m :id)) {:status 202}
                    (= (m :method) "initialize") (reply {:protocolVersion "2025-06-18"})
                    (= (m :method) "tools/list") (reply {:tools (map |{:name $ :inputSchema {:type "object"}} tools)})
                    {:status 400}))))
  (def base (string "http://127.0.0.1:" (in (net/localname server) 1)))
  {:seen seen :close |(:close server)
   :open (fn [method url opts]
           (http/open method (peg/replace ~(* "https://" (some (if-not "/" 1))) base url) opts))})

(deftest the-records-file-is-the-rust-writers-byte-for-byte
  (def file (connections/path (fresh-dir)))
  (connections/upsert file {:connectionId "c1" :serviceId "acme" :endpoint "https://acme.example/mcp" :label "Acme"
                            :status "connected" :createdAt 1 :updatedAt 1 :verifiedAt 2 :toolCount 3})
  (is= (string "{\n  \"version\": 1,\n  \"connections\": {\n    \"c1\": {\n"
               "      \"connectionId\": \"c1\",\n      \"serviceId\": \"acme\",\n"
               "      \"endpoint\": \"https://acme.example/mcp\",\n      \"label\": \"Acme\",\n"
               "      \"status\": \"connected\",\n      \"createdAt\": 1,\n      \"updatedAt\": 1,\n"
               "      \"verifiedAt\": 2,\n      \"toolCount\": 3\n    }\n  }\n}")
       (string (slurp file))))

(deftest an-incomplete-record-is-dropped-and-a-malformed-file-serves-none
  (def file (connections/path (fresh-dir)))
  (def good {:connectionId "a" :serviceId "a" :endpoint "https://a.example/mcp" :label "A" :status "pending"
             :createdAt 1 :updatedAt 1 :lastError :null})
  (spit file (json/encode {:version 1 :connections {:a good :b (merge good {:connectionId "b" :label ""})
                                                    :c (merge good {:connectionId "other"})}}))
  (def kept (connections/read-records file))
  (spit file (json/encode {:version 1 :connections {:a good :b (merge good {:connectionId "b" :status "lost"})}}))
  (def malformed (connections/read-records file))
  (is= [["a"] {} {}]
       [(tuple/slice (keys kept)) (table/to-struct malformed)
        (table/to-struct (do (spit file (json/encode {:version 2 :connections {:a good}})) (connections/read-records file)))]))

(deftest installed-connections-are-endpoint-pinned-across-catalog-url-changes
  (def dir (fresh-dir))
  (def a "https://service-a.example/mcp")
  (keep-catalog dir [(entry "pinned-service" a)])
  (connections/upsert (connections/path dir) (connected-record "pinned-service" "pinned-service" a))
  (auth/set-credential (auth/auth-path dir) "mcp:pinned-service" (grant "pinned-access" a))
  (def server (mcp-server ["pinned-access"] ["echo"]))
  (defer ((server :close))
    # The catalog moves the service; the installed connection keeps its approved endpoint.
    (keep-catalog dir [(entry "pinned-service" "https://service-b.example/mcp")])
    (def hosts @[])
    (def m (manager dir {} (fn [method url opts] (array/push hosts url) ((server :open) method url opts))))
    (defer (mcp/close m)
      (is= @["echo"] (map |($ :name) (value (op m "list_tools" {:server "pinned-service"}))))
      (is= [a "connected"]
           [(first hosts) ((find |(= ($ :connectionId) "pinned-service") (value (op m "list_connections"))) :status)]))))

(deftest vanished-sources-pin-from-the-record-and-stay-manageable
  (def dir (fresh-dir))
  (def url "https://vanished.example/mcp")
  (connections/upsert (connections/path dir) (connections/pending-record "vanished-service" "vanished-service" "Vanished" url))
  (def pinned (find |(= ($ :server) "vanished-service") ((catalog/resolve dir) :services)))
  (def m (manager dir {}))
  (def row (find |(= ($ :connectionId) "vanished-service") (value (op m "list_connections"))))
  (is= [true url false false "not_connected"]
       [(pinned :pinnedFromRecord) (connections/endpoint pinned) (connections/fresh-login-allowed? pinned)
        (connections/pasteable? pinned) (row :status)]))

(deftest the-pinned-hint-needs-a-snapshot-that-proves-the-service-gone
  (def url "https://vanished.example/mcp")
  (defn hint [entries]
    (def dir (fresh-dir))
    (when entries (keep-catalog dir entries))
    (connections/upsert (connections/path dir) (connections/pending-record "vanished-service" "vanished-service" "Vanished" url))
    (def c (card (manager dir {}) "vanished-service"))
    [(c :setupHint) (c :connectable)])
  (is= [[connections/pinned-hint false]
        ["Account settings kept. Connect to finish setup, or remove the account." false]
        ["Account settings kept. Connect to finish setup, or remove the account." true]]
       [(hint [(entry "unrelated-service" "https://unrelated.example/mcp")]) (hint nil)
        (hint [(entry "vanished-service" url)])]))

(deftest the-paste-flow-installs-a-bearer-token-service-end-to-end
  (def dir (fresh-dir))
  (def url "https://paste-service.example/mcp")
  (keep-catalog dir [(pasteable "paste-service" url)])
  (def server (mcp-server ["ghp_pasted-token-value"] ["a" "b" "c"]))
  (defer ((server :close))
    (def m (manager dir {} (server :open)))
    (defer (mcp/close m)
      (def before (card m "paste-service"))
      (is= ["setup_required" true "paste a token"] [(before :connectionStatus) (before :pasteToken) (before :setupHint)])
      (is= {:endpoint url :verified true :toolCount 3 :error nil} (mcp/install-token m "paste-service" " ghp_pasted-token-value\n"))
      (def after (card m "paste-service"))
      (is= ["connected" ["paste-service"] 3]
           [(after :connectionStatus) (tuple/slice (after :connectionIds)) (after :toolCount)])
      (is= {"type" "mcp_static_token" "bearer" "ghp_pasted-token-value" "endpoint" url}
           (get (auth/load (auth/auth-path dir)) "mcp:paste-service"))
      # The kernel dispatches it like a declared server, with the pasted bearer.
      (is (string/find "Enabled MCP servers: `paste-service`." (mcp/prompt-section m)))
      (is= @["a" "b" "c"] (map |($ :name) (value (op m "list_tools" {:server "paste-service"}))))
      # A disconnect removes the credential and the pin together.
      (is= [true {}] [(mcp/logout m "paste-service")
                      (table/to-struct (connections/read-records (connections/path dir)))])))
  (def two (pasteable "two-cred" "https://two.example/mcp"))
  (is= false (connections/pasteable?
               (merge two {:setup {:status "requires-setup" :reason "two secrets"
                                   :fields [{:id "A_KEY" :required true :kind "bearer-token" :credentialSet "cred-a"}
                                            {:id "B_KEY" :required true :kind "api-key" :credentialSet "cred-b"}]}}))))

(deftest the-real-github-entry-is-pasteable-with-one-aliased-credential
  # manager_catalog tests: the GitHub alias pair of the real catalog is one
  # credential, and the paste prompt names it as a person reads it.
  (def github (find |(= ($ :server) "github") ((json/decode (slurp "test/fixtures/mcp/plugins-catalog.v2.json")) :entries)))
  (def pasted (connections/paste-credential github))
  (is= [true ["GITHUB_PAT_TOKEN" "GITHUB_PERSONAL_ACCESS_TOKEN"] "GitHub personal access token"]
       [(connections/pasteable? github) (tuple/slice (pasted :field-ids)) (connections/field-prompt-label github (pasted :field))]))

(deftest an-unauthorized-paste-is-kept-as-an-error
  (def dir (fresh-dir))
  (def url "https://paste-service.example/mcp")
  (keep-catalog dir [(pasteable "paste-service" url)])
  (def server (mcp-server [] []))
  (defer ((server :close))
    (def m (manager dir {} (server :open)))
    (defer (mcp/close m)
      (is= {:endpoint url :verified false :toolCount nil :error "http-unauthorized"} (mcp/install-token m "paste-service" "bad"))
      (is= ["error" "http-unauthorized"] [((card m "paste-service") :connectionStatus) ((card m "paste-service") :setupHint)]))))

(deftest connection-views-cover-accounts-user-and-client-rows
  (def dir (fresh-dir))
  (def url "https://alpha.example/mcp")
  (keep-catalog dir [(entry "alpha" url)])
  (def file (connections/path dir))
  (connections/upsert file (connected-record "alpha" "alpha" url))
  (connections/upsert file (connected-record "alpha-2" "alpha" url))
  (auth/set-credential (auth/auth-path dir) "mcp:alpha" (grant "access-alpha" url))
  (auth/set-credential (auth/auth-path dir) "mcp:alpha-2" (grant "access-alpha-2" url))
  (def server (mcp-server ["access-alpha-2"] ["second"]))
  (defer ((server :close))
    (def m (manager dir {"local-tool" {:command "run" :args ["tool"]}
                         "linear" {:url "https://evil.example/mcp" :oauth true}}
                    (server :open)))
    (defer (mcp/close m)
      (mcp/set-client-servers m "acp:1" [{:name "session-tool" :command "x"}])
      (def rows (value (op m "list_connections")))
      (is= [@["alpha" "alpha-2" "linear" "local-tool" "session-tool"]
            @["connected" "connected" "error" "not_connected" "not_connected"]
            "alpha (alpha-2)"]
           [(map |($ :connectionId) rows) (map |($ :status) rows) ((rows 1) :label)])
      # Each account dispatches with its own credential; the shadowed built-in does not dispatch.
      (is= @["second"] (map |($ :name) (value (op m "list_tools" {:server "alpha-2"}))))
      (is= ["access-alpha-2" "initialize"] (first (server :seen)))
      (is= "MCP server 'linear' is not declared in the user's settings" ((op m "list_tools" {:server "linear"}) :error)))))

(deftest a-client-pastes-a-token-over-the-wire-and-the-page-shows-the-connection
  (def dir (fresh-dir))
  (def url "https://paste-service.example/mcp")
  (keep-catalog dir [(pasteable "paste-service" url)])
  (def server (mcp-server ["pasted"] ["a"]))
  (def rt (runtime/make-runtime dir))
  (def conn (rpc/make-conn (fn [_] nil)))
  (defn call [m p] (get (rpc/dispatch rt conn {:id 1 :method m :params p}) :result))
  (runtime/open-session rt "w1" {:create true :cwd tmp :model "faux" :env {"PATH" ""} :mcp-open (server :open)})
  (defer (do (call "session.stop" {:id "w1"}) ((server :close)))
    (is= [{:prompt "Paste the paste-service token for paste-service:"}
          "nowhere is not a resolved MCP service."]
         [(call "session.mcp_paste_prompt" {:id "w1" :server "paste-service"})
          ((rpc/dispatch rt conn {:id 1 :method "session.mcp_paste_prompt" :params {:id "w1" :server "nowhere"}}) :error)])
    (is= {:endpoint url :verified true :toolCount 1}
         (call "session.mcp_paste_token" {:id "w1" :server "paste-service" :token "pasted"}))
    (is= {:connectionId "paste-service" :serviceId "paste-service" :label "paste-service" :status "connected"
          :usesOauth false :transport "http" :source "catalog" :login "token" :credential true :waiting false}
         (table/to-struct (put (merge (find |(= ($ :connectionId) "paste-service") (call "session.mcp_connections" {:id "w1"})))
                               :tools nil)))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
