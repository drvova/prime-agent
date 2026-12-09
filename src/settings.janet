# Settings: the global file `<agent dir>/settings.json` and a project's
# `<cwd>/.prime-agent/settings.json`, merged (the project wins, except that
# `allowedModels` is global only: a repository cannot widen what the user
# allows). An unreadable or malformed file is an error naming the file.

(import ./std/json :as json)
(import ./ai/models :as models)

(json/defschema settings-file
  {:defaultModel [:maybe :string]
   :allowedModels [:maybe [:array :string]]
   :autoCompaction [:maybe :boolean]
   :compactionThreshold [:maybe :number]
   :compactionKeepTokens [:maybe :integer]
   :cellTimeout [:maybe :number]
   :maxSteps [:maybe :integer]
   :kernelCellStepBudget [:maybe :integer]
   :catalogUrl [:maybe :string]
   :models [:maybe [:array :any]]
   :checkpoints [:maybe :boolean]
   :shell [:maybe :string]
   :shellPath [:maybe :string]
   :costLimits [:maybe {:perSession [:opt :number] :perDay [:opt :number]}]
   :mcpServers [:maybe [:map [:or {:command :string :args [:opt [:array :string]] :env [:opt [:map :string]]}
                                  {:url :string :headers [:opt [:map :string]]}]]]})

(def defaults
  "The values of settings no file sets."
  {:defaultModel "claude-sonnet-5-5" :autoCompaction true :compactionThreshold 0.8
   :compactionKeepTokens 20000 :cellTimeout 300 :maxSteps 50 :checkpoints true})

(defn read-file
  "One settings file as a struct, {} when it does not exist."
  [path]
  (if-not (os/stat path)
    {}
    (let [v (try (json/decode (slurp path)) ([err] (errorf "settings: %s: %s" path err)))]
      (unless (dictionary? v) (errorf "settings: %s: expected an object" path))
      # Unknown keys are kept for later releases, never refused.
      (def known (table/to-struct (tabseq [[k x] :pairs v :when (get settings-file k)] k x)))
      (when-let [errs (json/validate settings-file known)]
        (errorf "settings: %s: %s" path (string/join errs "; ")))
      (table/to-struct (tabseq [[k x] :pairs known :unless (= x :null)] k x)))))

(defn load
  "The settings for a session in `cwd` under agent dir `dir`."
  [dir &opt cwd]
  (def global (read-file (string dir "/settings.json")))
  (def project (if cwd (read-file (string cwd "/.prime-agent/settings.json")) {}))
  (def merged (merge defaults global project))
  (put (merge merged) :allowedModels (global :allowedModels)))

(defn shell-choice
  ```The shell `bash` runs on, from the global file only: {:kind :builtin},
  or {:kind :system :path program} when `"shell": "system"` says so or
  `shellPath` names a program (unless `"shell": "builtin"` says otherwise).
  The system shell is `shellPath`, else /bin/sh.```
  [dir]
  (def global (read-file (string dir "/settings.json")))
  (def path (global :shellPath))
  (case (global :shell)
    "builtin" {:kind :builtin}
    "system" {:kind :system :path (or path "/bin/sh")}
    nil (if path {:kind :system :path path} {:kind :builtin})
    (errorf "settings: %s/settings.json: shell must be \"builtin\" or \"system\", not %q" dir (global :shell))))

(defn cost-limits
  ```The spending caps, {:per-session dollars :per-day dollars}, read from the
  global file only (a repository cannot raise them); a cap that is not a
  positive number is no cap.```
  [dir]
  (def raw (get (read-file (string dir "/settings.json")) :costLimits {}))
  (defn positive [x] (when (and (number? x) (pos? x) (< x math/inf)) x))
  (table/to-struct @{:per-session (positive (raw :perSession)) :per-day (positive (raw :perDay))}))

(defn register-models
  "Add the settings' extra catalog entries not already known."
  [s]
  (each m (get s :models [])
    (def entry (models/model-spec! (merge m {:provider (keyword (get m :provider ""))})))
    (unless (find |(= ($ :id) (entry :id)) models/catalog) (models/register entry))))

(defn assert-model-allowed
  "Raise unless the settings allow `model-id`."
  [s model-id]
  (models/find-model model-id)
  (when-let [allowed (s :allowedModels)]
    (unless (index-of model-id allowed)
      (errorf "settings: model %s is not in allowedModels (%s)" model-id (string/join allowed ", "))))
  model-id)
