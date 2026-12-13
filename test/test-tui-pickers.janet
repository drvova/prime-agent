# The TUI's pickers and settings screens, pure: what each lists and in what
# order, what its keys do, what it draws, and how the app routes their
# daemon calls and answers.
(use ./harness)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/app :as app)
(import ../src/tui/editor :as editor)
(import ../src/tui/screens :as screens)
(import ../src/tui/commands :as commands)
(import ../src/tui/model_picker :as model-picker)
(import ../src/tui/effort_picker :as effort-picker)
(import ../src/tui/sessions_picker :as sessions-picker)
(import ../src/tui/heartbeats_picker :as heartbeats-picker)
(import ../src/tui/mcp_view :as mcp-view)
(import ../src/tui/settings_menu :as settings-menu)
(import ../src/tui/tree_selector :as tree-selector)
(import ../src/tui/layout :as layout)

(def km (kb/keymap))
(defn- texts "Each line's text." [lines] (map |(string/join (map first $)) lines))
(defn- press "Feed keys to `f` (a key fn of state and keymap), the last outcome returned." [f st & ks]
  (var r nil) (each k ks (set r (f st km k))) r)

(defn- model [provider id &named reasoning levels context input output]
  {:provider provider :id id :ref id :name id :contextWindow (or context 200000) :reasoning (truthy? reasoning)
   :cost {:input (or input 0) :output (or output 0)} :thinkingLevels (or levels [])})

(def catalog
  {:models [(model "anthropic" "claude-sonnet" :reasoning true :levels ["off" "low" "medium" "high"] :input 3 :output 15)
            (model "anthropic" "claude-haiku" :reasoning true :levels ["off" "low" "medium" "high"] :input 1 :output 5)
            (model "openai" "gpt-x" :context 1000000 :input 2 :output 8)
            (model "faux" "faux")]
   :configuredProviders ["faux" "openai"] :current {:provider "faux" :id "faux"} :thinkingLevel "medium"
   :recentModels ["openai/gpt-x"] :favoriteModels ["anthropic/claude-haiku"] :scopedModels [] :defaultModel nil})

(deftest the-model-picker-groups-filters-and-sorts-the-catalog
  (def p (model-picker/make catalog ""))
  # Favorites, recent, then providers with a key first, the current model selected.
  (is= @[["Favorites"] ["anthropic/claude-haiku"] ["Recent"] ["openai/gpt-x"] ["faux"] ["faux/faux"]
         ["anthropic"] ["anthropic/claude-sonnet"]]
       (map |(if ($ :header) [($ :header)] [(model-picker/key-of ($ :model))]) (model-picker/rows p)))
  (is= "faux" ((model-picker/selected-model p) :id))
  # End and Home go to the last and the first model.
  (is= ["claude-sonnet" "claude-haiku"]
       [(do (press model-picker/apply-key p "end") ((model-picker/selected-model p) :id))
        (do (press model-picker/apply-key p "home") ((model-picker/selected-model p) :id))])
  # A query keeps the models every word matches, an id prefix first.
  (press model-picker/apply-key p "c" "l" "a")
  (is= @["claude-sonnet" "claude-haiku"] (map |(get-in $ [:model :id]) (model-picker/rows p)))
  (press model-picker/apply-key p " " "h" "a")
  (is= @["claude-haiku"] (map |(get-in $ [:model :id]) (model-picker/rows p)))
  # Escape clears the query first, then closes.
  (is= nil (press model-picker/apply-key p "escape"))
  (is= :close (press model-picker/apply-key p "escape"))
  # The sort key cycles name, price, context; the list is flat then.
  (press model-picker/apply-key p "alt+o" "alt+o")
  (is= @["faux" "claude-haiku" "gpt-x" "claude-sonnet"] (map |(get-in $ [:model :id]) (model-picker/rows p)))
  (press model-picker/apply-key p "alt+o")
  (is= "gpt-x" (get-in (first (model-picker/rows p)) [:model :id]))
  (is= {:sort_change_count 3} {:sort_change_count (get-in p [:stats :sort_change_count])}))

(deftest the-model-picker-edits-effort-and-switches
  (def p (model-picker/make catalog ""))
  # The current model (faux) does not think: Enter switches with no effort.
  (is= [:switch (get-in catalog [:models 3]) nil] (press model-picker/apply-key p "enter"))
  (press model-picker/apply-key p "up" "up")
  (is= "claude-haiku" ((model-picker/selected-model p) :id))
  # Its effort starts at the session's level; Left steps down and marks it changed.
  (press model-picker/apply-key p "left")
  (is= [:switch (get-in catalog [:models 1]) "low"] (press model-picker/apply-key p "enter"))
  (is (string/find "■□□ low" (string/join (texts (model-picker/render p @{:keymap km} 100 20)) "\n")))
  # The actions: a favorite toggled off, the default set.
  (is= nil (press model-picker/apply-key p "tab"))
  (is= [:favorites []] (press model-picker/apply-key p "down" "enter"))
  (press model-picker/apply-key p "tab")
  (is= [:default (get-in catalog [:models 1])] (press model-picker/apply-key p "enter"))
  (is= [1 1 2] [(get-in p [:stats :favorite_toggle_count]) (get-in p [:stats :default_set_count])
                (get-in p [:stats :action_menu_count])]))

(deftest the-model-picker-opens-on-the-scoped-models-and-draws-its-rows
  (def p (model-picker/make (merge catalog {:scopedModels ["openai/gpt-x" "faux/faux"]}) ""))
  (is= @["gpt-x" "faux"] (map |(get-in $ [:model :id]) (model-picker/rows p)))
  (press model-picker/apply-key p "alt+s")
  (is= 4 (length (filter |($ :model) (model-picker/rows p))))
  (def lines (texts (model-picker/render p @{:keymap km} 90 20)))
  (is= "Select model  all models  type to search" (first lines))
  # The current model ●, a favorite ★, the context and price columns, no key marked.
  (is (find |(and (string/has-prefix? "› ● faux" $) (string/has-suffix? "200k  free" (string/trimr $))) lines)
      (string/join lines "\n"))
  (is (find |(string/has-prefix? "  ★ claude-haiku" $) lines) (string/join lines "\n"))
  (is (find |(string/has-suffix? "200k  $3/$15  no key" (string/trimr $)) lines) (string/join lines "\n"))
  # A binary million (1,048,576) is 1M, as pa-tui writes it; an unknown window is —.
  (is= ["200k" "1M" "1M" "1.5M" "—" "$0.30/$1.25"]
       [(model-picker/context-label 200000) (model-picker/context-label 1000000) (model-picker/context-label 1048576)
        (model-picker/context-label 1500000) (model-picker/context-label nil)
        (model-picker/price-label {:cost {:input 0.3 :output 1.25}})]))

(deftest the-model-pickers-chips-filter-the-list-and-the-details-view-reads-a-model
  (def models [(merge (model "anthropic" "claude-sonnet" :reasoning true :levels ["off" "high"] :input 3 :output 15)
                      {:billing "plan" :input ["text" "image"] :api "anthropic-messages" :maxTokens 64000
                       :cost {:input 3 :output 15 :cacheRead 0.3 :cacheWrite 3.75}})
               (merge (model "openai" "gpt-x" :context 1000000 :input 2 :output 8) {:billing "pay_as_you_go"})
               (merge (model "faux" "faux") {:billing "free"})])
  (def p (model-picker/make (merge catalog {:models models :favoriteModels [] :recentModels []
                                            :accounts {"anthropic" ["work"]}})
                            ""))
  (defn ids [] (map |(get-in $ [:model :id]) (filter |($ :model) (model-picker/rows p))))
  (is= "  sort recent  provider all  billing any  caps any  ctx any" ((texts (model-picker/render p @{:keymap km} 90 20)) 1))
  # The provider chip steps through the list's providers, then back to all.
  (press model-picker/apply-key p "alt+1")
  (is= @["faux"] (ids))
  (press model-picker/apply-key p "alt+1" "alt+1")
  (is= @["claude-sonnet"] (ids))
  (press model-picker/apply-key p "alt+1")
  (is= 3 (length (ids)))
  # Billing, capability and context chips.
  (press model-picker/apply-key p "alt+2")
  (is= @["claude-sonnet"] (ids))
  (press model-picker/apply-key p "alt+2" "alt+2" "alt+2" "alt+3")
  (is= @["claude-sonnet"] (ids))
  (press model-picker/apply-key p "alt+3" "alt+3" "alt+4" "alt+4" "alt+4")
  (is= @["gpt-x"] (ids))
  (is= "  sort recent  provider all  billing any  caps any  ctx ≥1M" ((texts (model-picker/render p @{:keymap km} 90 20)) 1))
  (press model-picker/apply-key p "alt+2")
  (is= "  no model passes the filters" ((texts (model-picker/render p @{:keymap km} 90 20)) 2))
  (press model-picker/apply-key p "alt+2" "alt+2" "alt+2" "alt+4")
  (is= 19 (get-in p [:stats :chip_change_count]))
  # The details view: the last action of the menu; Esc goes back to it.
  (while (not= "claude-sonnet" (get (model-picker/selected-model p) :id)) (press model-picker/apply-key p "down"))
  (press model-picker/apply-key p "tab" "down" "down" "enter")
  (is= @["    api       anthropic-messages"
         "    context   200k · max output 64k"
         "    input     text, image"
         "    effort    off, high"
         "    price     $3 in · $15 out · $0.3 cache read · $3.75 cache write per 1M"
         "    billing   plan"
         "    accounts  default, work"]
       (array/slice (texts (model-picker/render p @{:keymap km} 90 20)) 3 10))
  (is= 1 (get-in p [:stats :details_count]))
  (press model-picker/apply-key p "escape")
  (is= :actions (p :view)))

(deftest the-account-row-picks-the-credential-new-sessions-pin
  (def p (model-picker/make (merge catalog {:accountChoices {"anthropic" [{:id "a1" :label "work"} {:id "a2" :label "home"}]}
                                            :sessionAccounts {"anthropic" "home"}})
                            ""))
  (while (not= "claude-sonnet" (get (model-picker/selected-model p) :id)) (press model-picker/apply-key p "down"))
  (press model-picker/apply-key p "tab" "down" "down")
  # It starts on the session's own account and steps around default.
  (is= "› Account for new sessions ← home →" ((texts (model-picker/render p @{:keymap km} 90 20)) 5))
  (press model-picker/apply-key p "right")
  (is= "› Account for new sessions ← default →" ((texts (model-picker/render p @{:keymap km} 90 20)) 5))
  (is= [:account "anthropic" {:id "a1" :label "work"}] (press model-picker/apply-key p "right" "enter"))
  # A provider without named credentials has no account row.
  (while (not= "gpt-x" (get (model-picker/selected-model p) :id)) (press model-picker/apply-key p "down"))
  (is= @["Set as default for new sessions" "Add to favorites" "Details"]
       (map |($ :label) (model-picker/actions-of p (model-picker/selected-model p))))
  # Kept, the window's next new session asks for it.
  (def a (app/make {:cwd "/tmp" :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux"})
  (app/take-effects a)
  (screens/open a "model" "")
  (def [[_ _ _ tag]] (app/take-effects a))
  ((tag :on-reply) a true (merge catalog {:accountChoices {"anthropic" [{:id "a1" :label "work"}]}}))
  (each _ (range 2) (app/key a "down"))
  (each k ["tab" "down" "down" "right" "enter"] (app/key a k))
  (is= "a1" (a :new-session-credential))
  (screens/open a "agents")
  (app/take-effects a)
  (app/key a "ctrl+n")
  (is= "a1" (get-in (last (app/take-effects a)) [2 :credential])))

(deftest the-effort-command-applies-a-level-or-opens-the-picker
  (is= {:screen "effort" :name "effort"} (commands/parse "/effort"))
  (is= {:method "session.set_effort" :params {:level "high" :unlisted true} :name "effort"} (commands/parse "/effort HIGH"))
  (is= {:error "Unknown thinking level 'warm'. Available: off, minimal, low, medium, high, xhigh, max"}
       (commands/parse "/effort warm"))
  # The model's levels, then the standard levels it does not list.
  (def unlisted effort-picker/unlisted-description)
  (is= [{:label "( ) off" :detail "No reasoning" :level "off"} {:label "(•) low" :detail "Light reasoning" :level "low"}
        {:label "( ) minimal" :detail unlisted :level "minimal" :unlisted true}
        {:label "( ) medium" :detail unlisted :level "medium" :unlisted true}
        {:label "( ) high" :detail unlisted :level "high" :unlisted true}
        {:label "( ) xhigh" :detail unlisted :level "xhigh" :unlisted true}
        {:label "( ) max" :detail unlisted :level "max" :unlisted true}]
       (effort-picker/items ["off" "low"] "low"))
  (is= @["(•) off" "( ) minimal" "( ) low" "( ) medium" "( ) high" "( ) xhigh" "( ) max"]
       (map |($ :label) (effort-picker/items [] "off")))
  # Applying one the model does not list counts on `tui toolbar pickers used`.
  (def a (app/make {:cwd "/" :model "faux" :env {}}))
  (effort-picker/applied a {:level "max" :unlisted true})
  (effort-picker/applied a {:level "low"})
  (is= ["low" @{:unlisted_effort_count 1}] [(get-in a [:status :effort]) (a :toolbar-counts)]))

(deftest a-click-picks-a-pickers-row-and-the-tray-opens-its-pickers
  (def a (app/make {:cwd "/" :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :thinkingLevel "high" :messages []})
  (put-in a [:status :effort] "high")
  (app/take-effects a)
  (layout/frame a 80 24)
  (def reg (a :regions))
  # The tray: "◉ faux:high" at the right edge; the model opens the model picker,
  # the glyph or the level the effort picker.
  (defn click [x y] (each m [:press :release] (app/key a {:mouse m :x x :y y :button 0})))
  (click ((reg :tray-model) 0) (reg :tray-row))
  (is= "model" ((screens/top a) :name))
  (screens/close a)
  (click (dec ((last (reg :tray-effort)) 1)) (reg :tray-row))
  (is= "effort" ((screens/top a) :name))
  (is= @{:model_picker_open_count 1 :effort_picker_open_count 1} (a :toolbar-counts))
  # The context gauge and its label open the context view.
  (screens/close a)
  (put-in a [:status :context] {:tokens 2300 :window 200000})
  (layout/frame a 80 24)
  (def reg (a :regions))
  (each x [((reg :tray-context) 0) (dec ((reg :tray-context) 1))]
    (click x (reg :tray-row))
    (is= "context" ((screens/top a) :name))
    (screens/close a))
  (is= @[[:track "tui context window closed" {:source "click" :breakdown "loading" :category_count 0 :subagent_count 0}]
         [:track "tui context window closed" {:source "click" :breakdown "loading" :category_count 0 :subagent_count 0}]]
       (filter |(= :track ($ 0)) (app/take-effects a)))
  # Left of the gauge (the tray's hint lane) is not it.
  (is (pos? ((reg :tray-context) 0)))
  # A click on a picker's row picks it.
  (def picked @[])
  (screens/close a)
  (array/push (a :screens) (put (screens/picker {:title "Pick" :items [{:label "one"} {:label "two"}]
                                                 :on-pick (fn [app item] (array/push picked (item :label)))})
                                :name "pick"))
  (layout/frame a 80 24)
  (click 4 (+ 2 ((a :regions) :over-top)))
  (is= [@["two"] nil] [picked (screens/top a)]))

(deftest esc-aborts-a-moves-summary
  (def a (app/make {:cwd "/" :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  (put a :summarizing true)
  (app/key a "escape")
  (is= @[[:call "session.abort_branch_summary" {} :silent]] (app/take-effects a)))

(deftest a-rewind-is-counted-by-choice-and-by-what-its-files-did
  (def a @{})
  (tree-selector/count-rewind a {:restoreFiles true} {:restored 2 :removed ["x"] :conflicts []})
  (tree-selector/count-rewind a {:restoreFiles true :filesOnly true} nil)
  (tree-selector/count-rewind a {:restoreFiles true} {:error "git failed"})
  (tree-selector/count-rewind a {} nil)
  (is= @{:code_and_conversation_count 2 :code_only_count 1 :conversation_only_count 1 :files_restored_count 3
         :no_checkpoint_count 1 :failed_count 1}
       (a :rewind-counts)))

(def summaries
  [{:id "s1" :sessionName "main work" :cwd "/w" :open true :activity "idle" :messageCount 4 :modified "2026-12-09T10:20:00.000Z"}
   {:id "s2" :sessionName nil :firstMessage "fix the\nbuild" :cwd "/w" :open false :activity "idle" :messageCount 2
    :modified "2026-12-08T09:00:00.000Z"}
   {:id "s3" :sessionName "elsewhere" :cwd "/other" :open true :activity "working" :messageCount 9
    :modified "2026-12-07T08:00:00.000Z"}])

(deftest the-sessions-picker-lists-resumes-renames-and-deletes
  (def p (sessions-picker/make summaries "s1" "/w"))
  (is= @["s1" "s2"] (map |($ :id) (sessions-picker/shown p)))
  (is= "fix the build" (sessions-picker/title-of (summaries 1)))
  (def lines (texts (sessions-picker/render p @{:keymap km} 80 10)))
  (is= "Resume a session  this folder · 2  type to search" (lines 0))
  (is (string/has-prefix? "› ● main work  (this session)" (lines 1)) (lines 1))
  (is (string/has-suffix? "4 msgs  2026-12-09 10:20" (string/trimr (lines 1))) (lines 1))
  # The scope key lists every folder's; typing searches them.
  (press sessions-picker/apply-key p "tab" "e" "l" "s")
  (is= @["s3"] (map |($ :id) (sessions-picker/shown p)))
  (is= [:resume (summaries 2)] (press sessions-picker/apply-key p "enter"))
  (press sessions-picker/apply-key p "escape")
  # Rename in place: the name is typed over the old one.
  (press sessions-picker/apply-key p "down" "ctrl+r")
  (is= "Rename: ▏" (last (texts (sessions-picker/render p @{:keymap km} 80 10))))
  (is= [:rename (summaries 1) "deploy"] (press sessions-picker/apply-key p "d" "e" "p" "l" "o" "y" "enter"))
  # Delete asks first; the followed session is refused.
  (press sessions-picker/apply-key p "ctrl+x")
  (is= "Delete \"fix the build\"? y/n" (last (texts (sessions-picker/render p @{:keymap km} 80 10))))
  (is= [:delete (summaries 1)] (press sessions-picker/apply-key p "y"))
  (is= nil (press sessions-picker/apply-key p "ctrl+x" "n"))
  (is= [:refused "the session this window follows cannot be deleted; resume another one first"]
       (press sessions-picker/apply-key p "up" "ctrl+x"))
  (is= [:fork (summaries 0)] (press sessions-picker/apply-key p "ctrl+f")))

(def jobs
  [{:id "j1" :source "rlm_heartbeat" :status "active" :prompt "agent check" :label nil :createdAt "2026-12-01T00:00:00Z"
    :schedule {:expression "every 1h"} :nextRunAt "2026-12-09T11:00:00.000Z"}
   {:id "j2" :source "heartbeat" :status "paused" :prompt "keep\ngoing" :createdAt "2026-12-02T00:00:00Z"
    :schedule {:expression "every 5m"} :deliveryMode "follow_up"}
   {:id "j3" :source "heartbeat" :status "cancelled" :prompt "old" :schedule {:expression "every 1m"}}
   {:id "j4" :source "cron" :status "active" :prompt "nightly" :schedule {:expression "0 3 * * *"}}])

(deftest the-heartbeats-view-lists-and-manages-heartbeats
  (def v (heartbeats-picker/make jobs))
  # Live heartbeats only, the user's first.
  (is= @["j2" "j1"] (map |($ :id) (heartbeats-picker/shown v)))
  (is= ["keep going" "Agent-created heartbeat"]
       [(heartbeats-picker/name-of (jobs 1)) (heartbeats-picker/name-of (merge (jobs 0) {:prompt ""}))])
  (def lines (texts (heartbeats-picker/render v @{:keymap km} 80 10)))
  (is (string/has-prefix? "› ‖ keep going" (lines 1)) (lines 1))
  (is (string/has-suffix? "every 1h  active  next 2026-12-09 11:00" (string/trimr (lines 2))) (lines 2))
  # Enter opens one; a paused one offers resume, then stop.
  (is= nil (press heartbeats-picker/apply-key v "enter"))
  (def detail (texts (heartbeats-picker/render v @{:keymap km} 80 20)))
  (is (index-of "  Delivery: after the current turn" detail) (string/join detail "\n"))
  (is= ["› Resume" "  Stop"] [(detail 9) (detail 10)])
  (is= [:manage (jobs 1) "stop"] (press heartbeats-picker/apply-key v "down" "enter"))
  (is= :close (press heartbeats-picker/apply-key v "escape")))

(deftest the-mcp-page-lists-servers-and-logs-in-to-one
  (def v (mcp-view/make [{:connectionId "web" :transport "http" :status "not_connected" :login "oauth" :credential false :tools 3}
                         {:connectionId "files" :transport "stdio" :status "connected" :login "none" :tools 7}]))
  (def lines (texts (mcp-view/render v @{:keymap km} 80 10)))
  (is (string/has-prefix? "› ● files  stdio" (lines 1)) (lines 1))
  (is (string/has-suffix? "connected  7 tools" (string/trimr (lines 1))) (lines 1))
  (is (string/has-suffix? "not_connected, login needed  3 tools" (string/trimr (lines 2))) (lines 2))
  # Only a server that signs in with OAuth logs in.
  (is= nil (press mcp-view/apply-key v "enter"))
  (is= [:login "web"] (press mcp-view/apply-key v "down" "enter"))
  (is= :close (press mcp-view/apply-key v "escape"))
  (is= @[{:screen "mcp" :name "mcp"}
        {:method "session.mcp_login" :params {:server "web"} :name "mcp"}
        {:method "session.mcp_login_paste" :params {:server "web" :text "http://x/cb?code=c"} :name "mcp"}
        {:screen "mcp-paste" :arg {:server "github"} :name "mcp"}
        {:method "session.mcp_logout" :params {:server "web"} :name "mcp"}
        {:error "Usage: /mcp login <name>"}
        {:error mcp-view/usage}]
       (map commands/parse ["/mcp" "/mcp login web" "/mcp paste web http://x/cb?code=c" "/mcp paste github"
                            "/mcp logout web" "/mcp login" "/mcp add x"])))

(def settings-answer
  {:autoCompaction true :autoRetry true :steeringMode "all" :followUpMode "one-at-a-time" :transport "web-socket"
   :thinkingLevel "low" :availableThinkingLevels ["off" "low" "high"] :compactionThreshold 95
   :compactionStrategy "summary" :treeFilterMode "user-only" :harnessRefinements true :webSearchProvider "auto"
   :webSearchProviders ["auto" "brave"] :quietStartup false})

(deftest the-settings-menu-cycles-values-across-tabs
  (def m (settings-menu/make settings-answer))
  (def lines (texts (settings-menu/render m @{:keymap km} 80 20)))
  (is= ["Settings" "  1 General    2 Models    3 Agents    " "› Auto-compact            on"]
       [(lines 0) (lines 1) (lines 2)])
  (def [verb row v] (press settings-menu/apply-key m "enter"))
  (is= [:change "autocompact" false] [verb (row :id) v])
  (is= ["session.set_auto_compaction" {:enabled false}] ((row :send) v))
  # The threshold steps through its choices both ways.
  (def [_ row2 v2] (press settings-menu/apply-key m "down" "left"))
  (is= ["autocompact-threshold" 90 ["session.set_setting" {:path "compaction.thresholdPercent" :value 90}]]
       [(row2 :id) v2 ((row2 :send) v2)])
  # A tab's number moves there; the transport reads as the switch names it.
  (press settings-menu/apply-key m "2")
  (def [_ row3 v3] (press settings-menu/apply-key m "down" "right"))
  (is= ["transport" "auto"] [(row3 :id) v3])
  (is= "websocket" (settings-menu/value-of row3 (m :settings)))
  (def [_ row4 v4] (press settings-menu/apply-key m "tab" "down" "down" "enter"))
  (is= ["web-search-provider" "brave"] [(row4 :id) v4])
  (is= :close (press settings-menu/apply-key m "escape")))

(deftest the-theme-list-previews-while-moving-and-esc-restores
  (def m (settings-menu/make (merge settings-answer {:theme "prime" :availableThemes ["prime" "dark" "light"]})))
  (press settings-menu/apply-key m "down" "down" "down" "down" "down" "down" "down")
  (is= nil (settings-menu/apply-key m km "enter"))
  (is= @[[:preview "dark"] [:preview "light"] [:restore "prime"]]
       (map |(settings-menu/apply-key m km $) ["down" "down" "escape"]))
  (settings-menu/apply-key m km "enter")
  (settings-menu/apply-key m km "down")
  (is (find |(= $ "    › dark") (texts (settings-menu/render m @{:keymap km} 80 30))))
  (def [verb row v] (settings-menu/apply-key m km "enter"))
  (is= [:change "theme" "dark" nil] [verb (row :id) v (m :sub)]))

# A session tree: a chain, a branch at a2 (two user messages), a tool-only
# assistant message and a model change on the first branch.
(def tree-nodes
  [{:id "u1" :parentId :null :kind "user" :text "hello"}
   {:id "a1" :parentId "u1" :kind "assistant" :text "hi there"}
   {:id "u2" :parentId "a1" :kind "user" :text "first try"}
   {:id "c2" :parentId "u2" :kind "call" :text "[eval: (+ 1 2)]"}
   {:id "t2" :parentId "c2" :kind "tool" :text "[eval] 3"}
   {:id "m2" :parentId "t2" :kind "model" :text "[model: x]"}
   {:id "a2" :parentId "m2" :kind "assistant" :text "it is 3" :label "good"}
   {:id "u3" :parentId "a1" :kind "user" :text "second try"}
   {:id "a3" :parentId "u3" :kind "assistant" :text "again"}])

(defn- tree-lines [rows] (map |(string ($ :prefix) (if ($ :active) "• " "  ") (get-in $ [:node :text])) rows))

(deftest the-tree-flattens-branches-and-filters-entries
  (is= @["• hello" "• hi there" "├─ • first try" "│  • [eval: (+ 1 2)]" "│  • [eval] 3" "│  • [model: x]"
         "│  • it is 3" "└─   second try" "     again"]
       (tree-lines (tree-selector/flatten tree-nodes "a2" "all" "")))
  # The default filter hides the tool-only call and the model change; their
  # children hang under the nearest shown entry.
  (is= @["• hello" "• hi there" "├─ • first try" "│  • [eval] 3" "│  • it is 3" "└─   second try" "     again"]
       (tree-lines (tree-selector/flatten tree-nodes "a2" "default" "")))
  (is= @["• hello" "├─   first try" "└─ • second try"] (tree-lines (tree-selector/flatten tree-nodes "a3" "user-only" "")))
  (is= @["• it is 3"] (tree-lines (tree-selector/flatten tree-nodes "a2" "labeled-only" "")))
  (is= @["  again"] (tree-lines (tree-selector/flatten tree-nodes "a2" "all" "aga")))
  # The selector opens on the leaf, under the setting's filter; the cycle keys step it.
  (def v (tree-selector/make {:nodes tree-nodes :leaf "a3" :filterMode "no-tools"}))
  (is= "a3" (get-in (tree-selector/rows-of v) [(v :selected) :node :id]))
  # Enter asks what to restore, then whether to summarize.
  (is= @[nil nil [:navigate "a3" {:restoreFiles true :summarize false}]]
       (map |(press tree-selector/apply-key v $) ["enter" "enter" "enter"]))
  (press tree-selector/apply-key v "ctrl+o")
  (is= "user-only" (v :mode))
  (press tree-selector/apply-key v "ctrl+a")
  (is= "all" (v :mode))
  (is= @[nil nil [:navigate "u3" {:restoreFiles true :summarize false}]]
       (map |(press tree-selector/apply-key v $) ["enter" "enter" "enter"]))
  (def lines (texts (tree-selector/render v @{:keymap km} 80 20)))
  (is (index-of "› └⊟ • user: second try" lines) (string/join lines "\n"))
  (is (index-of "  │    [good] assistant: it is 3" lines) (string/join lines "\n")))

(deftest a-tree-move-asks-what-to-restore-and-whether-to-summarize
  (defn chosen [& ks]
    (def v (tree-selector/make {:nodes tree-nodes :leaf "a3" :filterMode "user-only"}))
    (last (map |(press tree-selector/apply-key v $) ks)))
  (def v (tree-selector/make {:nodes tree-nodes :leaf "a3" :filterMode "user-only"}))
  (press tree-selector/apply-key v "enter")
  (def asked (texts (tree-selector/render v @{:keymap km} 60 20)))
  (press tree-selector/apply-key v "enter")
  (def summary-asked (texts (tree-selector/render v @{:keymap km} 60 20)))
  (is= @[["Restore what?" "› Restore code and conversation" "  Restore conversation only" "  Restore code only"]
        ["Summarize branch?" "› No summary" "  Summarize" "  Summarize with custom prompt"]]
       (map |(tuple/slice $ (- (length $) 5) (- (length $) 1)) [asked summary-asked]))
  (is= [[:navigate "u3" {:restoreFiles false :summarize false}]
        # Code only moves no conversation, so it asks nothing more.
        [:navigate "u3" {:restoreFiles true :filesOnly true}]
        [:navigate "u3" {:restoreFiles true :summarize true}]
        # Esc on the summary question goes back to the answer picked, which Enter picks again.
        [:navigate "u3" {:restoreFiles false :summarize true}]
        [:navigate "u3" {:restoreFiles true :summarize true :customInstructions "the tests"}]
        # Esc on the first question leaves the tree as it was.
        nil]
       [(chosen "enter" "down" "enter" "enter")
        (chosen "enter" "up" "enter")
        (chosen "enter" "enter" "down" "enter")
        (chosen "enter" "down" "enter" "escape" "enter" "down" "enter")
        (chosen "enter" "enter" "up" "enter" "t" "h" "e" " " "t" "e" "s" "t" "s" "enter")
        (chosen "enter" "escape")])
  (is= "u3" (get-in (tree-selector/rows-of v) [(v :selected) :node :id])))

(defn- attached [] (def a (app/make {:cwd "/w" :model "faux" :env {}})) (app/attach a "s1" {:model "faux"}) (app/take-effects a) a)

(deftest a-screen-calls-the-daemon-and-takes-its-own-answers
  (def a (attached))
  (each k ["/" "m" "o" "d" "e" "l" " " "g" "p" "t" "enter"] (app/key a k))
  (def effects (app/take-effects a))
  (is= [:track "agent command used" {:command_name "model"}] (effects 0))
  (def [verb method params tag] (effects 1))
  (is= [:call "session.model_catalog" {}] [verb method params])
  (is= "model" ((screens/top a) :name))
  # The answer goes to the screen, not the chat; the query was carried in.
  (def before (length (get-in a [:chat :entries])))
  (app/reply a tag true catalog)
  (is= before (length (get-in a [:chat :entries])))
  (is= @["gpt-x"] (map |(get-in $ [:model :id]) (model-picker/rows ((screens/top a) :picker))))
  (app/key a "enter")
  (is= nil (screens/top a))
  (def [[_ m2 p2 tag2] [_ track-name props]] (app/take-effects a))
  (is= ["session.set_model" {:model "gpt-x"}] [m2 p2])
  (is= ["tui model picker closed" "switched"] [track-name (props :outcome)])
  (app/reply a tag2 true "gpt-x")
  (is= "gpt-x" (get-in a [:status :model]))
  (is= "model: gpt-x" ((last (get-in a [:chat :entries])) :text))
  (is= [1 1] [(get-in a [:counters :feature_model_initiated_count]) (get-in a [:counters :feature_model_completed_count])])
  # Ctrl+L opens it from the chat; Escape cancels it.
  (app/key a "ctrl+l")
  (is= "model" ((screens/top a) :name))
  (app/key a "escape")
  (is= 1 (get-in a [:counters :feature_model_canceled_count])))

(deftest the-recent-cycle-walks-the-recent-list-and-starts-over-after-a-switch-elsewhere
  # pa-tui recent_models.rs: each press goes one model further back and
  # wraps; an entry that cannot serve is skipped.
  (def run @{})
  (var current "p/a")
  (def picks @[])
  (repeat 4
    (set current (model-picker/recent-advance run ["p/a" "p/b" "q/gone" "p/c"] current |(not= $ "q/gone")))
    (array/push picks current))
  (is= @["p/b" "p/c" "p/a" "p/b"] picks)
  # A switch made elsewhere ends the run: the fresh list's newest other entry.
  (def run @{})
  (is= "p/b" (model-picker/recent-advance run ["p/a" "p/b" "p/c"] "p/a" (fn [_] true)))
  (is= "p/b" (model-picker/recent-advance run ["p/c" "p/b" "p/a"] "p/c" (fn [_] true)))
  # With no other usable recent model there is nothing to switch to.
  (def run @{:order @["x"] :position 0})
  (is= nil (model-picker/recent-advance run ["p/a" "q/x"] "p/a" |(= $ "p/a")))
  (is= @{} run))

(deftest f2-switches-to-the-next-recent-model-and-a-recent-pick-is-reported
  (def a (attached))
  (app/key a "f2")
  (def [[_ m1 _ tag1]] (app/take-effects a))
  (is= "session.model_catalog" m1)
  (app/reply a tag1 true catalog)
  (def [[_ m2 p2 tag2]] (app/take-effects a))
  (is= ["session.set_model" {:model "gpt-x"}] [m2 p2])
  (app/reply a tag2 true "gpt-x")
  (is= [[[:track "tui model recent used" {:action "cycle"}]] "gpt-x" "Model: gpt-x"]
       [(tuple/slice (app/take-effects a)) (get-in a [:status :model]) ((last (get-in a [:chat :entries])) :text)])
  # Nothing else usable: it says so, reported once per action.
  (app/key a "f2")
  (def [[_ _ _ tag3]] (app/take-effects a))
  (app/reply a tag3 true (merge catalog {:recentModels ["anthropic/claude-haiku"]}))
  (is= [[[:track "tui model recent used" {:action "cycle_none"}]] "No other recent model to switch to"]
       [(tuple/slice (app/take-effects a)) ((last (get-in a [:chat :entries])) :text)])
  # A pick from the picker's Recent group.
  (app/key a "ctrl+l")
  (def [[_ _ _ tag4]] (app/take-effects a))
  (app/reply a tag4 true catalog)
  (app/key a "up")
  (is= "gpt-x" ((model-picker/selected-model ((screens/top a) :picker)) :id))
  (app/key a "enter")
  (is= [:track "tui model recent used" {:action "recent_pick"}] (first (app/take-effects a))))

(deftest a-tree-move-reads-the-session-again-and-refills-the-editor
  (def a (attached))
  (each k ["/" "t" "r" "e" "e" "enter"] (app/key a k))
  (def [_ [_ method _ tag]] (app/take-effects a))
  (is= "session.tree" method)
  (app/reply a tag true {:nodes tree-nodes :leaf "a3" :filterMode "user-only"})
  (each k ["enter" "enter" "enter"] (app/key a k))
  (def [[_ nav-method nav-params nav-tag]] (app/take-effects a))
  (is= ["session.navigate_tree" @{:targetId "u3" :restoreFiles true :summarize false}] [nav-method nav-params])
  (app/reply a nav-tag true {:cancelled false :editorText "second try"
                             :files {:restored 2 :removed ["b.txt"] :conflicts ["c.txt"]}})
  # The same session again: its snapshot is read, the chat starts over quietly.
  (is= @[[:switch "s1"]] (app/take-effects a))
  (is= "second try" (editor/text (a :editor)))
  (app/attach a "s1" {:model "faux" :messages [{:message {:role "user" :content "hello"}}]})
  # The files the move put back are told in the chat read again.
  (is= [:splash "hello" "files: 2 restored, 1 removed; left alone (changed outside the session): c.txt"]
       (tuple/slice (map |(or ($ :text) ($ :kind)) (get-in a [:chat :entries]))))
  (is= [1 1] [(get-in a [:counters :feature_tree_completed_count])
              (get-in a [:counters :feature_tree_rewind_code_and_conversation_count])]))

(deftest the-fork-selector-replaces-the-session-from-before-a-message
  (def a (attached))
  (each k ["/" "f" "o" "r" "k" "enter"] (app/key a k))
  (def [_ [_ method _ tag]] (app/take-effects a))
  (is= "session.fork_messages" method)
  (app/reply a tag true {:messages [{:entryId "u1" :text "hello"} {:entryId "u3" :text "second try"}]})
  # The newest message is selected.
  (app/key a "enter")
  (def [[_ fork-method fork-params fork-tag]] (app/take-effects a))
  (is= ["session.fork_entry" {:entryId "u3" :position "before"}] [fork-method fork-params])
  (app/reply a fork-tag true {:cancelled false :selectedText "second try" :archive "s9"})
  # The same session, gone on from the fork: its snapshot is read again.
  (is= @[[:switch "s1"]] (app/take-effects a))
  (is= "second try" (editor/text (a :editor))))

(deftest a-kept-settings-change-sends-its-adoption-event
  (def a (attached))
  (each k ["/" "s" "e" "t" "t" "i" "n" "g" "s" "enter"] (app/key a k))
  (def [_ [_ method _ tag]] (app/take-effects a))
  (is= "session.settings" method)
  (app/reply a tag true settings-answer)
  # Agents tab: the harness refinements row, switched off.
  (each k ["3" "down" "enter"] (app/key a k))
  (def [[_ set-method set-params set-tag]] (app/take-effects a))
  (is= ["session.set_setting" {:path "harnessRefinements" :value false}] [set-method set-params])
  (app/reply a set-tag true nil)
  (is= @[[:track "harness refinements changed" {:enabled false}]] (app/take-effects a))
  # A row without an event, or a refused change, sends none.
  (each k ["up" "enter"] (app/key a k))
  (def [[_ _ _ tree-tag]] (app/take-effects a))
  (app/reply a tree-tag true nil)
  (is= @[] (app/take-effects a))
  (each k ["down" "down" "enter"] (app/key a k))
  (def [[_ _ _ web-tag]] (app/take-effects a))
  (app/reply a web-tag false "refused")
  (is= @[] (app/take-effects a)))

(deftest the-cycle-keys-step-the-scoped-models-both-ways
  (def a (attached))
  (put a :connected true)
  (app/key a "alt+m")
  (app/key a "alt+M")
  (def [[_ m1 p1 t1] [_ m2 p2]] (app/take-effects a))
  (is= [["session.cycle_model" {:direction "forward"}] ["session.cycle_model" {:direction "backward"}]]
       [[m1 p1] [m2 p2]])
  (app/reply a t1 true {:model {:provider "anthropic" :id "claude-haiku"} :thinkingLevel "low"})
  (is= ["claude-haiku" "low"] [(get-in a [:status :model]) (get-in a [:status :effort])]))

(report)
