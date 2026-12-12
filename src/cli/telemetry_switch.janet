# `prime-agent telemetry [status|on|off]` (pa-core
# `session_engine/telemetry/status.rs`): what decides whether telemetry is
# on, in precedence order (PI_OFFLINE or DO_NOT_TRACK force it off,
# PRIME_AGENT_TELEMETRY forces either way, then settings
# `telemetry.enabled`, then on by default), the status report, and saving
# the choice in the global settings.

(import ../settings :as settings)
(import ../telemetry/switch :as switch)
(import ./report :as report)

(defn run
  "Run `telemetry [status|on|off]` for agent dir `dir` in `cwd`. Returns the exit code."
  [args dir cwd env]
  (def choice (get args 0 "status"))
  (when (or (> (length args) 1) (not (index-of choice ["status" "on" "off"])))
    (break (report/fail "Usage: prime-agent telemetry [status|on|off]")))
  (def m (settings/open dir :cwd cwd))
  (if (= choice "status")
    (print (switch/status-text dir env cwd))
    (let [enabled (= choice "on")
          before (length (m :errors))]
      (settings/persist-field m :global :telemetry (merge (or (get-in m [:global-raw :telemetry]) {}) {:enabled enabled}))
      (when-let [e (get (m :errors) before)] (break (report/fail (e :message))))
      (def s (switch/live dir env cwd))
      (print (if (= (s :enabled) enabled)
               (if enabled "Telemetry turned on." "Telemetry turned off. Nothing more is sent; unsent events are dropped.")
               (string "Saved telemetry " choice " in settings, but it stays " (if (s :enabled) "on" "off") " ("
                       (if (= (s :source) :settings) "a project setting overrides it" (switch/reason s)) ")."))
             "\n" (switch/status-text dir env cwd))))
  0)
