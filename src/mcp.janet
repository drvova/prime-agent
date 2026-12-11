# MCP in the kernel: the `mcp-*` functions and each server's namespace.
#
# The MCP client itself (connections, transports, the kept tool catalog,
# logins) lives on the host side of the session (src/mcp_client.janet); a
# cell reaches it through the one host call "mcp", whose reply carries the
# operation's value or error, the `[mcp]` lines the cell prints (a server
# mounted or changed, a subscribed resource that changed), and the
# namespace changes the kernel applies at once.
#
# A namespace is a server's tools as functions, `(server/tool :name value)`:
# each property of the tool's input schema whose name can be a keyword (a
# letter or `_`, then letters, digits, `_` or `-`; at most 64) is an option,
# and an optional leading struct or table carries any argument (keys the
# keywords cannot spell); an option's value wins over the struct's. An option
# the tool does not declare is refused before anything is sent. Names:
# `server/tool`, each part with every character outside ASCII letters,
# digits and `_-!?*+<>=` written as `-`; a tool whose name collides with an
# earlier tool's is left out (`mcp-call` still reaches it). A server the
# settings no longer declare has its functions turned into ones that raise.

(use ./dsl)

(def max-keywords "The most options one namespace function takes." 64)
(def listed-functions "The most functions a mount notice or the prompt names." 40)

(defn symbol-part
  "`name` as one part of a namespace function's name; nil when nothing of it is left."
  [name]
  (def part (string/join (map |(if (or (and (>= $ 48) (<= $ 57)) (and (>= $ 65) (<= $ 90))
                                         (and (>= $ 97) (<= $ 122)) (index-of $ (string/bytes "_-!?*+<>=")))
                                     (string/from-bytes $) "-")
                              (string/bytes name))))
  (when (some |(not= $ (chr "-")) part) part))

(defn- keyword-name? [name]
  (truthy? (peg/match ~(* (+ (range "az" "AZ") "_") (any (+ (range "az" "AZ" "09") (set "_-"))) -1) name)))

(defn functions
  ```The functions of `server`'s namespace from `tools`: one per tool whose
  name keeps a character, the first of colliding names only. Each is
  {:name "server/tool" :tool name :keywords [...] :description text}.```
  [server tools]
  (def prefix (symbol-part server))
  (def out @[])
  (when prefix
    (each t tools
      (when-let [tool (get t :name)
                 part (and (string? tool) (symbol-part tool))]
        (def name (string prefix "/" part))
        (unless (find |(= ($ :name) name) out)
          (def props (get-in t [:inputSchema :properties]))
          (def kws (if (dictionary? props)
                     (take max-keywords (filter keyword-name? (sort (map string (keys props)))))
                     []))
          (array/push out {:name name :tool tool :keywords (tuple/slice kws)
                           :description (let [d (get t :description)] (if (string? d) d ""))})))))
  out)

(defn call-form "How a namespace function is called: `(files/echo :message)`." [f]
  (string "(" (string/join [(f :name) ;(map |(string ":" $) (f :keywords))] " ") ")"))

(defn listed
  "The forms of `fs` (at most `listed-functions`), and how to list the rest."
  [server fs form]
  (def shown (map form (take listed-functions fs)))
  (if (> (length fs) listed-functions)
    [;shown (string/format "and %d more: (mcp-list %j)" (- (length fs) listed-functions) server)]
    shown))

(defn- distance [a b]
  (var row (range (inc (length b))))
  (eachp [i x] a
    (def next-row @[(inc i)])
    (eachp [j y] b
      (array/push next-row (min (+ (row j) (if (= x y) 0 1)) (inc (row (inc j))) (inc (last next-row)))))
    (set row next-row))
  (last row))

(defn undeclared
  ```The refusal of a name `function` does not declare: `noun` is "option" or
  "argument", `written` spells a name; the nearest accepted name is offered
  when it is within a third of the longer name (and always within two edits).```
  [function noun written given accepted]
  (def near (sort (seq [c :in accepted
                        :let [d (distance given c)]
                        :when (<= d (max 2 (div (max (length given) (length c)) 3)))]
                    [d c])))
  (string "unknown " noun " " (written given) "."
          (if (empty? near) "" (string " Did you mean " (written ((first near) 1)) "?"))
          (if (empty? accepted)
            (string " " function " takes no " noun "s")
            (string " " function " accepts " (string/join (map written accepted) " ")))))

# ------------------------------------------------------------------
# Kernel side

(var- apply-changes nil)

(defn unprinted
  ```The [mcp] lines of `told` ({:lines :lines-base}, mcp_client's line log)
  a kernel that has printed `seen` of them has not: {:notice :lines-seen}.
  Lines the log no longer keeps are counted in one line.```
  [told seen]
  (def {:lines lines :lines-base base} told)
  (def missed (- base seen))
  (def shown [;(if (pos? missed) [(string/format "[mcp] %d earlier lines were not kept\n" missed)] [])
              ;(slice lines (max 0 (- seen base)))])
  {:notice (unless (empty? shown) (string/join shown)) :lines-seen (+ base (length lines))})

(defn- operate
  ```Send one operation to the session's MCP client: apply the namespace
  changes and print the lines its reply carries, then return its value or
  raise its error as `who`'s.```
  [ctx who operation payload]
  (def k (ctx :kernel))
  (def r ((ctx :host-call) "mcp" {:operation operation :payload payload :seen (get k :mcp-seen 0)
                                  :lines-seen (get k :mcp-lines-seen 0)}))
  (apply-changes ctx (get r :namespaces []))
  (put k :mcp-seen (r :seen))
  (put k :mcp-lines-seen (r :lines-seen))
  (when-let [n (r :notice)] (prin n))
  (if-let [e (r :error)] (errorf "%s: %s" who e) (r :value)))

(defn- namespace-fn [ctx server f]
  (def name (f :name))
  (fn [& args]
    (def [given pairs] (if (dictionary? (first args)) [(first args) (slice args 1)] [nil args]))
    (when (odd? (length pairs)) (errorf "%s: options come in :name value pairs" name))
    (def arguments (if given (tabseq [[k v] :pairs given] (string k) v) @{}))
    (def seen @{})
    (loop [[k v] :in (partition 2 pairs)]
      (unless (keyword? k) (errorf "%s: expected an option keyword, got %j" name k))
      (unless (index-of (string k) (f :keywords))
        (errorf "%s: %s" name (undeclared name "option" |(string ":" $) (string k) (f :keywords))))
      (when (seen k) (errorf "%s: option %v given twice" name k))
      (put seen k true)
      (put arguments (string k) v))
    (def call (string "(" (string/join [name ;(map |(string/format "%q" $) args)] " ") ")"))
    (def verdict ((ctx :policy) {:tool name :effect :exec :args args :call call}))
    (unless (= verdict true) (error (if (string? verdict) verdict (string "refused: " call))))
    (operate ctx name "call_tool" {:server server :tool (f :tool) :arguments (table/to-struct arguments)
                                   :via "namespace"})))

(defn- retired-fn [server name]
  (fn [& _]
    (errorf "%s: MCP server '%s' is no longer configured; see (mcp-list :kind \"connections\")" name server)))

(set apply-changes
  (fn [ctx changes]
    (def env (get-in ctx [:kernel :env]))
    (def defined (or (get-in ctx [:kernel :mcp-defined])
                     (let [t @{}] (put (ctx :kernel) :mcp-defined t) t)))
    (each [server change tools] changes
      (def before (get defined server []))
      (def now (if (= change :define) (functions server tools) []))
      (each f now
        (put env (symbol (f :name)) @{:value (namespace-fn ctx server f) :doc (string (call-form f) "\n  " (f :description))}))
      (each name before
        (unless (find |(= ($ :name) name) now)
          (put env (symbol name) @{:value (retired-fn server name)})))
      (put defined server (map |($ :name) now)))))

(defn kernel-init
  ```Define the namespaces the session's kept catalog holds, as the kernel
  starts: the first changes of the MCP client's log. A kernel started
  without them (a child's) applies the whole log at its first MCP call.```
  [ctx]
  (def kept (get-in ctx [:extra :mcp-kept] []))
  (apply-changes ctx kept)
  (put (ctx :kernel) :mcp-seen (length kept))
  # A child's kernel prints the lines from its own start.
  (put (ctx :kernel) :mcp-lines-seen (get-in ctx [:extra :mcp-lines-from] 0)))

(defn before-cell
  ```Apply what the MCP client says changed since this kernel's last cell
  (`pre`'s :mcp, mcp_client's between-cells: a server a background listing
  mounted or relisted, a resource that changed) and answer the `[mcp]` lines
  this kernel has not printed, which the cell prints first.```
  [ctx pre]
  (when-let [m (pre :mcp)]
    (def k (ctx :kernel))
    (def changes (m :changes))
    (apply-changes ctx (tuple/slice changes (min (get k :mcp-seen 0) (length changes))))
    (put k :mcp-seen (length changes))
    (def {:notice notice :lines-seen seen} (unprinted m (get k :mcp-lines-seen 0)))
    (put k :mcp-lines-seen seen)
    notice))

# ------------------------------------------------------------------
# Kernel tools

(def- kinds
  [["tools" [:tool :search :limit]] ["resources" [:uri :subscribe :remove]] ["templates" []]
   ["prompts" [:name :arguments]] ["connections" [:timeout-ms]]
   ["catalog" [:search :limit :cursor :connection-status]]])

(def-tool mcp-list
  ```What `server` (or the user's MCP setup) offers, by :kind:
  - "tools" (the default): the server's tools, each {:name :description :inputSchema},
    complete or an error. :tool names one tool. :search finds tools whose name
    or description holds it, in `server` or (without one) in up to 8 configured
    servers: {:tools :searched :unavailable :truncated}, at most :limit (20).
  - "resources": the server's resources; :uri reads one ({:contents}); with
    :subscribe true, subscribe to its updates too (each is an [mcp] line a
    later cell prints); :remove true beside :subscribe ends it.
  - "templates": the server's resource templates.
  - "prompts": the server's prompts; :name renders one with :arguments (a
    struct of strings): {:description :messages}.
  - "connections": without `server`, every configured server and whether it is
    connected; with `server`, open it and list its tools within :timeout-ms
    (10000): [{:server :tools :error}].
  - "catalog" (no server): the supported-service catalog and the user's own
    servers, one page: {:plugins :nextCursor}; more entries exist while
    nextCursor is a string, passed back as :cursor. :connection-status
    filters to "connected" or "not_connected"; :limit defaults to 50. With
    :search, the entries matching it (default 10): {:plugins}.
  An option the kind does not take is refused.```
  {:effect :exec}
  [&opt server :string &named kind [:string "tools"] tool [:maybe :string] search [:maybe :string]
   limit [:maybe :integer] uri [:maybe :string] name [:maybe :string] arguments [:maybe :any]
   subscribe [:maybe :boolean] remove [:maybe :boolean] timeout-ms [:maybe :integer]
   cursor [:maybe :string] connection-status [:maybe :string]]
  (def takes (or (get (from-pairs kinds) kind)
                 (error `mcp-list: :kind is "tools", "resources", "templates", "prompts", "connections" or "catalog"`)))
  (def given {:tool tool :search search :limit limit :uri uri :name name :arguments arguments
              :subscribe subscribe :remove remove :timeout-ms timeout-ms :cursor cursor
              :connection-status connection-status})
  (each [option _] (sort (pairs given))
    (when (and (given option) (not (index-of option takes)))
      (errorf "mcp-list: %v does not apply to :kind %j, %s" option kind
              (if (empty? takes) "which takes no options"
                (string "which takes " (string/join (map |(string/format "%v" $) takes) " "))))))
  (when (and server (= kind "catalog")) (error `mcp-list: :kind "catalog" takes no server`))
  (when (and (not server) (index-of kind ["resources" "templates" "prompts"]))
    (errorf "mcp-list: :kind %j needs a server" kind))
  (defn op [operation payload] (operate ctx "mcp-list" operation payload))
  (case kind
    "tools"
    (cond
      (and tool search) (error "mcp-list: pass :tool or :search, not both")
      (and limit (not search)) (error "mcp-list: :limit bounds a :search")
      search (op "search_tools" {:query search :server server :limit (or limit 20)})
      (not server) (error "mcp-list: name a server, or pass :search")
      tool (op "describe_tool" {:server server :tool tool})
      (op "list_tools" {:server server}))
    "resources"
    (cond
      (and remove (not subscribe)) (error "mcp-list: :remove ends a :subscribe")
      (and subscribe (not uri)) (error "mcp-list: :subscribe names its resource by :uri")
      remove (op "unsubscribe_resource" {:server server :uri uri})
      subscribe (op "subscribe_resource" {:server server :uri uri})
      uri (op "read_resource" {:server server :uri uri})
      (op "list_resources" {:server server}))
    "templates" (op "list_resource_templates" {:server server})
    "prompts"
    (cond
      (and arguments (not name)) (error "mcp-list: :arguments render the prompt :name names")
      name (op "get_prompt" {:server server :name name :arguments (or arguments {})})
      (op "list_prompts" {:server server}))
    "connections"
    (cond
      server (op "status" {:servers [server] :timeout-ms (or timeout-ms 10000)})
      timeout-ms (error "mcp-list: :timeout-ms bounds opening the servers named")
      (op "list_connections" {}))
    "catalog"
    (cond
      (and search (or connection-status cursor)) (error "mcp-list: :search takes no :connection-status or :cursor")
      search (op "search_plugins" {:query search :limit (or limit 10)})
      (op "list_plugins" {:connection-status connection-status :cursor cursor :limit (or limit 50)}))))

(def-tool mcp-call
  ```Call `tool` on `server` with `arguments` (a struct or table; none by
  default) and return its structured content when it has any, else its text,
  else its content blocks, reshaped by the server's `resultTransforms` (the
  user's settings: "parse-json", "html-to-markdown", {"pick": "/pointer"},
  {"maxChars": N}); :raw true returns it as the server sent it, and a
  transform that fails raises naming the server, tool and transform. An
  argument the tool's schema does not list is refused before the call is
  sent; a result the server flags as an error raises. Each server's tools are
  also functions: (server/tool :name value).```
  {:effect :exec}
  [server :string tool :string &opt arguments :any &named raw [:maybe :boolean]]
  (unless (or (nil? arguments) (dictionary? arguments))
    (error "mcp-call: arguments must be a struct or a table"))
  (operate ctx "mcp-call" "call_tool"
           {:server server :tool tool :raw (truthy? raw)
            :arguments (table/to-struct (tabseq [[k v] :pairs (or arguments {})] (string k) v))}))

(def-tool mcp-reload
  ```Close the connection to `server`, or every connection when none is named;
  the next call opens it again with the current settings, and a server the
  settings no longer declare has its functions retired. With :login true,
  start the user's interactive login to `server` and wait for it instead:
  {:server :status :message}, status "logged_in" (usable now), "unavailable"
  (this run cannot show a login: ask the user to run /mcp login <server>) or
  "failed". No credential is returned.```
  {:effect :exec}
  [&opt server :string &named login [:maybe :boolean]]
  (cond
    (and login (not server)) (error "mcp-reload: :login needs the server to log in to")
    login (operate ctx "mcp-reload" "login" {:server server})
    (operate ctx "mcp-reload" "reload" {:server server})))
