# Re-reading a live session's resources (pa-core
# session_engine/resource_reload.rs and kernel/scheme/skills.rs): the
# skills, prompt templates and context files (AGENTS.md) the session read as
# it opened, read again from disk with the same inputs, as
# `(session-info "reload")` asks.
#
# A reload rebuilds the system prompt's tail with the new skills and context
# files (from the next model call), makes `/skill:<name>` and the command
# catalog read the new lists, and loads the Janet source of the skills that
# are new or whose source changed once the cell that asked has ended, so
# their functions are callable from the next cell. A file that fails makes
# its skill unavailable (its status says why); what it defined before it
# failed stays defined, and so does everything a removed skill defined: the
# kernel cannot take a definition back. A project's own skills are
# markdown only (resources/load), so their code never runs.

(import ./agent :as agent)
(import ./skills :as skills)
(import ./kernel/worker :as worker)

(defn load-sources
  ```Evaluate the Janet source of each skill of `skill-list` in session `s`'s
  kernel whose text differs from what it last evaluated, remembering the
  texts (:skill-sources). Returns [{:name :status :error}] of those it ran.```
  [s skill-list]
  (unless (s :skill-sources) (put s :skill-sources @{}))
  (def evaluated (s :skill-sources))
  (seq [skill :in skill-list
        :when (= :janet (skill :kind))
        :let [text (string/join (map |(string (slurp $)) (skills/janet-source-files (skill :base-dir))) "\n")]
        :unless (= text (evaluated (skill :name)))]
    (put evaluated (skill :name) text)
    (def r (worker/kernel-eval (s :kernel) text :timeout 30))
    {:name (skill :name) :status (r :status) :error (r :error)}))

(defn reload
  ```Reload session `s`'s resources from `read-resources` (fn [] what
  resources/load answers, with the session's inputs). Returns the report
  {:skills-added :skills-removed :skills :prompt-templates :context-files
  :system-prompt-changed :diagnostics}; the changed skills' sources load
  after the running cell (the session's :after-cell).```
  [s read-resources]
  (def res (read-resources))
  (def names |(map (fn [skill] (skill :name)) $))
  (def [before after] [(names (get s :disk-skills [])) (names (res :skills))])
  (def prompt-before (s :system))
  (agent/rebuild-prompt s {:disk-skills (res :skills) :context-files (res :context-files)
                           :custom-prompt (res :system-prompt) :append-prompt (res :append-prompt)})
  (put s :disk-skills (res :skills))
  (put s :prompt-templates (res :prompts))
  (put s :after-cell
       (fn []
         (def loads (load-sources s (res :skills)))
         (put s :skill-loads (array/concat (filter |(not (index-of ($ :name) (map |($ :name) loads))) (s :skill-loads))
                                           loads))))
  (def added (filter |(not (index-of $ before)) after))
  (when-let [f (s :on-fact)] (f "repl.reload" {:added (length added)}))
  {:skills-added added
   :skills-removed (filter |(not (index-of $ after)) before)
   :skills (length (res :skills))
   :prompt-templates (length (res :prompts))
   :context-files (map first (res :context-files))
   :system-prompt-changed (not= prompt-before (s :system))
   :diagnostics (map |($ :message) (res :diagnostics))})
