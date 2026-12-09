# `prime-agent telemetry [status|on|off]` (pa-core
# `session_engine/telemetry/status.rs`): what decides whether telemetry is
# on, in precedence order (PI_OFFLINE or DO_NOT_TRACK force it off,
# PRIME_AGENT_TELEMETRY forces either way, then settings
# `telemetry.enabled`, then on by default), the status report, and saving
# the choice in the global settings.

(import ../settings :as settings)
(import ./report :as report)

(defn- bool-override
  "An environment value read as a switch: true, false, or nil when it says neither."
  [v]
  (when (string? v)
    (def t (string/ascii-lower (string/trim v)))
    (cond (index-of t ["1" "true" "yes" "on"]) true
          (index-of t ["0" "false" "no" "off"]) false)))

(defn switch
  ```The switch for launch environment `env` and settings manager `m`:
  {:enabled :reason :by} where :by is :env, :settings or :default.```
  [env m]
  (def setting (let [vs (map |(get-in m [$ :telemetry :enabled]) [:global :project :overrides])]
                 (cond (index-of false vs) false (index-of true vs) true)))
  (def forced (bool-override (get env "PRIME_AGENT_TELEMETRY")))
  (def off-var (find |(= true (bool-override (get env $))) ["PI_OFFLINE" "DO_NOT_TRACK"]))
  (cond
    off-var {:enabled false :by :env :reason (string "forced off by " off-var)}
    (not (nil? forced)) {:enabled forced :by :env
                         :reason (string "forced " (if forced "on" "off") " by PRIME_AGENT_TELEMETRY=" (if forced "1" "0"))}
    (not (nil? setting)) {:enabled setting :by :settings
                          :reason (if setting "turned on in settings" "turned off in settings")}
    {:enabled true :by :default :reason "on by default"}))

(defn status-text
  "The status report: state and why, the endpoint, the installation id."
  [env m]
  (def s (switch env m))
  (string "Telemetry is " (if (s :enabled) "on" "off") " (" (s :reason) ").\n"
          "Endpoint: nowhere (this build has no telemetry sink)\n"
          "Installation id: not created yet"))

(defn run
  "Run `telemetry [status|on|off]` for agent dir `dir` in `cwd`. Returns the exit code."
  [args dir cwd env]
  (def choice (get args 0 "status"))
  (when (or (> (length args) 1) (not (index-of choice ["status" "on" "off"])))
    (break (report/fail "Usage: prime-agent telemetry [status|on|off]")))
  (def m (settings/open dir :cwd cwd))
  (if (= choice "status")
    (print (status-text env m))
    (let [enabled (= choice "on")
          before (length (m :errors))]
      (settings/persist-field m :global :telemetry (merge (or (get-in m [:global-raw :telemetry]) {}) {:enabled enabled}))
      (when-let [e (get (m :errors) before)] (break (report/fail (e :message))))
      (def m2 (settings/open dir :cwd cwd))
      (def s (switch env m2))
      (print (if (= (s :enabled) enabled)
               (if enabled "Telemetry turned on." "Telemetry turned off. Nothing more is sent; unsent events are dropped.")
               (string "Saved telemetry " choice " in settings, but it stays " (if (s :enabled) "on" "off") " ("
                       (if (= (s :by) :settings) "a project setting overrides it" (s :reason)) ")."))
             "\n" (status-text env m2))))
  0)
