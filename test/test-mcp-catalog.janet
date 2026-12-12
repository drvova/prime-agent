# The MCP service catalog (src/mcp_catalog.janet): ported from pa-core's
# catalog_schema, local_catalog, remote_source, fetch_lane and
# catalog_plugin_views tests.
(use ./harness)
(import ../src/mcp_catalog :as catalog)
(import ../src/mcp_client :as mcp)
(import ../src/mcp_connections :as connections)
(import ../src/session :as session)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-mcp-catalog-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var dirs 0)
(defn fresh-dir [] (def d (string tmp "/" (++ dirs))) (os/mkdir d) d)

(def real (slurp "test/fixtures/mcp/plugins-catalog.v2.json"))

(defn entry [server &opt extra]
  (merge {:server server :service server :label server :url (string "https://" server ".example/mcp") :aliases []
          :transport {:type "http" :url (string "https://" server ".example/mcp")}
          :auth {:strategy "oauth" :clientRegistration "dynamic"} :setup {:status "ready"}
          :verification {:status "unverified"} :legacyBuiltin false :provenance [{:source "prime"}]}
         (or extra {})))

(deftest the-real-sixty-eight-service-payload-parses-sorted
  (def parsed (catalog/parse real))
  (def ids (map |($ :server) (parsed :entries)))
  (is= [2 68 (sort (array ;ids)) @[true true]]
       [(parsed :version) (length ids) ids
        (map (fn [id] ((find |(= ($ :server) id) (parsed :entries)) :legacyBuiltin)) ["linear" "notion"])]))

(deftest one-malformed-entry-rejects-the-whole-file
  (def first-entry (first ((json/decode real) :entries)))
  (def bad (json/encode {:version 2 :counts {}
                         :entries [first-entry (entry "broken-entry" {:url "" :auth {:strategy "none" :clientRegistration "unknown"}})]}))
  (throws (catalog/parse bad) "catalog entry broken-entry: url must equal transport.url (rejected)")
  (throws (catalog/parse (json/encode {:version 2 :counts {} :entries [(entry "a" {:transport {:type "http" :url "https://127.0.0.1/mcp"} :url "https://127.0.0.1/mcp"})]}))
          "must not be a literal loopback"))

(deftest a-local-source-cannot-claim-what-only-prime-asserts
  (def dir (fresh-dir))
  (def path (string dir "/" catalog/local-file))
  (defn local [& entries] (spit path (json/encode {:version 1 :entries entries})) (catalog/read-local path))
  (def mine (entry "mine" {:provenance [{:source "user"}]}))
  (is= [nil "mine"] [(catalog/read-local (string dir "/none.json")) ((first (local mine)) :server)])
  (throws (local (entry "mine")) `local entries may only carry provenance source "user"`)
  (throws (local (merge mine {:verification {:status "metadata-reviewed"}})) "local sources are always unverified")
  (throws (local (merge mine {:server "linear" :service "linear" :url "https://linear.example/mcp"
                              :transport {:type "http" :url "https://linear.example/mcp"}}))
          `collides with the bundled catalog entry for "Linear"`)
  # A refused source is a diagnostic; the built-ins still serve.
  (def resolved (catalog/resolve dir))
  (is= [4 1] [(length (resolved :services)) (length (resolved :diagnostics))]))

(deftest the-refresh-keeps-the-last-good-snapshot
  (def dir (fresh-dir))
  (var answer {:body real :etag "W/1"})
  (def asked @[])
  (def r (catalog/make-refresher dir :fetcher (fn [url etag env] (array/push asked etag) answer)))
  (is= true (catalog/refresh r {"PI_OFFLINE" "0"}))
  (set answer {:body (json/encode {:version 2 :counts {} :entries [(entry "x" {:url ""})]})})
  (is= nil (catalog/refresh r {"PI_OFFLINE" "0"}))
  (set answer {:not-modified true})
  (is= nil (catalog/refresh r {"PI_OFFLINE" "0"}))
  # Another catalog's snapshot is not this one's.
  (is= [68 nil @[nil "W/1" "W/1"] 70]
       [(length (catalog/read-snapshot dir)) (catalog/read-snapshot dir "https://other.example/catalog.json") asked
        (length ((catalog/resolve dir) :services))]))

(deftest historical-locations-read-after-the-primary
  # remote_source.rs: the primary path wins; only when it is unusable do the
  # snapshots beside the agent files and under `catalog/` serve.
  (def dir (fresh-dir))
  (def agent (string dir "/agent"))
  (os/mkdir agent)
  (defn keep-in [d entries]
    (catalog/refresh (catalog/make-refresher d :fetcher
                       (fn [&] {:body (json/encode {:version 2 :counts {} :entries entries})}))
                     {"PI_OFFLINE" "0"}))
  (def none (catalog/read-snapshot agent))
  (keep-in dir [(entry "beside")])
  (def beside (catalog/read-snapshot agent))
  (keep-in agent [(entry "primary")])
  (is= [nil "beside" "primary"]
       [none ((first beside) :server) ((first (catalog/read-snapshot agent)) :server)]))

(deftest the-bundled-snapshot-serves-until-a-kept-one-exists
  # remote_source.rs remote_plugins_snapshot: the kept snapshot, then the
  # bundled asset in the package directory, then nothing.
  (def dir (fresh-dir))
  (def package (fresh-dir))
  (def env {"PI_PACKAGE_DIR" package})
  (def none (catalog/resolve dir env))
  (spit (string package "/" catalog/bundled-file) real)
  (def bundled (catalog/resolve dir env))
  (catalog/refresh (catalog/make-refresher dir :fetcher (fn [&] {:body (json/encode {:version 2 :counts {} :entries [(entry "kept")]})}))
                   {"PI_OFFLINE" "0"})
  (def kept (catalog/resolve dir env))
  (is= @[[4 false] [70 true] [5 true]]
       (map |[(length ($ :services)) ($ :remote)] [none bundled kept])))

(deftest the-catalog-pages-and-searches-connected-first
  (def dir (fresh-dir))
  (catalog/refresh (catalog/make-refresher dir :fetcher (fn [&] {:body real})) {"PI_OFFLINE" "0"})
  (auth/set-credential (string dir "/auth.json") "mcp:notion"
                       {"type" "oauth" "access" "a" "refresh" "r" "expires" 4102444800000 "endpoint" "https://mcp.notion.com/mcp"})
  (connections/upsert (connections/path dir) (merge (connections/pending-record "notion" "notion" "Notion" "https://mcp.notion.com/mcp")
                                                    {:status "connected" :verifiedAt 1700000000000}))
  (def m (mcp/manager (types/make-scope :cwd tmp :env {"PATH" ""} :session-id "t")
                      {:files {:command "files-server"} :off {:command "x" :enabled false}} :agent-dir dir))
  (defn call [operation payload] (mcp/handle m "mcp" {:operation operation :payload payload :seen 0 :lines-seen 0}))
  (def first-page ((call "list_plugins" {:limit 3}) :value))
  (is= [@["files" "notion"] "connected" "3"]
       [(map |($ :serviceId) (take 2 (first-page :plugins))) ((first (first-page :plugins)) :connectionStatus)
        (first-page :nextCursor)])
  (def connected ((call "list_plugins" {:limit 50 :connection-status "connected"}) :value))
  (is= [@["files" "notion"] nil] [(map |($ :serviceId) (connected :plugins)) (connected :nextCursor)])
  (def last-page ((call "list_plugins" {:limit 50 :cursor "50"}) :value))
  (is= [22 nil] [(length (last-page :plugins)) (last-page :nextCursor)])
  (is= "mcp.list_plugins received an invalid cursor" ((call "list_plugins" {:limit 5 :cursor "x"}) :error))
  (is= @["linear"] (map |($ :serviceId) (((call "search_plugins" {:query "LINEAR-APP" :limit 10}) :value) :plugins)))
  # The local service's program is not on the PATH: it needs setup first.
  (def cua (find |(= ($ :serviceId) "cua") (((call "list_plugins" {:limit 200}) :value) :plugins)))
  (is= ["setup_required" false "Install cua-driver first: https://github.com/trycua/cua"]
       [(cua :connectionStatus) (cua :connectable) (cua :setupHint)]))

(deftest a-cell-lists-the-catalog-and-a-server-is-refused
  (def dir (fresh-dir))
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "c1" {:dir dir :create true :cwd tmp :model "faux" :env {"PATH" (os/getenv "PATH")}
                                :script @[{:code `(map |($ :serviceId) ((mcp-list :kind "catalog" :search "slack") :plugins))`}
                                          {:code `(mcp-list "x" :kind "catalog")`}
                                          {:code `(mcp-list :kind "catalog" :search "a" :cursor "1")`}
                                          {:text "done"}]}))
  (defer (session/close s)
    (session/turn st s "go")
    (def results (map |($ :text) (filter |(= ($ :role) :tool) (s :messages))))
    (is (string/has-suffix? `@["slack"]` (results 0)) (results 0))
    (is (string/find `mcp-list: :kind "catalog" takes no server` (results 1)) (results 1))
    (is (string/find "mcp-list: :search takes no :connection-status or :cursor" (results 2)) (results 2))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
