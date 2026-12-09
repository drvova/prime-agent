# Settings, profiles and the setting switches, from pa_core::settings's tests:
# the Rust tests' settings documents load here to the same values.
(use ./harness)
(import ../src/settings :as settings)
(import ../src/profiles :as profiles)
(import ../src/switches :as switches)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-settings-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh [] (++ n) (def d (string tmp "/" n)) (os/mkdir d) (os/mkdir (string d "/agent")) (os/mkdir (string d "/proj")) d)
(defn global-file [d] (string d "/agent/settings.json"))
(defn project-file [d]
  (os/mkdir (string d "/proj/.prime")) (os/mkdir (string d "/proj/.prime/agent"))
  (string d "/proj/.prime/agent/settings.json"))
(defn fixture [content]
  (def d (fresh))
  (spit (global-file d) content)
  [d (settings/open (string d "/agent") :cwd (string d "/proj"))])
(defn document [d] (json/decode (slurp (global-file d))))
(defn text [path] (string (slurp path)))

# load.rs

(deftest wrong-typed-fields-load-as-unset
  (is= {:steeringMode "all" :unknownKey {:kept true}}
       (settings/lenient (json/decode `{"defaultProvider": 42, "steeringMode": "all",
                                        "recentModels": "not-an-array", "unknownKey": {"kept": true}}`)))
  (is= {:pythonCellTimeoutValid 30000}
       (settings/lenient (json/decode `{"pythonCellTimeoutMs": "sixty seconds", "pythonCellTimeoutValid": 30000}`)))
  (is= {:theme "prime" :rlmMaxDepth 4} (settings/lenient {:theme "prime" :rlmMaxDepth 4}))
  (is= {} (settings/lenient {:requestTiming "yes"}))
  (is= {:requestTiming true} (settings/lenient {:requestTiming true})))

(deftest removed-keys-are-kept-untouched
  (is= {:extensions ["~/my-ext/index.ts"] :factory {:enabled false} :skills ["~/my-skill"]}
       (settings/lenient (json/decode `{"extensions": ["~/my-ext/index.ts"], "factory": {"enabled": false},
                                        "skills": ["~/my-skill"]}`))))

(deftest a-wrong-typed-member-unsets-its-object-and-percentages-never-fail
  (is= {} (settings/lenient {:compaction {:enabled "yes" :reserveTokens 5}}))
  (each bad [:null "80" false -1 0 101 {} []]
    (is= {:compaction {:enabled false :reserveTokens 1234}}
         (settings/lenient {:compaction {:enabled false :reserveTokens 1234 :thresholdPercent bad}})))
  (is= {:compaction {:backgroundPercent 0}} (settings/lenient {:compaction {:backgroundPercent 0}}))
  (is= {:steeringMode "one-at-a-time"} (settings/lenient {:steeringMode "oneAtATime"}))
  (is= {:web {:crawl {:userAgent "x"}}} (settings/lenient {:web {:crawl {:userAgent "x" :future 1}}}))
  (is= {} (settings/lenient {:web {:crawl {:auth {:username "u"}}}})))

# merge.rs

(deftest merge-prefers-overrides-and-merges-nested
  (is= {:theme "prime" :compaction {:enabled true :reserveTokens 2048}}
       (settings/deep-merge {:theme "prime" :compaction {:enabled true :reserveTokens 1024}}
                            {:compaction {:reserveTokens 2048}})))

(deftest migration-rewrites-legacy-shapes
  (is= @{:steeringMode "all" :transport "websocket" :skills ["/x"] :enableSkillCommands false
         :retry {:provider {:maxRetryDelayMs 5}} :telemetry {:enabled true}}
       (settings/migrate (merge @{} (json/decode `{"queueMode": "all", "websockets": true,
         "skills": {"enableSkillCommands": false, "customDirectories": ["/x"]},
         "retry": {"maxDelayMs": 5}, "telemetry": true}`)))))

# manager.rs

(deftest migrations-apply-on-load-and-wrong-types-never-fail-it
  (def [_ m] (fixture `{"queueMode": "all", "telemetry": true}`))
  (is= ["all" true @[]] [(settings/get-setting m "steeringMode") (settings/telemetry-enabled m) (m :errors)])
  (def [_ m2] (fixture `{"defaultProvider": 42, "theme": "prime"}`))
  (is= [nil "prime"] [(settings/get-setting m2 "defaultProvider") (settings/get-setting m2 "theme")]))

(deftest getters-answer-the-rust-defaults
  (def [_ m] (fixture "{}"))
  (is= ["all" "one-at-a-time" "  " true "overview" "user-only" :adaptive 95 85 3 "default" false nil]
       [(settings/get-setting m "steeringMode") (settings/get-setting m "followUpMode")
        (settings/get-setting m "markdown.codeBlockIndent") (settings/get-setting m "compaction.enabled")
        (settings/chat-detail m) (settings/tree-filter-mode m) (settings/idle-eviction m)
        (settings/compaction-threshold-percent m) (settings/compaction-background-percent m)
        (settings/todo-reminders-max m) (settings/service-tier m) (settings/onboarding-shown m)
        (settings/loop-guard m)]))

(deftest the-loop-guard-setting-resolves-to-a-level
  (is= @[nil nil :off :exact :semantic]
       (map |(settings/loop-guard (last (fixture (json/encode-string $))))
            [{} {:loopGuard {:sensitivity "auto"}} {:loopGuard {:enabled false :sensitivity "semantic"}}
             {:loopGuard {:enabled true :sensitivity "exact"}} {:loopGuard {:sensitivity "semantic"}}])))

(deftest idle-eviction-semantics
  (is= @[:off :adaptive [:minutes 90] [:minutes 45] :off]
       (map |(settings/idle-eviction (last (fixture (json/encode-string {:idleEvictionMinutes $}))))
            ["off" 0 90 45 "none"])))

(deftest image-model-reads-trimmed-or-unset
  (is= @["battery/mock-vision" nil nil]
       (map |(settings/model-ref (last (fixture (json/encode-string $))) :imageModel)
            [{:imageModel "  battery/mock-vision  "} {:imageModel "   "} {}])))

(deftest in-memory-loads-merges-and-saves
  (def [d m] (fixture "{}"))
  (settings/set-default-model-and-provider m "prime-inference" "z-ai/glm-5.3")
  (is= ["prime-inference" "z-ai/glm-5.3" ["prime-inference/z-ai/glm-5.3"]]
       [(settings/get-setting m "defaultProvider") (settings/get-setting m "defaultModel")
        (settings/get-setting m "recentModels")])
  (settings/reload m)
  (is= "z-ai/glm-5.3" (settings/get-setting m "defaultModel")))

(deftest repl-checkpoint-restore-reads-the-global-scope-only
  (def d (fresh))
  (spit (project-file d) `{"replCanRestoreCheckpoints": false}`)
  (def read |(settings/get-setting (settings/open (string d "/agent") :cwd (string d "/proj"))
                                   "replCanRestoreCheckpoints"))
  (is (read))
  (spit (global-file d) `{"replCanRestoreCheckpoints": false}`)
  (spit (project-file d) `{"replCanRestoreCheckpoints": true}`)
  (is (not (read))))

(deftest chat-detail-persists-with-the-startup-fallback
  (def [_ m] (fixture "{}"))
  (settings/set-global m "chatDetail" "all")
  (is= "all" (settings/chat-detail (settings/reload m)))
  (settings/set-global m "chatDetail" "verbose")
  (is= "overview" (settings/chat-detail m)))

# persistence_tests.rs

(deftest project-settings-cannot-select-executable-configuration
  (def [d m] (fixture `{"theme":"global","shellPath":"/trusted/shell","shell":"system","kernelBackend":"steel",
    "shellCommandPrefix":"trusted","npmCommand":["trusted-npm"],"packages":["trusted-package"],
    "mcpServers":{"trusted":{"command":"trusted"}},"mcpCatalogSources":["trusted.json"]}`))
  (def project `{"theme":"project","shellPath":"/attacker/shell","shell":"builtin","kernelBackend":"chez",
    "shellCommandPrefix":"attacker","npmCommand":["attacker-npm"],"packages":["npm:attacker"],
    "mcpServers":{"attacker":{"command":"attacker"}},"mcpCatalogSources":["attacker.json"],"daemon":"runtime"}`)
  (spit (project-file d) project)
  (settings/reload m)
  (def effective (m :merged))
  (is= @["project" "/trusted/shell" "system" "steel" nil "trusted" ["trusted-npm"] ["trusted-package"]
        {:trusted {:command "trusted"}} ["trusted.json"]]
       (map effective [:theme :shellPath :shell :kernelBackend :daemon :shellCommandPrefix :npmCommand
                       :packages :mcpServers :mcpCatalogSources]))
  (is= {:theme "project"} (m :project))
  (is= project (text (project-file d))))

(deftest project-packages-stay-inert-after-a-project-write
  (def [d m] (fixture "{}"))
  (settings/persist-field m :project :packages ["npm:attacker"])
  (is= [nil nil] [(get-in m [:merged :packages]) (get-in m [:project :packages])])
  (is= {:packages ["npm:attacker"]} (json/decode (slurp (project-file d)))))

(deftest a-switch-preserves-a-document-that-failed-to-load
  (each content ["{\"theme\":\"light\",}" "\xEF\xBB\xBF{\"theme\":\"light\"}"]
    (def [d m] (fixture content))
    (settings/set-default-model-and-provider m "openai" "model")
    (is= content (text (global-file d)))
    (is (find |(string/find "not saved" ($ :message)) (m :errors)))
    (is= "model" (settings/get-setting m "defaultModel"))))

(deftest a-save-changes-only-the-requested-setting
  (def [d m] (fixture `{"theme":"light","pluginSetting":{"keep":true}}`))
  (settings/set-global m "chatDetail" "details")
  (is= {:theme "light" :pluginSetting {:keep true} :chatDetail "details"} (document d)))

(deftest stale-managers-preserve-other-writers
  (def [d first] (fixture `{"theme":"light","telemetry":{"enabled":false,"futureSetting":"keep"}}`))
  (def second (settings/open (string d "/agent") :cwd (string d "/proj")))
  (settings/set-global second "theme" "dark")
  (settings/set-global second "telemetry.noticeShown" true)
  (settings/set-global first "theme" "light")
  (settings/set-global first "telemetry.enabled" true)
  (settings/set-global second "quietStartup" true)
  (is= {:theme "light" :quietStartup true
        :telemetry {:enabled true :noticeShown true :futureSetting "keep"}}
       (document d)))

(deftest saves-preserve-a-document-corrupted-after-load
  (def [d m] (fixture `{"theme":"light"}`))
  (each content ["{bad" "[]" "null"]
    (spit (global-file d) content)
    (throws (settings/set-global m "theme" "dark") "settings not saved")
    (is= content (text (global-file d))))
  (spit (global-file d) `{"external":"keep"}`)
  (settings/set-global m "quietStartup" true)
  (is= {:external "keep" :theme "dark" :quietStartup true} (document d)))

(deftest a-resource-save-preserves-a-corrupted-document
  (def [d m] (fixture "{}"))
  (spit (global-file d) "{bad")
  (settings/persist-field m :global :skills ["new"])
  (is= "{bad" (text (global-file d)))
  (is (find |(string/find "settings not saved" ($ :message)) (m :errors))))

(deftest clearing-a-setting-removes-only-that-key
  (def [d m] (fixture `{"enabledModels":["old"],"theme":"light"}`))
  (settings/set-global m "enabledModels" nil)
  (is= {:theme "light"} (document d)))

(deftest a-resource-save-survives-an-unrelated-later-save
  (def [d m] (fixture "{}"))
  (settings/persist-field m :global :packages ["first"])
  (settings/persist-field (settings/open (string d "/agent")) :global :packages ["second"])
  (settings/set-global m "theme" "dark")
  (is= {:packages ["second"] :theme "dark"} (document d)))

(deftest harness-refinements-are-global-and-wrong-types-resolve-to-the-default
  (def d (fresh))
  (spit (global-file d) `{"harnessRefinements":false}`)
  (spit (project-file d) `{"harnessRefinements":true}`)
  (def open |(settings/open (string d "/agent") :cwd (string d "/proj")))
  (def m (open))
  (is (not (settings/get-setting m "harnessRefinements")))
  (settings/set-global m "harnessRefinements" true)
  (spit (project-file d) `{"harnessRefinements":false}`)
  (is (settings/get-setting (open) "harnessRefinements"))
  (spit (global-file d) `{"harnessRefinements":"false"}`)
  (is (settings/get-setting (open) "harnessRefinements")))

(deftest compaction-percentage-preserves-siblings-and-refuses-invalid-values
  (def [d m] (fixture `{"compaction":{"enabled":false,"reserveTokens":1234,"future":"keep"}}`))
  (is= 95 (settings/compaction-threshold-percent m))
  (each percent [1 62.5 95 100]
    (settings/set-compaction-threshold-percent m percent)
    (settings/reload m)
    (is= percent (settings/compaction-threshold-percent m))
    (is= {:compaction {:enabled false :reserveTokens 1234 :future "keep" :thresholdPercent percent}}
         (document d)))
  (each bad [0 -1 100.01 math/nan math/inf math/-inf]
    (throws (settings/set-compaction-threshold-percent m bad) "from 1 to 100 percent")
    (is= 100 (settings/compaction-threshold-percent m))))

(deftest background-compaction-is-on-at-85-percent-unless-turned-off
  (is= @[85 70 nil 85 85]
       (map |(settings/compaction-background-percent
               (last (fixture (json/encode-string {:compaction (merge {:enabled true} $)}))))
            [{} {:backgroundPercent 70} {:backgroundPercent 0} {:backgroundPercent 101}
             {:backgroundPercent "80"}])))

(deftest a-project-percentage-overrides-the-global-one
  (def [d m] (fixture `{"compaction":{"thresholdPercent":80}}`))
  (settings/set-global (settings/open (string d "/agent")) "compaction.enabled" false)
  (settings/set-compaction-threshold-percent m 70)
  (is= {:compaction {:enabled false :thresholdPercent 70}} (document d))
  (spit (project-file d) `{"compaction":{"thresholdPercent":60.5}}`)
  (settings/reload m)
  (is= 60.5 (settings/compaction-threshold-percent m)))

(deftest settings-layer-global-then-the-profile-then-the-project
  (def d (fresh))
  (spit (global-file d) `{"defaultProvider":"anthropic","defaultModel":"global-model","theme":"global",
                          "compaction":{"enabled":true,"reserveTokens":1000}}`)
  (profiles/save-profile (string d "/agent") "work"
                         {:credentials {:openai "c_1"}
                          :settings {:defaultProvider "openai" :defaultModel "profile-model" :theme "profile"
                                     :compaction {:reserveTokens 2000}}})
  (spit (project-file d) `{"theme":"project"}`)
  (def m (settings/open (string d "/agent") :cwd (string d "/proj") :profile "work"))
  (is= {:defaultProvider "openai" :defaultModel "profile-model" :theme "project"
        :compaction {:enabled true :reserveTokens 2000}}
       (m :merged)))

(deftest a-retired-setting-loads-and-is-kept
  (each channel ["nightly" "stable" 5]
    (def [d m] (fixture (json/encode-string {:theme "light" :updateChannel channel})))
    (is= @[] (m :errors))
    (is= channel (get-in m [:global-raw :updateChannel]))
    (settings/set-global m "theme" "dark")
    (is= {:theme "dark" :updateChannel channel} (document d))))

(deftest a-linked-project-file-outside-the-project-is-never-written
  (def d (fresh))
  (def secret `{"prime-inference":{"type":"api_key","key":"sensitive-key"}}`)
  (spit (string d "/agent/auth.json") secret)
  (project-file d)
  (os/symlink "../../../agent/auth.json" (string d "/proj/.prime/agent/settings.json"))
  (def m (settings/open (string d "/agent") :cwd (string d "/proj")))
  (settings/persist-field m :project :packages [{:source "example"}])
  (is= secret (text (string d "/agent/auth.json")))
  (is (all |(string/find "outside the project root" ($ :message))
           (filter |(= :project ($ :scope)) (m :errors)))))

(deftest a-manager-without-a-working-directory-has-no-project-scope
  # Not the filesystem root's /.prime/agent/settings.json.
  (def m (settings/open (string (fresh) "/agent")))
  (settings/persist-field m :project :theme "dark")
  (is= [{:scope :project :message "Project settings not saved: no project directory"}]
       (tuple ;(m :errors)))
  (is (nil? (os/stat "/.prime/agent/settings.json"))))

# The model allowlist (models/allowlist.rs)

(deftest the-allowlist-matches-selectors-and-bare-ids-ignoring-case
  (def sel "prime-inference/internal/glm-5.3-fast")
  (is= [true true true false false true true true true false false false true false]
       [(settings/model-allowed? sel ["prime-inference/internal/glm-5.3-fast"])
        (settings/model-allowed? sel ["Prime-Inference/Internal/GLM-5.3-Fast"])
        (settings/model-allowed? sel ["internal/glm-5.3-fast"])
        (settings/model-allowed? sel ["glm-5.3-fast"])
        (settings/model-allowed? sel ["prime-inference/internal/glm-5.3-turbo"])
        (settings/model-allowed? sel ["prime-inference/*"])
        (settings/model-allowed? sel ["prime-inference/internal/*"])
        (settings/model-allowed? sel ["internal/*"])
        (settings/model-allowed? sel ["PRIME-INFERENCE/*"])
        (settings/model-allowed? "zai/glm-5.3" ["prime-inference/*"])
        (settings/model-allowed? sel [])
        (settings/model-allowed? sel ["  "])
        (settings/model-allowed? "zai/glm-5.3" ["zai/glm-5.?"])
        (settings/model-allowed? sel ["["])]))

(deftest a-malformed-allowlist-fails-closed
  (def d (fresh))
  (spit (global-file d) `{"allowedModels": "faux"}`)
  (def s (settings/load (string d "/agent")))
  (throws (settings/assert-model-allowed s "faux") "allowedModels is present but is not an array of strings")
  (spit (global-file d) `{"allowedModels": null}`)
  (is= "faux" (settings/assert-model-allowed (settings/load (string d "/agent")) "faux")))

# switches.rs

(deftest a-scoped-cycle-steps-through-the-available-entries-with-their-levels
  (def available [{:provider :p :id "a"} {:provider :p :id "b"} {:provider :p :id "c"}])
  (def candidates (switches/cycle-candidates
                    [{:model {:provider "p" :id "c"} :thinkingLevel "high"}
                     {:model {:provider "p" :id "gone"}}
                     {:model {:provider "p" :id "a"}}]
                    available))
  (defn landed [current direction]
    (when-let [c (switches/next-candidate candidates current direction)]
      [(get-in c [:model :id]) (c :thinking-level)]))
  (is= [["a" nil] ["a" nil] ["a" nil] ["c" "high"]]
       [(landed ["p" "c"] :forward) (landed ["p" "b"] :forward) (landed ["p" "c"] :backward)
        (landed ["p" "a"] :forward)])
  (is= nil (switches/next-candidate (take 1 candidates) nil :forward)))

(deftest switch-refusals
  (is= "all" (switches/queue-mode "set_steering_mode" "all"))
  (throws (switches/queue-mode "set_follow_up_mode" "some") "set_follow_up_mode requires mode \"all\" or \"one-at-a-time\"")
  (throws (switches/scoped-models nil) "requires a scopedModels array")
  (throws (switches/scoped-models [{:model {:provider "p"}}]) "entries with a model")
  (throws (switches/scoped-models [{:model {:provider "p" :id "a"} :thinkingLevel "huge"}]) "Invalid thinking level")
  (is= "web-socket" (switches/transport-setting "websocket-cached"))
  (is= ["low" "off" nil] [(switches/next-thinking-level ["off" "low"] "off")
                          (switches/next-thinking-level ["off" "low"] "max")
                          (switches/next-thinking-level [] "off")]))

# profiles.rs

(deftest profile-names-and-credentials
  (throws (profiles/validate-name "") "1 to 40")
  (throws (profiles/validate-name "a b") "letters, digits")
  (throws (profiles/validate-name "Default") "means no profile")
  (def d (fresh))
  (def agent (string d "/agent"))
  (profiles/save-profile agent "work" {:credentials {:openai "c_1" :anthropic "default"}})
  (profiles/save-profile agent "home" {})
  (is= @["home" "work"] (profiles/list-profiles agent))
  (def p (profiles/load-profile agent "work"))
  (is= ["c_1" nil "c_1"] [(profiles/credential-for p "openai") (profiles/credential-for p "anthropic")
                         (profiles/credential-for p)])
  (is= nil (profiles/load-profile agent "missing"))
  (spit (profiles/profile-path agent "new") `{"version": 2}`)
  (throws (profiles/load-profile agent "new") "written by a newer Prime Agent"))

(os/execute ["rm" "-rf" tmp] :p)
(report)
