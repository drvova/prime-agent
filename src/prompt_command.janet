# `prime-agent prompt [--model id] [--cwd dir] [--json]`: the system prompt a
# root session in a directory would get, with its layer breakdown, assembled
# from the same settings, resources and rule map a session reads.

(import ./std/json :as json)
(import ./dsl :as dsl)
(import ./prompt :as prompt)
(import ./settings :as settings)
(import ./resources :as resources)
(import ./model_prompts :as model-prompts)
(import ./kernel/api_help :as api-help)
(import ./engine/session :as engine-session)
(import ./project_card :as project-card)

(def- src-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string/slice abs 0 (- (length abs) (length "/prompt_command.janet")))))

(def usage
  ```Usage: prime-agent prompt [--model <id>] [--cwd <dir>] [--json]

Print the system prompt a root session would get, with each layer's source
and size and the length of the cache-stable prefix. --json prints the
breakdown as JSON.```)

(defn parse-args
  "{:model :cwd :json} from the command's arguments; raises on a bad one, :help for --help."
  [args]
  (def out @{:json false})
  (var i 0)
  (while (< i (length args))
    (def a (args i))
    (case a
      "--json" (put out :json true)
      "--help" (error :help)
      "-h" (error :help)
      (if-let [k ({"--model" :model "--cwd" :cwd} a)]
        (do (when (>= (inc i) (length args)) (errorf "%s requires a value" a))
          (++ i)
          (put out k (args i)))
        (errorf "unknown option %j" a)))
    (++ i))
  (table/to-struct out))

(defn assemble
  ```[built errors]: the prompt for a root session in `cwd` under
  `agent-dir` on `model` (nil: no model's additions), and the rule map's
  errors.```
  [cwd agent-dir model &named home]
  (def m (settings/open agent-dir :cwd cwd))
  (def res (resources/load m :home home))
  (def extras (model-prompts/resolve model agent-dir))
  # The tool modules are named by absolute path, as a kernel's worker loads them.
  (unless (find |(= ":all:.janet" (first $)) module/paths)
    (array/insert module/paths 0 [":all:.janet" :source |(string/has-prefix? "/" $)]))
  (def tools (distinct (mapcat |(dsl/tools-in (require $))
                               [(string src-dir "/kernel/scheduler")
                                ;engine-session/default-tool-modules])))
  [(prompt/build {:api-help (api-help/call tools []) :cwd cwd :session-id "(new session)" :role :root :depth 0
                  :disk-skills (res :skills) :context-files (res :context-files)
                  :custom-prompt (res :system-prompt) :append-prompt (res :append-prompt)
                  :model-extras (extras :extras) :host (prompt/current-host)
                  :project-card (project-card/render (project-card/load (project-card/card cwd agent-dir)))})
   (extras :errors)])

(defn run
  "Run the command; returns the exit code."
  [args cwd agent-dir &named home]
  (match (protect (parse-args args))
    [false :help] (do (print usage) 0)
    [false err] (do (eprint "Error: " err "\nRun `prime-agent prompt --help` for usage.") 1)
    [true parsed]
    (match (protect (assemble (or (parsed :cwd) cwd) agent-dir (parsed :model) :home home))
      [false err] (do (eprint "Error: " err) 1)
      [true [built errors]]
      (do
        (each e errors (eprint "Error: " e))
        (if (parsed :json)
          (print (json/encode (prompt/breakdown-json built)))
          (prin (prompt/breakdown-text built)))
        0))))
