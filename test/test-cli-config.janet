# `prime-agent config` (pa-cli `config_command.rs`, pa-core
# `resource_config.rs`, pa-tui `config_selector.rs`): the grouped resources,
# the selector's keys, and the settings entry a toggle writes.

(use ./harness)
(import ../src/std/json :as json)
(import ../src/settings :as settings)
(import ../src/packages :as packages)
(import ../src/tui/keybindings :as kb)
(import ../src/cli/config_command :as config-command)

(def root (string (os/getenv "TMPDIR" "/tmp") "/pa-cli-config-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(def agent (string root "/agent"))
(def proj (string root "/proj"))
(each d [root agent (string agent "/skills") (string agent "/skills/alpha") (string agent "/prompts")
         proj (string proj "/.prime") (string proj "/.prime/agent") (string proj "/.prime/agent/skills")
         (string proj "/.prime/agent/skills/beta")]
  (os/mkdir d))
(spit (string agent "/skills/alpha/SKILL.md") "---\nname: alpha\ndescription: a\n---\nbody\n")
(spit (string proj "/.prime/agent/skills/beta/SKILL.md") "---\nname: beta\ndescription: b\n---\nbody\n")
(spit (string agent "/prompts/review.md") "Review it\n")

(defn- resolved [m] ((packages/resolve m :home (string root "/home")) :all))

(deftest the-resources-are-grouped-by-origin-scope-and-kind
  (def grouped (config-command/groups (resolved (settings/open agent :cwd proj))))
  (is= [["User (~/.prime/agent/)" [["Skills" ["alpha"]] ["Prompts" ["review.md"]]]]
        ["Project (.prime/agent)" [["Skills" ["beta"]]]]]
       (freeze (map |[($ :label) (map (fn [sub] [(sub :label) (map (fn [it] (it :name)) (sub :items))]) ($ :subgroups))] grouped)))
  (def [rows items] (config-command/rows grouped))
  (is= [[:group "User (~/.prime/agent/)"] [:subgroup "Skills"] [:item 0] [:subgroup "Prompts"] [:item 1]
        [:group "Project (.prime/agent)"] [:subgroup "Skills"] [:item 2]]
       (freeze rows)))

(deftest the-selector-filters-toggles-and-closes
  (def [rows items] (config-command/rows (config-command/groups (resolved (settings/open agent :cwd proj)))))
  (def s (config-command/selector rows items))
  (def km (kb/keymap))
  (is= 2 (s :selected))
  (is= nil (config-command/handle-key s km "down"))
  (is= 4 (s :selected))
  # Typing filters to the matching items and their headers.
  (each k ["b" "e" "t"] (config-command/handle-key s km k))
  (is= [5 6 7] (freeze (s :filtered)))
  (def [tag it enabled] (config-command/handle-key s km " "))
  (is= [:toggle "beta" false] [tag (it :name) enabled])
  (def frame (map |(string/join (map first $)) (config-command/render s km 40)))
  (is= @["" "  Resource Configuration" "" (string/repeat "─" 40) " > bet▏" (string/repeat "─" 40)
         "  Project (.prime/agent)" "    Skills" "› [ ] beta                        Skills" "" "Up move · Space toggle · Esc close"]
       frame)
  # Esc clears the filter first, then closes.
  (is= nil (config-command/handle-key s km "escape"))
  (is= "" (s :query))
  (is= :close (config-command/handle-key s km "escape")))

(deftest a-toggle-writes-its-scopes-pattern-entry
  (def m (settings/open agent :cwd proj))
  (def [_ items] (config-command/rows (config-command/groups (resolved m))))
  (is= "-skills/alpha/SKILL.md" (config-command/toggle m (items 0) false))
  (is= "-skills/beta/SKILL.md" (config-command/toggle m (items 2) false))
  (is= "+skills/alpha/SKILL.md" (config-command/toggle m (items 0) true))
  (is= {:skills ["+skills/alpha/SKILL.md"]} (json/decode (slurp (string agent "/settings.json"))))
  (is= {:skills ["-skills/beta/SKILL.md"]} (json/decode (slurp (string proj "/.prime/agent/settings.json"))))
  # The resolution reads the entries back.
  (is= [["beta" false] ["alpha" true]]
       (freeze (map |[(last (string/split "/" (string/slice ($ :path) 0 -10))) ($ :enabled)]
                    (get (resolved (settings/open agent :cwd proj)) :skills)))))

(deftest config-takes-no-arguments
  (is= 1 (config-command/run ["extra"] agent proj "" nil)))

(report)
