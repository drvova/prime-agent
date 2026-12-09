# `prime-agent mcp <add|list|get|remove>` (pa-cli `mcp_command.rs`): the
# user's MCP servers, kept in the global settings' `mcpServers` and written
# under the settings file's lock; removing or replacing a server drops its
# stored `mcp:<name>` credential from auth.json under that file's lock.

(import ../std/json :as json)
(import ../locked_file :as locked)
(import ../auth :as auth)

(def builtin-catalog "Built-in MCP integrations that reserve their server name." ["linear" "notion"])

(defn valid-server-name?
  "1-64 letters, digits, underscores or hyphens, starting with a letter or digit."
  [name]
  (truthy? (peg/match ~(* (range "az" "AZ" "09") (between 0 63 (+ (range "az" "AZ" "09") (set "_-"))) -1) name)))

(defn- env-name [value option]
  (if (peg/match ~(* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") "_")) -1) value)
    value
    (errorf "%s requires an environment variable name." option)))

(defn validate-http-url
  ```An http(s) URL without embedded credentials, normalized as a browser's
  URL parser prints it (scheme and host lowercased, "/" for an empty
  path); raises otherwise.```
  [value]
  (def m (peg/match ~(* (<- (* (range "az" "AZ") (any (+ (range "az" "AZ" "09") (set "+-."))))) ":" (<- (any 1))) value))
  (unless m (errorf "Invalid MCP URL: %s" value))
  (def [scheme rest] m)
  (unless (index-of scheme ["http" "https"])
    (error "MCP URL must be an http(s) URL without embedded credentials."))
  (def after (string/slice rest (length (first (peg/match ~(<- (any (set "/\\"))) rest)))))
  (def authority (first (peg/match ~(<- (any (if-not (set "/?#") 1))) after)))
  (def host (first (string/split ":" (last (string/split "@" authority)))))
  (when (and (string/find "@" authority) (string/has-prefix? "@" authority))
    (error "MCP URL must be an http(s) URL without embedded credentials."))
  (when (empty? host) (errorf "Invalid MCP URL: %s" value))
  (when (string/find "@" authority) (error "MCP URL must be an http(s) URL without embedded credentials."))
  (def path (string/slice after (length authority)))
  (string scheme "://" (string/ascii-lower authority)
          (if (or (empty? path) (string/has-prefix? "?" path) (string/has-prefix? "#" path)) (string "/" path) path)))

(defn parse-add-args
  ```mcp add's arguments: [name config force], config as the settings entry
  (string keys: "type" "url" "bearerTokenEnvVar" "oauth" or "command"
  "args" "cwd" "env"). Raises with the Rust release's messages.```
  [args]
  (def name (get args 0 ""))
  (unless (valid-server-name? name)
    (error "MCP server names must be 1-64 letters, numbers, underscores, or hyphens and start with a letter or number."))
  (when (index-of name builtin-catalog)
    (errorf "MCP server name \"%s\" is reserved for a built-in integration." name))
  (def sep (index-of "--" args))
  (def options (slice args 1 (or sep (length args))))
  (def command (if sep (slice args (inc sep)) []))
  (def v @{:env @{} :seen @{}})
  (var i 0)
  (while (< i (length options))
    (def o (options i))
    (when (and (not= o "--env") ((v :seen) o)) (errorf "Duplicate MCP add option: %s" o))
    (put (v :seen) o true)
    (if (index-of o ["--oauth" "--force"])
      (do (put v (if (= o "--oauth") :oauth :force) true) (++ i))
      (do
        (unless (index-of o ["--url" "--bearer-token-env-var" "--cwd" "--env"])
          (errorf "Unknown MCP add option: %s" o))
        (def value (get options (inc i)))
        (when (or (nil? value) (empty? value)) (errorf "%s requires a value." o))
        (case o
          "--url" (put v :url value)
          "--bearer-token-env-var" (put v :bearer (env-name value o))
          "--cwd" (put v :cwd value)
          (let [eq (string/find "=" value)]
            (unless (and eq (pos? eq) (< eq (dec (length value))))
              (error "--env must use CHILD=SOURCE, where both sides are environment variable names."))
            (def child (env-name (string/slice value 0 eq) "--env child"))
            (def source (env-name (string/slice value (inc eq)) "--env source"))
            (when (get-in v [:env child]) (errorf "Duplicate child environment variable: %s" child))
            (put-in v [:env child] {"env" source})))
        (+= i 2))))
  (if sep
    (do
      (when (or (v :url) (v :bearer) (v :oauth)) (error "Stdio MCP servers cannot use HTTP options."))
      (when (or (empty? command) (empty? (string/trim (first command)))) (error "A command is required after --."))
      [name (table/to-struct (merge @{"type" "stdio" "command" (first command)}
                                    (if (> (length command) 1) {"args" (slice command 1)} {})
                                    (if (v :cwd) {"cwd" (v :cwd)} {})
                                    (if (empty? (v :env)) {} {"env" (table/to-struct (v :env))})))
       (truthy? (v :force))])
    (do
      (when (or (v :cwd) (not (empty? (v :env)))) (error "--cwd and --env require a stdio command after --."))
      (unless (v :url) (error "Use --url <url> for HTTP or -- <command> [args...] for stdio."))
      (when (and (v :bearer) (v :oauth)) (error "--oauth and --bearer-token-env-var cannot be combined."))
      [name (table/to-struct (merge @{"type" "http" "url" (validate-http-url (v :url))}
                                    (if (v :bearer) {"bearerTokenEnvVar" (v :bearer)} {})
                                    (if (v :oauth) {"oauth" true} {})))
       (truthy? (v :force))])))

(defn- read-servers [dir]
  (def path (string dir "/settings.json"))
  (def settings-doc (if (os/stat path)
                       (try (json/decode (slurp path) :string)
                         ([err] (errorf "parsing settings.json: %s" err)))
                       {}))
  (def servers (when (dictionary? settings-doc) (settings-doc "mcpServers")))
  (if (dictionary? servers) servers {}))

(defn- mutate-settings
  ```Change the global settings document under its lock: (f doc) changes the
  table and returns whether it changed; an unchanged document is not
  rewritten.```
  [dir f]
  (def path (string dir "/settings.json"))
  (locked/make-dirs dir)
  (locked/with-lock path
    (fn []
      (def text (if (os/stat path) (slurp path) "{}"))
      (def settings-doc (try (json/decode text :string)
                 ([err] (errorf "parsing settings.json; settings not saved: %s" err))))
      (unless (dictionary? settings-doc) (error "settings.json must contain a JSON object"))
      (def t (merge @{} settings-doc))
      (when (f t) (locked/write-private path (locked/pretty-json t))))))

(defn- drop-credentials [dir name]
  (unless (index-of name builtin-catalog)
    (def path (auth/auth-path dir))
    (when (get (auth/load path) (string "mcp:" name))
      (auth/remove-credential path (string "mcp:" name)))))

(defn run
  "Run `mcp <args>` for agent dir `dir`; returns the message to print, raises on a failure."
  [args dir]
  (defn need-count [n usage] (unless (= (length args) n) (errorf "Usage: %s" usage)))
  (defn listing [servers name] (string name ": " (get-in servers [name "type"])))
  (defn named [] (let [n (args 1)]
                   (unless (valid-server-name? n)
                     (error "MCP server names must be 1-64 letters, numbers, underscores, or hyphens and start with a letter or number."))
                   n))
  (case (get args 0)
    "list" (do (need-count 1 "mcp list")
             (def servers (read-servers dir))
             (if (empty? servers) "No user-configured MCP servers."
               (string/join (map |(listing servers $) (sort (keys servers))) "\n")))
    "get" (do (need-count 2 "mcp get <name>")
            (def name (named))
            (def servers (read-servers dir))
            (unless (servers name) (errorf "MCP server \"%s\" was not found." name))
            (listing servers name))
    "remove" (do (need-count 2 "mcp remove <name>")
               (def name (named))
               (var removed false)
               (mutate-settings dir (fn [settings-doc]
                                      (def servers (settings-doc "mcpServers"))
                                      (when (and (dictionary? servers) (servers name))
                                        (put settings-doc "mcpServers" (put (merge @{} servers) name nil))
                                        (set removed true))))
               (unless removed (errorf "MCP server \"%s\" was not found." name))
               (drop-credentials dir name)
               (string "Removed MCP server \"" name "\"."))
    "add" (let [[name config force] (parse-add-args (slice args 1))
                replaced (truthy? ((read-servers dir) name))]
            (when (and replaced (not force))
              (errorf "MCP server \"%s\" already exists. Use --force to replace it." name))
            (drop-credentials dir name)
            (mutate-settings dir (fn [settings-doc]
                                   # Older settings saves wrote null for an absent map.
                                   (def servers (let [v (get settings-doc "mcpServers")] (unless (= v :null) v)))
                                   (unless (or (nil? servers) (dictionary? servers))
                                     (error "the mcpServers setting must be a JSON object"))
                                   (put settings-doc "mcpServers" (merge @{} (or servers {}) {name config}))
                                   true))
            (string (if replaced "Replaced" "Added") " MCP server \"" name "\"."))
    (error "Usage: mcp <add|list|get|remove>.")))
