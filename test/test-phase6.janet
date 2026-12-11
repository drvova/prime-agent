(use ./harness)
(import ../src/settings :as settings)
(import ../src/compaction :as compaction)
(import ../src/agent :as agent)
(import ../src/session :as session)
(import ../src/kernel/worker :as worker)
(import ../src/log :as log)
(import ../src/types :as types)
(import ../src/web :as web)
(import ../src/ai/models :as models)
(import ../src/runtime/runtime :as runtime)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-p6-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(defn fresh-dir [name] (def d (string tmp "/" name)) (os/mkdir d) d)

# ------------------------------------------------------------------
# Settings

(deftest settings-merge-and-only-the-global-file-allows-models
  (def dir (fresh-dir "set"))
  (def proj (fresh-dir "set/proj"))
  (os/mkdir (string proj "/.prime"))
  (os/mkdir (string proj "/.prime/agent"))
  (spit (string dir "/settings.json")
        (json/encode {:defaultModel "faux" :allowedModels ["faux" "claude-haiku-5-5"] :maxSteps 7 :future "kept"}))
  (spit (string proj "/.prime/agent/settings.json")
        (json/encode {:maxSteps 9 :allowedModels ["gpt-4.1"]}))
  (def s (settings/load dir proj))
  (is= ["faux" 9 ["faux" "claude-haiku-5-5"] true]
       [(s :defaultModel) (s :maxSteps) (s :allowedModels) (s :autoCompaction)])
  (is= "faux" (settings/assert-model-allowed s "faux"))
  (throws (settings/assert-model-allowed s "gpt-4.1") "blocked by the daemon model allowlist"))

(deftest the-global-file-chooses-the-shell-bash-runs-on
  (def dir (fresh-dir "shell-choice"))
  (defn choice [text] (spit (string dir "/settings.json") text) (settings/shell-choice dir))
  (is= [{:kind :builtin} {:kind :system :path "/bin/sh"} {:kind :system :path "/bin/bash"}
        {:kind :builtin} {:kind :system :path "/bin/zsh"}]
       [(choice "{}") (choice `{"shell": "system"}`) (choice `{"shellPath": "/bin/bash"}`)
        (choice `{"shell": "builtin", "shellPath": "/bin/bash"}`) (choice `{"shell": "system", "shellPath": "/bin/zsh"}`)])
  (throws (choice `{"shell": "fish"}`) "shell must be"))

(deftest wrong-typed-settings-load-as-unset-and-malformed-files-name-the-file
  (def dir (fresh-dir "bad"))
  (spit (string dir "/settings.json") `{"maxSteps": "many"}`)
  (is= 50 ((settings/load dir) :maxSteps))
  (spit (string dir "/settings.json") `{"maxSteps": `)
  (throws (settings/load dir) "settings.json"))

(deftest settings-register-extra-models
  (settings/register-models {:models [{:id "local-x" :provider "openai" :context 8000 :max-output 1000
                                       :input-price 0 :output-price 0}]})
  (is= 8000 ((models/find-model "local-x") :context)))

(deftest the-live-catalog-refreshes-in-the-background
  (def hold (ev/chan))
  (def server (http/serve "127.0.0.1" 0
                          (fn [_] (ev/take hold)
                            {:status 200
                             :body (json/encode {:schemaVersion 1
                                                 :models [{:id "live-1" :name "Live 1" :api "anthropic-messages"
                                                           :provider "anthropic" :baseUrl "https://api.anthropic.com"
                                                           :reasoning false :input ["text"] :contextWindow 5 :maxTokens 1
                                                           :cost {:input 0 :output 0 :cacheRead 0 :cacheWrite 0}}]})})))
  (def dir (fresh-dir "cat"))
  (spit (string dir "/settings.json")
        (json/encode {:catalogUrl (string "http://127.0.0.1:" (in (net/localname server) 1) "/c")}))
  (defer (:close server)
    # The runtime is made while the catalog server hangs.
    (def rt (runtime/make-runtime dir :launch-env {"PI_OFFLINE" "0"}))
    (throws (models/find-model "live-1") "unknown model")
    (ev/give hold true)
    (var found nil)
    (for _ 0 100 (set found (try (models/find-model "live-1") ([_] nil))) (when found (break)) (ev/sleep 0.02))
    (is= 5 (found :context))
    (runtime/shutdown rt)))

# ------------------------------------------------------------------
# Compaction

(def big (string/repeat "x" 400)) # about 100 tokens

(deftest the-cut-lands-on-a-user-message
  (def msgs [{:role :user :text big}
             {:role :assistant :text big :calls [{:id "a" :code "1"}]}
             {:role :tool :id "a" :text big}
             {:role :user :text big}
             {:role :assistant :text big :calls [{:id "b" :code "2"}]}
             {:role :tool :id "b" :text big}])
  (is= 3 (compaction/cut-point msgs 150))
  (is= 0 (compaction/cut-point msgs 10000))
  (is= 3 (compaction/cut-point msgs 1)))

(deftest fold-applies-markers-in-order
  (def recs [{:role :user :text "1"} {:role :assistant :text "2"} {:role :user :text "3"}
             {:role :compaction :summary "S" :kept 1}
             {:role :assistant :text "4"}])
  (is= [(string compaction/summary-prefix "S") "3" "4"]
       (tuple/slice (map |($ :text) (compaction/fold recs)))))

(deftest auto-compaction-summarizes-before-the-request-that-would-overflow
  (def events @[])
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp) :compact-keep-tokens 50
            # A 10,000-token window with nothing reserved: the threshold is
            # its retention floor (2,051 tokens), which the prompt passes.
            :model ((models/register {:id "faux-small" :provider :faux :context 10000 :max-output 100
                                      :input-price 0 :output-price 0}) :id)
            :compact-reserve-tokens 0 :compact-threshold 0.01 :on-event |(array/push events ($ :type))
            :script @[{:text "first answer"} {:text "SUMMARY-TEXT"} {:text "second answer"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s big)
    (is= {:text "second answer" :steps 1 :stop :answered} (agent/run-turn s big))
    (is (string/has-prefix? (string compaction/summary-prefix "SUMMARY-TEXT\n\n<user-messages>") (get-in s [:messages 0 :text])))
    (is= [:user :assistant] (tuple/slice (map |($ :role) (slice (s :messages) 1))))
    (is (index-of :compaction events))))

(deftest a-cell-asks-for-compaction-and-revival-keeps-it
  (def dir (fresh-dir "cmp"))
  (def st (log/open (string dir "/agent.wal")))
  (def opts {:dir dir :create true :cwd tmp :model "faux" :compact-keep-tokens 10
             :script @[{:text "one"}
                       {:code "(compact :focus \"names\")"} {:text "SUM"} {:text "two"}]})
  (def s (session/open st "c1" opts))
  (session/turn st s big)
  (session/turn st s "now compact")
  (def live (tuple/slice (map |($ :text) (s :messages))))
  (session/close s)
  (def s2 (session/open st "c1" {:dir dir}))
  (defer (session/close s2)
    # The revived conversation is the compacted one, then the reset notice.
    (is= live (tuple/slice (map |($ :text) (slice (s2 :messages) 0 (length live)))))
    (is (string/has-prefix? (string compaction/summary-prefix "SUM\n\n<user-messages>") (get-in s2 [:messages 0 :text])))))

(deftest the-step-budget-setting-bounds-a-sessions-cells
  (def dir (fresh-dir "budget"))
  (spit (string dir "/settings.json") (json/encode {:kernelCellStepBudget 1000}))
  (def st (log/open (string dir "/agent.wal")))
  (def s (session/open st "b1" {:dir dir :create true :cwd tmp :model "faux"}))
  (defer (session/close s)
    (is= "{:limit 1000 :used 0}"
         ((worker/kernel-eval (s :kernel) "(session-info \"step-budget\")") :value))))

# ------------------------------------------------------------------
# Web

(defn site []
  (def pages
    {"/" `<html><title>Home</title><body><p>Welcome</p><a href="/a">A</a><a href="b">B</a><a href="https://other.example/">X</a></body></html>`
     "/a" `<html><title>A</title><p>Page A &amp; more</p><a href="/">home</a></html>`
     "/b" `<html><title>B</title><script>no()</script><p>Page B</p></html>`})
  (def server
    (http/serve "127.0.0.1" 0
                (fn [req]
                  (cond
                    (= (req :target) "/old") {:status 301 :headers {"Location" "/a"}}
                    (= (req :target) "/search")
                    {:status 200 :headers {"Content-Type" "application/json"}
                     :body (json/encode {:organic [{:title "R" :link "https://r.example" :snippet "s"}]
                                         :echo (req :body)})}
                    (pages (req :target)) {:status 200 :headers {"Content-Type" "text/html"} :body (pages (req :target))}
                    {:status 404 :body "no"}))))
  [server (string "http://127.0.0.1:" (in (net/localname server) 1))])

(defn web-session [env script &opt policy]
  (agent/open-session {:scope (types/make-scope :cwd tmp :env env) :script script :policy policy}))

(deftest web-read-follows-redirects-and-reads-text
  (def [server base] (site))
  (defer (:close server)
    (def p (web/read-page (types/make-scope :cwd tmp) (string base "/old")))
    (is= [(string base "/a") "A" (string "Page A & more\n\n[home](" base "/)") [(string base "/")]]
         [(p :url) (p :title) (p :text) (p :links)])))

(deftest web-tools-run-in-cells-and-respect-trust
  (def [server base] (site))
  (defer (:close server)
    (def s (web-session {"SERPER_API_KEY" "k" "SERPER_ENDPOINT" (string base "/search")}
                        @[{:code (string "(map |($ :url) ((web-crawl \"" base "/\") :pages))")}
                          {:code "(web-search \"janet lang\" :count 3)"}
                          {:text "ok"}]))
    (defer (agent/close-session s)
      (agent/run-turn s "go")
      (is= (string/format "%q" @[(string base "/") (string base "/a") (string base "/b")])
           (get-in s [:messages 2 :text]))
      (is (string/find `{:snippet "s" :title "R" :url "https://r.example"}` (get-in s [:messages 4 :text]))))
    (def u (web-session {} @[{:code (string "(web-read \"" base "/\")")} {:text "ok"}] {:trust :untrusted}))
    (defer (agent/close-session u)
      (agent/run-turn u "go")
      (is (string/find "refused for an untrusted turn: (web-read" (get-in u [:messages 2 :text]))))))

(deftest web-search-names-the-missing-configuration
  (throws (web/search (types/make-scope :cwd tmp) "q" 3) "no search provider is configured"))

(report)
