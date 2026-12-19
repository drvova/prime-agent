# MCP servers from OMP's config files (agent/omp-config.janet omp-mcp-files) merged with
# $OMP_DATA/mcp.json: OMP's precedence (first file defining a server wins), ${VAR}
# expansion, and credentials written "<prefix>${NAME}" bound natively at startup from the
# same files (credentials.odin), checked in a child host started in a project directory.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-mcp-config-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def root (os/cwd))
(def modules (map |(string root "/" $) (string/split "\n" (string/trim (slurp "agent/MODULES")))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))

(def home (string base "/home"))
(def project (string base "/project"))
(def data (string base "/data"))

(defer (remove-tree base)
  (each dir [base home (string home "/.omp") (string home "/.omp/agent") project (string project "/.omp") data]
    (os/mkdir dir))
  (spit (string home "/.omp/agent/mcp.json")
        (json-encode {:mcpServers {:shared {:url "https://user.example.com/mcp"
                                            :headers {:Authorization "Bearer ${USER_TOKEN}"}}
                                   :user-only {:command "${TOOL_BIN:-/bin/tool}" :args ["--root" "${HOME}"]}}
                      # OMP's user-level lists: the denylist wins, the allowlist re-enables.
                      :disabledServers ["native" "absent"] :enabledServers ["standalone" "native"]}))
  (spit (string project "/.omp/mcp.json")
        (json-encode {:mcpServers {:shared {:type "http" :url "https://${PROJECT_HOST}/mcp"
                                            :headers {:Authorization "Bearer ${PROJECT_TOKEN}" :X-Team "${TEAM}"}}}}))
  (spit (string project "/.mcp.json")
        (json-encode {:mcpServers {:standalone {:url "https://standalone.example.com/mcp" :enabled false
                                                :headers {:X-Api-Key "${STANDALONE_KEY}"}}
                                   :shared {:url "https://standalone.example.com/shared"}}}))
  (spit (string project "/mcp.json") "{ not json")
  (spit (string data "/mcp.json")
        (json-encode {:mcpServers {:native {:url "http://127.0.0.1:9/mcp" :bearerTokenEnvVar "NATIVE_TOKEN"}
                                   :standalone {:url "https://elsewhere.example.com/mcp"}}}))
  (def script (string base "/child.janet"))
  (spit script (string/format ``
(do
(def fail @[])
(defn check [ok what] (unless ok (array/push fail what)))
(def files (native/mcp-config-files))
(check (deep= @[%j %j %j %j %j %j %j] files) (string/format "files %%j" files))
(def mcp (load-mcp-files files :user %j))
(def servers (mcp :servers))
(check (deep= @["native" "shared" "standalone" "user-only"] (mcp-server-names mcp)) (string/format "servers %%j" (mcp-server-names mcp)))
(def shared (servers "shared"))
(check (= "https://${PROJECT_HOST}/mcp" (shared :url)) (string/format "the project's definition wins, unexpanded %%j" shared))
(check (= "mcp:shared" (shared :credential)) "credential named")
(check (deep= {:header "authorization" :prefix "Bearer "} (shared :auth)) (string/format "auth %%j" (shared :auth)))
(check (deep= {"X-Team" "${TEAM}"} (shared :headers)) (string/format "header template %%j" (shared :headers)))
(check (get (credential-info "mcp:shared" "https://project.example.com/other") :bound) "bound to the project's origin")
(check (not (get (credential-info "mcp:shared" "https://user.example.com/mcp") :bound)) "not to the shadowed definition's")
(check (credential-available? "mcp:shared") "the project token is held")
(check (deep= {:header "x-api-key" :prefix ""} ((servers "standalone") :auth)) "standalone key header")
(check (= "https://standalone.example.com/mcp" ((servers "standalone") :url)) "OMP's files before $OMP_DATA's")
(check (get (credential-info "mcp:standalone" "https://standalone.example.com/mcp") :bound) "standalone bound")
(check (get (credential-info "mcp:native" "http://127.0.0.1:9/mcp") :bound) "$OMP_DATA/mcp.json still binds")
(def tool (servers "user-only"))
(check (and (= "${TOOL_BIN:-/bin/tool}" (tool :command)) (deep= @["--root" "${HOME}"] (tool :args))) (string/format "stdio templates %%j" tool))
(each name ["PROJECT_TOKEN" "STANDALONE_KEY" "NATIVE_TOKEN"] (check (nil? (os/getenv name)) (string name " scrubbed")))
(check (not (string/find "secret" (string/format "%%q" mcp))) "no secret in Janet")
(each value ["project.example.com" "core"] (check (not (string/find value (string/format "%%q" mcp))) (string value " expanded in Janet")))
(check ((servers "standalone") :enabled) "enabledServers re-enables an entry's enabled: false")
(check (not ((servers "native") :enabled)) "disabledServers wins")
(check (and ((servers "shared") :enabled) (nil? (servers "absent"))) "others untouched")
(unless (empty? fail) (eprint "failed: " (string/join fail ", ")) (os/exit 1)))
``
    (string project "/.omp/mcp.json") (string project "/.omp/.mcp.json")
    (string home "/.omp/agent/mcp.json") (string home "/.omp/agent/.mcp.json")
    (string project "/mcp.json") (string project "/.mcp.json") (string data "/mcp.json")
    (string home "/.omp/agent/mcp.json")))
  (def env {"PATH" (os/getenv "PATH") "HOME" home "TMPDIR" base "OMP_DATA" data "OMP_ROOT" root
            "USER_TOKEN" "u-secret" "PROJECT_TOKEN" "p-secret" "PROJECT_HOST" "project.example.com"
            "TEAM" "core" "STANDALONE_KEY" "s-secret" "NATIVE_TOKEN" "n-secret"})
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "OMP_BIN") ;modules script]
                      :pe (merge env {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (string (or (:read (proc :err) :all) "")))
  (def status (os/proc-wait proc))
  (unless (= 0 status) (eprint (string out) err))
  (assert (= 0 status) "the child's checks failed")
  (assert (string/find (string "warning: ignoring the malformed MCP config " project "/mcp.json") err) err)
  (print "OMP MCP config fixtures passed"))
