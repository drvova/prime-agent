# The telemetry on/off switch and its explanation (`pa-core`
# `session_engine/telemetry/status`, `pa-telemetry` `env`): one resolution
# shared by the delivery worker's live gate, the launch paths and the status
# text. PI_OFFLINE or DO_NOT_TRACK turns it off; PRIME_AGENT_TELEMETRY
# forces it either way; then the settings' `telemetry.enabled`; then on.
# The environment is the launch environment, as data.

(import ../settings :as settings)
(import ./install_id :as install-id)
(import ./platform :as platform)

(def switch-vars "The environment variables that decide the switch, in precedence order."
  ["PI_OFFLINE" "DO_NOT_TRACK" "PRIME_AGENT_TELEMETRY"])

(defn parse-bool-override
  "An environment value as a boolean override: true, false, or nil when it says neither."
  [value]
  (when (string? value)
    (def v (string/ascii-lower (string/trim value)))
    (cond (index-of v ["1" "true" "yes" "on"]) true
          (index-of v ["0" "false" "no" "off"]) false)))

(defn settings-choice
  ```The settings' telemetry choice: false when any scope turns it off, true
  when one turns it on, nil when none says.```
  [m]
  (def vs (map |(get-in m [$ :telemetry :enabled]) [:global :project :overrides]))
  (cond (index-of false vs) false (index-of true vs) true))

(defn resolve
  ```The switch for launch environment `env` and settings choice `setting`
  (true, false or nil): {:enabled bool :source :default|:settings|:env :var name}.```
  [env setting]
  (def [offline do-not-track forced] switch-vars)
  (or (some |(when (= true (parse-bool-override (get env $))) {:enabled false :source :env :var $})
            [offline do-not-track])
      (let [f (parse-bool-override (get env forced))]
        (unless (nil? f) {:enabled f :source :env :var forced}))
      (if (nil? setting) {:enabled true :source :default} {:enabled setting :source :settings})))

(defn reason
  "Why the switch is where it is, in words."
  [sw]
  (case (sw :source)
    :default "on by default"
    :settings (if (sw :enabled) "turned on in settings" "turned off in settings")
    :env (if (= (sw :var) "PRIME_AGENT_TELEMETRY")
           (string "forced " (if (sw :enabled) "on" "off") " by PRIME_AGENT_TELEMETRY=" (if (sw :enabled) "1" "0"))
           (string "forced off by " (sw :var)))))

(defn live
  ```The switch of agent dir `dir` (for a session in `cwd`) under launch
  environment `env`, reading the settings now: a change applies at the
  next read, with no restart.```
  [dir env &opt cwd]
  (def m (settings/open dir :cwd cwd))
  (resolve env (settings-choice m)))

(def analytics-endpoint
  "The product analytics endpoint (the TS endpoint and wire format)."
  "https://api.primeintellect.ai/api/v1/agent-analytics/events")

(defn endpoint
  ```Where analytics batches go for launch environment `env`: the
  PRIME_AGENT_TELEMETRY_ENDPOINT override, else `analytics-endpoint` from
  the release binary, else nowhere: a development build sends nowhere, as
  the Rust debug build (pa-core `telemetry/status`).```
  [env]
  (def e (string/trim (get env "PRIME_AGENT_TELEMETRY_ENDPOINT" "")))
  (cond (not (empty? e)) e
        platform/release-build analytics-endpoint))

(defn status-text
  "The `telemetry status` report: on or off and why, where batches go, and the installation id."
  [dir env &opt cwd]
  (def sw (live dir env cwd))
  (string "Telemetry is " (if (sw :enabled) "on" "off") " (" (reason sw) ").\n"
          "Endpoint: " (or (endpoint env) "nowhere (development build)") "\n"
          "Installation id: " (or (install-id/existing-install-id dir) "not created yet")))
