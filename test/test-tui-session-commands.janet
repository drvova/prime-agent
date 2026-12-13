# The TUI's session commands, pure and over a runtime: the info panel,
# /list and /switch, /session and its daemon method, /logout, /profile,
# /plugins' filter, the /export, /share and /import arguments and the
# exports, and a new session's profile pin.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/tui/keybindings :as kb)
(import ../src/tui/app :as app)
(import ../src/tui/screens :as screens)
(import ../src/tui/info_panel :as info-panel)
(import ../src/tui/session_list :as session-list)
(import ../src/tui/session_info :as session-info)
(import ../src/tui/logout_view :as logout-view)
(import ../src/tui/profile_command :as profile-command)
(import ../src/tui/mcp_view :as mcp-view)
(import ../src/tui/session_file_commands :as file-commands)
(import ../src/runtime/runtime :as runtime)
(import ../src/runtime/rpc :as rpc)
(import ../src/runtime/session_exports :as session-exports)
(import ../src/session :as session)
(import ../src/transcript :as transcript)
(import ../src/profiles :as profiles)

(def tmp (temp-dir "tui-session-commands"))
(def km (kb/keymap))
(defn- texts "Each line's text." [lines] (map |(string/join (map first $)) lines))

(defn call [rt method params]
  (def r (rpc/dispatch rt (rpc/make-conn (fn [_] nil)) {:id 1 :method method :params params}))
  (if (r :error) (error (r :error)) (r :result)))

(deftest the-info-panel-wraps-windows-and-scrolls
  (def laid (info-panel/layout [[["Session Info" nil]] [] [["File:" :dim] [" /a/b/c" nil]]] 10))
  # Each row wraps at the width less a margin on each side, behind a one-column margin.
  (is= @[" Session" " Info" " " " File:" " /a/b/c"] (texts laid))
  (def app @{:keymap km})
  (def rows (seq [i :range [0 12]] @[@[" " nil] @[(string "row " i) nil]]))
  (def [lines visible scroll] (info-panel/frame app rows "Sessions" 0 40 10))
  (is= [@["────────────────────────────────────────" "  Sessions" "" " row 0" " row 1" " row 2" " row 3" " row 4"
          "  (1/12)" "Up/Down scroll · Esc close"]
        5 0]
       [(texts lines) visible scroll])
  # The window never rides past the end.
  (is= [7 " row 7"] (let [[ls _ s] (info-panel/frame app rows "Sessions" 99 40 10)] [s ((texts ls) 3)]))
  (is= @[1 5 7 0 :close :close :close nil]
       (map |(info-panel/scroll-key km $ 0 12 5) ["down" "pagedown" "end" "home" "escape" "left" "ctrl+c" "x"])))

(deftest list-numbers-the-live-sessions-and-switch-reads-them
  (def rows (session-list/sorted-rows [{:id "a" :modified "2026-01-01T00:00:00Z" :activity "idle" :cwd "/w"}
                                       {:id "b" :sessionName "lane" :modified "2026-03-01T00:00:00Z"
                                        :activity "working" :cwd "/v"}
                                       {:id "c"}]))
  (is= @["b" "a" "c"] (map |($ :id) rows))
  (is= @["live sessions:" "* 1. lane (b) working /v" "  2.  (a) idle /w" "  3.  (c) idle " "switch with /switch <n|id>"]
       (texts (session-list/list-rows rows "b")))
  (is= @["live sessions:" "  (none)" "switch with /switch <n|id>"] (texts (session-list/list-rows [] "b")))
  (is= ["a" "zz" "9"] [(session-list/target rows "2") (session-list/target rows "zz") (session-list/target rows "9")]))

(deftest session-shows-its-file-id-and-message-counts
  (def stats {:sessionFile "/tmp/session.jsonl" :sessionId "abc123def456" :userMessages 2 :assistantMessages 1
              :toolCalls 3 :toolResults 4 :totalMessages 10})
  (is= @["Session Info" "" "File: /tmp/session.jsonl" "ID: abc123def456" "" "Messages" "User: 2" "Assistant: 1"
         "Tool Calls: 3" "Tool Results: 4" "Total: 10" "" "Use /context for token, cost, and context usage."]
       (texts (session-info/rows stats nil)))
  (def named (texts (session-info/rows (struct ;(kvs stats) :sessionFile "") "lane work")))
  (is= ["Name: lane work" "File: In-memory"] [(named 2) (named 3)]))

(deftest the-daemon-counts-a-sessions-messages-and-exports-its-branch
  (def rt (runtime/make-runtime (string tmp "/stats")))
  (def work (string tmp "/stats-work"))
  (os/mkdir work)
  (runtime/open-session rt "s1" {:create true :cwd work :model "faux"
                                 :script @[{:code "(+ 1 2)"} {:text "three"} {:text "again"}]})
  (each p ["add" "more"] (runtime/wait-task rt ((runtime/prompt rt "s1" p) :id) 30))
  (def stats (call rt "session.stats" {:id "s1"}))
  (is= {:sessionId "s1" :sessionFile ((session/record (rt :store) "s1") :locator) :userMessages 2
        :assistantMessages 3 :toolCalls 1 :toolResults 1 :totalMessages 5}
       stats)
  # The branch export: a fresh header, then each row chained to the one before.
  (def out ((call rt "session.export_jsonl" {:id "s1" :outputPath "out/branch.jsonl"}) :path))
  (is= (string work "/out/branch.jsonl") out)
  (def rows (map json/decode (filter |(not (empty? $)) (string/split "\n" (slurp out)))))
  (def body (array/slice rows 1))
  (is= ["session" "s1" work] [((rows 0) :type) ((rows 0) :id) ((rows 0) :cwd)])
  (is= @[:null ;(map |($ :id) (array/slice body 0 -2))] (map |($ :parentId) body))
  (is= (map |($ :id) (transcript/branch (session/transcript-rows (rt :store) "s1"))) (map |($ :id) body))
  (def html ((call rt "session.export_html" {:id "s1" :outputPath "s1.html"}) :path))
  (is (string/find "<html" (slurp html)) html)
  (runtime/shutdown rt))

(deftest logout-lists-and-removes-what-login-stored
  (def dir (string tmp "/logout"))
  (os/mkdir dir)
  (spit (string dir "/auth.json") (json/encode {"openai" {"type" "api_key" "key" "k"}
                                               "anthropic" {"type" "oauth" "access" "a"}
                                               "brave" {"type" "api_key" "key" "b"}}))
  (spit (string dir "/auth-accounts.json")
        (json/encode {"version" 1 "providers" {"anthropic" [{"id" "c_1" "label" "work" "addedAt" 1
                                                              "credential" {"type" "oauth"}}]}}))
  (def rows (logout-view/options dir))
  (is= [{:id "anthropic" :kind :oauth :name "Anthropic (Claude subscription)"}
        {:id "brave" :kind :api-key :name "Brave Search (web search)"}
        {:id "openai" :kind :api-key :name "OpenAI"}
        {:id "anthropic" :kind :oauth :named {:id "c_1" :label "work"} :name "Anthropic (Claude subscription) · work"}]
       rows)
  (is= @["Logged out of Anthropic (Claude subscription)"
        "Removed stored API key for OpenAI. Environment variables and models.json config are unchanged."
        "Removed credential \"work\" for Anthropic (Claude subscription)."
        "Credential \"work\" for Anthropic (Claude subscription) is not stored."
        "OpenAI is not configured."]
       (map |(logout-view/log-out dir (rows $)) [0 2 3 3 2]))
  (is= [{:id "brave" :kind :api-key :name "Brave Search (web search)"}] (logout-view/options dir)))

(deftest profile-names-picks-and-saves-the-profile-new-sessions-use
  (def dir (string tmp "/profiles"))
  (os/mkdir dir)
  (is= [:note "new sessions use profile default (profiles: none stored)" :keep]
       (profile-command/outcome dir [] nil "faux" nil))
  (is= [:note "saved profile work; new sessions use it" "work"] (profile-command/outcome dir ["new" "work"] nil "faux" nil))
  (is= {:version 1 :credentials {} :settings {:defaultProvider "faux" :defaultModel "faux"}}
       (profiles/load-profile dir "work"))
  (is= @[[:note "new sessions use profile work (profiles: work)" :keep]
        [:note "new sessions use profile work" "work"]
        [:note "new sessions use no profile" false]
        [:error "profile 'home' does not exist; /profile new home saves one"]
        [:error profile-command/usage]
        [:error profile-command/usage]]
       (map |(profile-command/outcome dir $ "work" "faux" nil) [[] ["work"] ["default"] ["home"] ["new"] ["work" "x"]])))

(deftest a-new-sessions-profile-pins-its-credential
  (def rt (runtime/make-runtime (string tmp "/pin")))
  (def dir (rt :dir))
  (spit (string dir "/auth-accounts.json")
        (json/encode {"version" 1 "providers" {"faux" [{"id" "c_9" "label" "team" "addedAt" 1
                                                         "credential" {"type" "api_key" "key" "x"}}
                                                        {"id" "c_8" "label" "solo" "addedAt" 2
                                                         "credential" {"type" "api_key" "key" "y"}}]}}))
  (profiles/save-profile dir "team" {:credentials {"faux" "c_9"} :settings {}})
  (defn pin-of [params]
    (def launch (get (session/record (rt :store) ((call rt "session.create" params) :id)) :launch))
    [(launch :profile) (struct ;(kvs (launch :credential-pin)))])
  (is= ["team" {:provider "faux" :id "c_9" :label "team"}] (pin-of {:cwd tmp :model "faux" :launch {:profile "team"}}))
  # The profile's mapping wins over the model picker's account (pa-core
  # `new_session_pin`), which pins only where the profile maps nothing.
  (is= ["team" {:provider "faux" :id "c_9" :label "team"}]
       (pin-of {:cwd tmp :model "faux" :credential "solo" :launch {:profile "team"}}))
  (is= [nil {:provider "faux" :id "c_8" :label "solo"}] (pin-of {:cwd tmp :model "faux" :credential "solo"}))
  (runtime/shutdown rt))

(deftest plugins-filters-the-mcp-page
  (def v (mcp-view/make [{:connectionId "web" :status "connected"} {:connectionId "files" :status "connected"}
                         {:connectionId "github" :status "connected"}] "i"))
  (is= @["files" "github"] (map |($ :connectionId) (mcp-view/shown v)))
  (each k ["l" "e"] (mcp-view/apply-key v km k))
  (is= @["files"] (map |($ :connectionId) (mcp-view/shown v)))
  (each k ["backspace" "backspace" "backspace"] (mcp-view/apply-key v km k))
  (is= 3 (length (mcp-view/shown v))))

(deftest export-share-and-import-read-their-path-argument
  (is= @[nil "out.html" "out.html" "my file.html" "my file.jsonl" "a" nil]
       (map |(file-commands/path-argument $ "/export")
            ["/export" "/export out.html" "/export   out.html  " "/export \"my file.html\""
             "/export 'my file.jsonl' extra" "/export a b c" "/export \"unclosed"]))
  (is= @["abc123" "abc123" nil]
       (map file-commands/gist-id ["https://gist.github.com/user/abc123" "abc123" "https://gist.github.com/user/abc123/"]))
  (is= @["https://pi.dev/session/#abc" "https://example.test/view/#abc" "https://pi.dev/session/#abc"]
       (map |(file-commands/viewer-url $ "abc") [{} {"PI_SHARE_VIEWER_URL" "https://example.test/view/"}
                                                 {"PI_SHARE_VIEWER_URL" ""}])))

(report)
