# The system prompt: cache-stable static layers, then one dynamic tail.
#
# The static layers (src/prompts/layers: core, usage, opinionated, then the
# model's additions from the model-prompts rule map) never change between
# sessions of a build that share a model, so a provider's prompt cache keeps
# them; a SYSTEM.md or --system-prompt replaces them as one "custom" layer.
# The tail carries what is particular to this session, in a fixed order:
# project context, the project card, skills inventory, the kernel's own function reference
# (generated from the def-tool declarations, so it cannot drift from the
# code), the harness's stored skills and notes, the environment, the
# session role, and an appended prompt.

(import ./skills :as skills)

(def- layers-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string (string/slice abs 0 (- (length abs) (length "/prompt.janet"))) "/prompts/layers")))

(def static-layers
  "The shipped static layers, [name source text], in prompt order."
  (map |[$ (string "prompts/layers/" $ ".md") (string/trim (slurp (string layers-dir "/" $ ".md")))]
       ["core" "usage" "opinionated"]))

(defn- today []
  (def d (os/date (os/time)))
  (string/format "%04d-%02d-%02d" (d :year) (inc (d :month)) (inc (d :month-day))))

(defn- context-section [files]
  (unless (empty? files)
    (string/join ["# Project Context" "" "Project-specific instructions and guidelines:" ""
                  ;(map (fn [[path content]] (string "## " path "\n\n" content)) files)]
                 "\n")))

(defn- harness-section [info]
  (def names (get info :skills []))
  (def notes (get info :notes []))
  (def parts
    [(unless (empty? names) (string "Skills: " (string/join names ", ")))
     (unless (empty? notes)
       (string "Notes kept from earlier sessions:\n" (string/join (map |(string "- " $) notes) "\n")))])
  (def kept (filter identity parts))
  (unless (empty? kept) (string/join kept "\n\n")))

(def- todo-eager-lines
  {"preferred" "Consider setting a todo list in your first cell, in phases (`(todo [{:phase \"Investigate\" :items [\"...\"]} ...])`), covering the whole request from investigation to verification, with short, specific item texts."
   "always" "Set a todo list in your first cell, together with the first work, in phases (`(todo [{:phase \"Investigate\" :items [\"...\"]} ...])`), covering the whole request from investigation to verification, with short, specific item texts."})

(defn current-host
  ```Where this process's commands run: {:system name :root bool}, root
  when /proc says the process runs as uid 0 (unknown elsewhere: nil).```
  []
  {:system (case (os/which) :linux "Linux" :macos "macOS" :windows "Windows" (string (os/which)))
   :root (when-let [uid (os/stat "/proc/self" :uid)] (zero? uid))})

(defn- host-line
  ```The environment's `Machine:` line: the session is on the user's own
  machine, not in a sandbox, and with what rights its commands run.```
  [host]
  (string "Machine: the user's own computer (" (host :system) "), not a sandbox or container: what a command does, it does to their real system."
          (case (host :root)
            true " This session runs as root: every command has root rights with no `sudo`, so a mistake reaches the whole machine, and files it creates belong to root. Use those rights only for what the task needs."
            false " This session runs with the user's own rights, not as root. A step that needs root is the user's: give them the exact command to run themselves."
            "")))

(defn- role-section [info]
  (def depth (get info :depth (if (= (info :role) :child) 1 0)))
  (string/join
    (filter identity
            [(string "Recursive agent depth: " depth (if (zero? depth) " (root)" " (not root)"))
             (when (zero? depth) (todo-eager-lines (info :todo-eager)))
             (when (= (info :role) :child)
               "You are a sub-agent: do the task you were given, then end the turn with your answer as its message.")])
    "\n"))

(defn build
  ```Assemble the prompt. `info`: {:api-help text :cwd dir :session-id id
  :role :root|:child :depth n :skills [stored skill names] :notes [texts]
  :disk-skills [skills/load-skills skills] :skill-standings {name standing}
  :context-files [[path text]]
  :custom-prompt text :model-extras text :messages-path path
  :append-prompt text :mcp text (the MCP servers' lines) :project-card text
  :host (current-host's) :todo-eager "default"|"preferred"|"always"}. Returns {:text :segments :layers
  :cached-prefix-len}: each segment is {:name :kind (:static or :dynamic)
  :source :text}, :layers the same as [name text] pairs, and the text's
  first :cached-prefix-len bytes are the static layers.```
  [info]
  (def segments @[])
  (defn add [kind name source text]
    (when (and text (not (empty? text)))
      (array/push segments {:name name :kind kind :source source :text text})))
  (if-let [custom (info :custom-prompt)]
    (add :static "custom" "SYSTEM.md or --system-prompt" custom)
    (do
      (each [name source text] static-layers (add :static name source text))
      (add :static "model-prompts" "model_prompts.toml" (info :model-extras))))
  (def prefix (+ (sum (map |(length ($ :text)) segments)) (* 2 (max 0 (dec (length segments))))))
  (add :dynamic "project-context" "AGENTS.md discovery" (context-section (get info :context-files [])))
  (add :dynamic "project-card" "repository manifests and learned commands" (info :project-card))
  (add :dynamic "skills-inventory" "skill discovery"
       (string/trim (skills/format-for-prompt (get info :disk-skills []) (info :skill-standings))))
  (add :dynamic "mcp-servers" "MCP settings" (info :mcp))
  (add :dynamic "kernel-reference" "api-help" (string "Kernel reference:\n" (info :api-help)))
  (add :dynamic "harness" "continual harness" (harness-section info))
  (add :dynamic "environment" "session configuration"
       (string/join [(string "Current date: " (today))
                     (string "Working directory: " (info :cwd))
                     (string "Conversation log: " (or (info :messages-path) "not persisted"))
                     (string "Session: " (info :session-id))
                     ;(if-let [host (info :host)] [(host-line host)] [])]
                    "\n"))
  (add :dynamic "session-role" "RLM recursion state" (role-section info))
  (add :dynamic "appended-prompt" "APPEND_SYSTEM.md or --append-system-prompt" (info :append-prompt))
  {:text (string/join (map |($ :text) segments) "\n\n")
   :segments segments
   :layers (map |[($ :name) ($ :text)] segments)
   :cached-prefix-len prefix})

(defn breakdown-text
  "The `prime-agent prompt` report of a built prompt: its segments by side of the cache boundary, then the prompt."
  [built]
  (defn lines [kind]
    (seq [s :in (built :segments) :when (= kind (s :kind))]
      (string/format "  %-20s %-38s %7d chars" (s :name) (s :source) (length (s :text)))))
  (string/join
    ["# prime-agent system prompt breakdown" ""
     "cached prefix (static layers, byte-stable across sessions):" ;(lines :static)
     "dynamic tail (session-specific, appended after the cached prefix):" ;(lines :dynamic)
     ""
     (string/format "cached prefix: %d of %d total chars; dynamic tail follows"
                    (built :cached-prefix-len) (length (built :text)))
     "" (built :text) ""]
    "\n"))

(defn breakdown-json
  "The `prime-agent prompt --json` report: segments without their text, the prefix length and the prompt."
  [built]
  {:segments (map |{:name ($ :name) :kind ($ :kind) :source ($ :source) :chars (length ($ :text))}
                  (built :segments))
   :cachedPrefixLen (built :cached-prefix-len)
   :prompt (built :text)})
