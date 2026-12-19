# User cells (agent/user-cells.janet): OMP's extension point as cells of the one lifecycle and loader.
(def port (or (os/getenv "OMP_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def tmp (string (or (os/getenv "TMPDIR") "/tmp") "/omp-cells-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(defn mkdirs [p]
  (var at "")
  (each part (string/split "/" p) (set at (if (= at "") (if (= part "") "/" part) (string at "/" part))) (os/mkdir at)))
(def home (string tmp "/home"))
(def proj (string tmp "/proj"))
(def user-dir (string home "/.omp/agent/extensions"))
(def project-dir (string proj "/.omp/extensions"))
(defer (remove-tree tmp)
  (mkdirs user-dir)
  (mkdirs (string project-dir "/beta"))
  (spit (string proj "/notes.txt") "one two\nthree\n")
  (def dirs (data-dirs :env {"HOME" home} :cwd proj))

  # alpha (user dir) contributes a host tool, a command, a provider and hooks; beta (a
  # project directory) needs alpha >= 1.0 though it is discovered first.
  (defn alpha-source [version reply]
    (string/format ``
      (def- seen @[])
      (def- conf @{:greeting %j})
      (defcell :alpha :version %j :description "the base"
        :settings [[:greeting :string false "what hello says"]]
        :tools [{:name "hello" :description "Say hello" :params [[:who :string true "whom"]]
                 :run (fn [args] (string (conf :greeting) " " (args :who)))}]
        :start (fn [_ settings] (when-let [g (settings :greeting)] (put conf :greeting g)))
        :commands [{:name "seen" :args "[x]" :description "What the hooks saw" :run (fn [arg info] (string/join seen ","))}]
        :providers [{:id :alpha-api :protocol :openai-chat :endpoint "https://alpha.invalid/v1"}]
        :hooks {:model-request (fn [next request on-event]
                                 (array/push seen "request")
                                 (next (merge request {:system (string (request :system) " +alpha")}) on-event))
                :tool (fn [next call]
                        (array/push seen (call :name))
                        (def result (next call))
                        (merge result {:content [{:type :text :text (string "[alpha] " (get-in result [:content 0 :text]))}]}))})``
      reply version))
  (spit (string user-dir "/alpha.janet") (alpha-source "1.0.0" "hello"))
  (spit (string project-dir "/beta/cell.janet")
        `(defcell :beta :version "0.1" :requires [[:alpha "1.0"]]
           :start (fn [scope settings] (contribute-tool scope {:name "beta" :description "b" :params [] :run (fn [_] "b")})))`)
  (spit (string user-dir "/notes.md") "not a cell")
  (spit (string user-dir "/off.janet") `(defcell :off)`)
  # Refused, each alone: an escape attempt (the capability environment has no slurp), a
  # command name the daemon owns, a version nobody has, and a cell needing a refused one.
  (spit (string user-dir "/escape.janet") `(defcell :escape :description (slurp "/etc/passwd"))`)
  (spit (string user-dir "/thief.janet") `(defcell :thief :commands [{:name "help" :description "mine" :run (fn [_ _] "x")}])`)
  (spit (string user-dir "/greedy.janet") `(defcell :greedy :requires [[:alpha "2"]])`)
  (spit (string user-dir "/follower.janet") `(defcell :follower :requires [:thief])`)
  (spit (string tmp "/extra.janet") `(defcell :extra :hooks {:session-start (fn [next info] (next info))})`)
  (spit (string home "/.omp/agent/config.yml")
        "extensions:\n  - ../extra.janet\ndisabledExtensions:\n  - extension-module:off\ncells:\n  alpha:\n    greeting: hi\n")

  # Discovery: project first, then the user dir, then `extensions:`; disabled ones dropped.
  (def [sources missing] (user-cell-sources dirs (load-settings dirs)))
  (assert (empty? missing))
  (assert (deep= @[["beta" :project] ["alpha" :user] ["escape" :user] ["follower" :user] ["greedy" :user]
                   ["thief" :user] ["extra" :settings]]
                 (map |[($ :name) ($ :origin)] sources)) (string/format "%q" sources))
  (def [only refused] (user-cell-sources dirs (load-settings dirs) :no-extensions true
                                         :extensions [(string user-dir "/off.janet") "nowhere.janet"]))
  (assert (deep= @["off"] (map |($ :name) only)) "--no-extensions keeps only -e paths, unfiltered")
  (assert (string/find "no such extension path" ((first refused) :error)))

  # Registration: everything a cell declares lands; refusals are reported one by one.
  (def registry (standard-registry))
  (def rt (new-runtime registry))
  # The daemon's own commands are the runtime's core cell: a cell cannot take their names.
  (def daemon (new-daemon {:registry registry :runtime rt :sessions-dir tmp}))
  (defn snapshot []
    {:tools (table/clone (rt :tools)) :commands (table/clone (rt :commands))
     :hooks (tabseq [[k v] :pairs (rt :hooks)] k (array/slice v))
     :cells (table/clone (rt :cells))
     # Scopes point back at the runtime: compared by identity.
     :active (tabseq [[id scope] :pairs (rt :active)] id (describe scope))
     :providers (table/clone (registry :providers)) :models (table/clone (registry :models))})
  # An existing cell (as a generation would be) stays untouched by load and unload.
  (declare-cell rt {:id :resident :hooks {:tool (fn [next call] (next call))}})
  (assert (nil? ((start-cell rt :resident) :error)))
  (def before (snapshot))
  (def state (load-cells rt {:dirs dirs}))
  (assert (deep= @[:alpha :beta :extra] (state :order)) "dependencies start first")
  (def refusals (tabseq [r :in (state :refusals)] (or (r :id) (last (string/split "/" (r :path)))) (r :error)))
  (assert (string/find "unknown symbol slurp" (refusals "escape.janet")) (string/format "%q" refusals))
  (assert (string/find "duplicate command /help" (refusals :thief)))
  (assert (string/find "requires alpha >= 2, found 1.0.0" (refusals :greedy)))
  (assert (string/find "requires thief, which did not start" (refusals :follower)))
  (assert (= "hi you" ((((rt :tools) "hello") :run) {:who "you"})) "settings from cells.alpha")
  (assert (get-in registry [:providers :alpha-api]))
  (assert (= 2 (length (get-in rt [:hooks :tool]))))

  # as-macro, which seq, tabseq and when-let expand to, is allowed in the capability
  # environment; it calls nothing a cell's text names.
  (assert (deep= @[2 4] (load-cell-source `(seq [x :in [1 2]] (* 2 x))` [])))
  (each probe [`(as-macro slurp "/etc/passwd")` `(as-macro (fn [] (os/exit 3)))`]
    (assert (not ((protect (load-cell-source probe [])) 0)) probe))

  # Schema, /help and the contract text derive from the declaration.
  (assert (deep= {:type "object" :additionalProperties false :required @[:who]
                  :properties @{:who @{:type :string :description "whom"}}}
                 (contract-schema (((rt :tools) "hello") :params))))
  (def listed (find |(= "seen" ($ :name)) (command-list rt)))
  (assert (deep= {:name "seen" :aliases [] :args "[x]" :description "What the hooks saw" :cell "alpha"} listed)
          (string/format "%q" listed))
  (def help (cell-help rt :alpha))
  (each part ["alpha 1.0.0 - the base" "settings (cells.alpha in config.yml):" "greeting (string) - what hello says"
              "tool hello - Say hello" "command /seen [x] - What the hooks saw" "hooks: model-request, tool"
              "provider alpha-api https://alpha.invalid/v1"]
    (assert (string/find part help) (string part " in\n" help)))
  (assert (string/find "requires: alpha >= 1.0" (cell-help rt :beta)))
  (def report (cells-report rt))
  (assert (and (string/find "Cells (3):" report) (string/find "refused greedy" report)) report)

  # A scripted turn: the model-request hook changes the request, the tool hook the result;
  # a resident hook and the cell's compose.
  (def requests @[])
  (def replies @[{:role :assistant :stop :tool-use :usage (usage)
                  :content [{:type :tool-call :id "c1" :name "hello" :arguments {:who "model"}}]}
                 {:role :assistant :stop :stop :usage (usage) :content [{:type :text :text "done"}]}])
  (def agent @{:context (new-context) :model "m" :budget 4 :runtime rt :system "base"
               :call (fn [request _] (array/push requests request) (def reply (first replies)) (array/remove replies 0) reply)})
  (def result (agent-turn agent "hi"))
  (assert (= :complete (result :status)))
  (assert (all |(= "base +alpha" ($ :system)) requests))
  (def tool-result (find |(= :tool-result (get-in $ [:message :role])) ((agent :context) :history)))
  (assert (= "[alpha] hi model" (get-in tool-result [:message :content 0 :text])))
  (def [seen-command] (find-command "/seen" rt))
  (assert (= "request,hello,request" ((seen-command :run) "" {:session "s"})) "the cell's command runs in the registry")

  # Unload restores the runtime exactly; the resident cell is untouched.
  (assert (empty? (unload-cells rt)))
  (assert (deep= before (snapshot)))
  (assert (nil? (rt :loaded)))

  # Reload after an edit: the new version replaces the old. A broken edit keeps the
  # previous version (and what needs it) running, and says so.
  (load-cells rt {:dirs dirs})
  (spit (string user-dir "/alpha.janet") (alpha-source "1.1.0" "hello again"))
  (reload-cells rt)
  (assert (= "1.1.0" (get-in rt [:cells :alpha :version])))
  (assert (= "hi you" ((((rt :tools) "hello") :run) {:who "you"})) "settings still apply")
  (spit (string user-dir "/alpha.janet") (string "(defcell :alpha :version \"9\"\n :tools [{:name \"hello\""))
  (def kept (reload-cells rt))
  (assert (deep= @[:alpha :beta :extra] (kept :order)) (string/format "%q" (kept :order)))
  (assert (= "1.1.0" (get-in rt [:cells :alpha :version])))
  (assert (string/find "the previous version keeps running" (cells-report rt)))
  (unload-cells rt)
  (assert (deep= before (snapshot)) "unload after a kept version is exact too")
  (spit (string user-dir "/alpha.janet") (alpha-source "1.0.0" "hello"))

  # End to end through the daemon (the scripted fixture model): session-start, input and
  # turn hooks, a cell command, a :worker tool in the session's sandboxed worker, /reload.
  (each f ["escape" "thief" "greedy" "follower"] (os/rm (string user-dir "/" f ".janet")))
  (spit (string user-dir "/word-count.janet") (slurp "examples/cells/word-count.janet"))
  (os/mkdir (string user-dir "/guard"))
  (spit (string user-dir "/guard/cell.janet") (slurp "examples/cells/guard/cell.janet"))
  (spit (string user-dir "/events.janet")
        ``(def- log @[])
          (defcell :events
            :hooks {:session-start (fn [next info] (array/push log (string "start " (info :session))) (next info))
                    :input (fn [next text]
                             (if (string/has-prefix? "shout " text) (next (string/ascii-upper (string/slice text 6))) (next text)))
                    :turn (fn [next prompt] (array/push log "turn") (next prompt))}
            :commands [{:name "events" :description "What happened" :run (fn [_ _] (string/join log ";"))}
                       {:name "ask-model" :description "Asks the model" :run (fn [arg _] {:text "asking" :prompt arg})}
                       {:name "where" :description "The worker's view" :worker `(fs-read "notes.txt")`}])``)
  (def server (os/spawn [(os/getenv "OMP_BIN") "agent/json.janet" "tests/http-server.janet"] :p))
  (defer (do (os/proc-kill server) (os/proc-wait server))
    (var ready false)
    (for attempt 0 200
      (unless ready
        (set ready (= 200 ((http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) :status)))
        (unless ready (os/sleep 0.025))))
    (assert ready "fixture server did not start")
    (define-provider registry {:id :script :protocol :openai-chat :endpoint (string origin "/script")
                               :credential "OMP_TEST_KEY"})
    (load-cells rt {:dirs dirs})
    (defer (daemon-close daemon)
      (defn send-prompt [text]
        (def seen @[])
        (daemon-local daemon {:type "prompt" :session "c" :text text :cwd proj :provider "script" :model "m"}
                      |(array/push seen $))
        (def err (find |(= "error" ($ :type)) seen))
        (assert (nil? err) (string/format "%q" err))
        [(string/join (seq [m :in seen :when (index-of (m :type) ["text" "tool-result"])] (or (m :delta) (m :text))))
         (find |(= "done" ($ :type)) seen)])
      (assert (= "echo: HELLO" ((send-prompt "shout hello") 0)) "the input hook rewrote the prompt")
      (assert (= "start c;turn" ((send-prompt "/events") 0)) "session-start ran once, the turn hook per turn")
      (assert (= "askingecho: hi" ((send-prompt "/ask-model hi") 0)) "a command's :prompt goes to the model")
      (assert (= "one two\nthree\n" ((send-prompt "/where") 0)) "a :worker command reads through the session")
      (def [counted] (send-prompt `CALL:word_count {"path":"notes.txt"}`))
      (assert (string/find "notes.txt: 2 lines, 3 words, 14 bytes" counted) counted)
      (def [guarded] (send-prompt `CALL:bash {"command":"rm -rf /tmp/nothing-here"}`))
      (assert (string/find "Blocked by the guard cell" guarded) guarded)
      (assert (string/find "Blocked this run: 1" ((send-prompt "/guard") 0)))
      (assert (string/find "/guard" ((send-prompt "/help") 0)))
      # /help, the clients' listing (TUI completion) and dispatch all read the one registry:
      # a cell's command comes and goes with its cell on /reload.
      (defn listing []
        (def seen @[])
        (daemon-local daemon {:type "commands" :session "c" :cwd proj} |(array/push seen $))
        ((first seen) :commands))
      (defn completes [prefix]
        (def st (tui-state {:session "c" :provider "script" :model "m"}))
        (put st :commands (listing))
        (tui-key st prefix)
        (map |($ :name) (or (tui-completions st) [])))
      (assert (deep= @["guard"] (completes "/gua")))
      (assert (= "guard" (get (find |(= "guard" ($ :name)) (listing)) :cell)))
      (os/rename (string user-dir "/guard/cell.janet") (string user-dir "/guard/cell.off"))
      (send-prompt "/reload")
      (assert (not (string/find "/guard" ((send-prompt "/help") 0))))
      (assert (nil? (find |(= "guard" ($ :name)) (listing))))
      (assert (empty? (completes "/gua")))
      (assert (= "echo: /guard" ((send-prompt "/guard") 0)) "an unregistered name goes to the model")
      (os/rename (string user-dir "/guard/cell.off") (string user-dir "/guard/cell.janet"))
      (send-prompt "/reload")
      (assert (string/find "/guard" ((send-prompt "/help") 0)))
      (assert (deep= @["guard"] (completes "/gua")))
      (assert (string/find "Blocked this run: 0" ((send-prompt "/guard") 0)) "the reloaded cell starts afresh")
      # /reload unwinds and loads again: a cell removed from disk is gone from the session.
      (os/rm (string user-dir "/word-count.janet"))
      (assert (string/find "Reloaded. Cells (" ((send-prompt "/reload") 0)))
      (def [gone] (send-prompt `CALL:word_count {"path":"notes.txt"}`))
      (assert (string/find "unknown tool word_count" gone) gone)
      (assert (string/find "events" ((send-prompt "/extensions") 0)))))
  (print "User cell fixtures passed"))
