# `prime-agent reuse` (pa-cli `reuse_command.rs`): which installed skills
# and global harness entries later sessions reuse, and the user's prune of
# the ones they name. The skills are the ones a session in the directory
# sees (src/resources.janet); the ledger, the harness entries and their
# removal are the store's (src/reuse.janet `listing` and `prune`), run by
# the daemon when one answers. After the output, the command reports its
# `agent reuse listing` event, which never delays it.

(import ../resources :as resources)
(import ../settings :as settings)
(import ../skills :as skills)
(import ../reuse :as reuse)
(import ../telemetry :as tm)
(import ./registry :as registry)
(import ./report :as report)
(import ./session_store :as session-store)

(defn parse
  ```The invocation: {:command :list|:prune :keys :cwd :json}, or {:error
  hint} (an empty hint when no subcommand was given).```
  [args]
  (def sub (first args))
  (var json false)
  (var cwd nil)
  (var error nil)
  (def operands @[])
  (var i 1)
  (while (and (nil? error) (< i (length args)))
    (def a (args i))
    (cond
      (= a "--json") (set json true)
      (= a "--cwd") (if-let [v (get args (inc i))] (do (set cwd v) (++ i)) (set error "--cwd requires a directory"))
      (string/has-prefix? "-" a) (set error (string/format "unknown option %j" a))
      (array/push operands a))
    (++ i))
  (cond
    (nil? sub) {:error ""}
    error {:error error}
    (= sub "list") (if (empty? operands) {:command :list :cwd cwd :json json}
                     {:error "Usage: prime-agent reuse list [--cwd <dir>] [--json]"})
    (= sub "prune") (if (empty? operands) {:error "Usage: prime-agent reuse prune <key>... [--cwd <dir>] [--json]"}
                      {:command :prune :keys operands :cwd cwd :json json})
    (let [s (registry/find-suggestion sub (map |(last ($ :path)) (registry/child-specs ["reuse"])))]
      {:error (string "Unknown reuse command: " sub (if s (string " (did you mean \"" s "\"?)") ""))})))

(defn- pad [s width right]
  (def fill (string/repeat " " (max 0 (- width (length s)))))
  (if right (string fill s) (string s fill)))

(defn format-table
  "The listing as the Rust release prints it."
  [rows]
  (string/join
    [;["Counts leave out the session that created each entry."
       (string (pad "standing" 10 false) " " (pad "used/off" 8 true) " " (pad "uses" 6 true) " " (pad "own" 5 true) " "
               (pad "tokens" 6 true) "  " (pad "last used" 24 false) "  key")]
     ;(map |(string (pad ($ :standing) 10 false) " "
                    (pad (string ($ :usedSessions) "/" ($ :offeredSessions)) 8 true) " "
                    (pad (string ($ :uses)) 6 true) " " (pad (string ($ :ownUses)) 5 true) " "
                    (pad (string ($ :promptTokens)) 6 true) "  " (pad (or ($ :lastUsedAt) "never") 24 false) "  "
                    ($ :key) (if ($ :removable) "" "  (not prunable here)"))
           rows)]
    "\n"))

(defn run
  ```Run `reuse <args>` for agent dir `dir` from `cwd` (launch environment
  `env`; `endpoint` where the daemon's files are, session-store/with-store).
  Returns the exit code.```
  [args dir cwd env &named endpoint]
  (def cmd (parse args))
  (when-let [hint (cmd :error)]
    (if (empty? hint) (eprint "Missing reuse command.") (eprint "Error: " hint))
    (eprint "Run `prime-agent help reuse` for usage.")
    (break 1))
  (def cwd (if-let [c (cmd :cwd)] (if (string/has-prefix? "/" c) c (string cwd "/" c)) cwd))
  (def [loaded res] (protect (resources/load (settings/open dir :cwd cwd) :home (get env "HOME" ""))))
  (unless loaded
    (eprint "Error: the skills could not be read: " res)
    (break 1))
  (def own-dir (string (or (os/realpath (string dir "/skills")) (string dir "/skills")) "/"))
  (def listed (map |{:name ($ :name) :kind ($ :kind) :file ($ :file) :base-dir ($ :base-dir)
                     :prompt-bytes (if ($ :disable-model-invocation) 0 (length (skills/inventory-block $)))
                     :removable (string/has-prefix? own-dir (or (os/realpath ($ :file)) ""))}
                   # A shipped skill is the product's surface, not tracked (reuse/mod.rs `tracked`).
                   (filter |(not= "builtin" ($ :source)) (res :skills))))
  (defn listing [] (session-store/with-store dir "reuse.list" {:skills listed} |(reuse/listing $ listed)
                                         :endpoint endpoint))
  (def [ok result]
    (protect
      (case (cmd :command)
        :list {:rows (listing)}
        :prune (let [pruned (session-store/with-store dir "reuse.prune" {:skills listed :keys (cmd :keys)}
                                                      |(reuse/prune $ listed (cmd :keys))
                                                      :endpoint endpoint)]
                 {:pruned pruned :rows (listing)}))))
  (unless ok
    (eprint "Error: " result)
    (break 1))
  (def rows (result :rows))
  (case (cmd :command)
    :list (cond (cmd :json) (report/print-json rows)
                (empty? rows) (print "No installed skills or global harness entries.")
                (print (format-table rows)))
    :prune (if (cmd :json)
             (report/print-json (result :pruned))
             (each p (result :pruned) (print "Removed " (p :key) " (" (p :removed) ")"))))
  (def client (tm/build-client dir env "cli" :cwd cwd))
  (defn count [standing] (length (filter |(= ($ :standing) standing) rows)))
  (tm/track client "agent reuse listing" {:action (string (cmd :command)) :entries (length rows)
                                          :reused (count "reused") :used_once (count "used-once")
                                          :unused (count "unused") :pruned (length (get result :pruned []))})
  (tm/shutdown client)
  0)
