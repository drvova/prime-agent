(use ./harness)
(import ../src/tui :as tui)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-cli-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(def bin (string (os/cwd) "/bin/prime-agent"))

(defn type-keys [ed keys]
  (var e ed) (var last nil)
  (each k keys (def [e2 a] (tui/edit e k)) (set e e2) (set last a))
  [e last])

(deftest keys-decode-escapes-controls-and-utf8
  (is= [:up "a" "é" :enter :delete :ctrl-c :backspace]
       (tuple/slice (tui/decode-keys "\e[Aaé\r\e[3~\x03\x7f"))))

(deftest editor-edits-submits-and-recalls-history
  (def [e1 a1] (type-keys (tui/editor) ["h" "i" :left "x" :end "!"]))
  (is= "hxi!" (tui/editor-text e1))
  (is= nil a1)
  (def [e2 a2] (tui/edit e1 :enter))
  (is= [:submit "hxi!"] a2)
  (is= "" (tui/editor-text e2))
  (def [e3 _] (type-keys e2 [:up]))
  (is= "hxi!" (tui/editor-text e3))
  (is= 4 (e3 :cursor))
  (def [e4 _] (type-keys (tui/editor) ["a" " " "b" "c" :ctrl-w]))
  (is= "a " (tui/editor-text e4))
  (is= :quit (last (tui/edit (tui/editor) :ctrl-d))))

(deftest stream-events-render
  (is= "hi" (tui/render-event {:type "text" :delta "hi"}))
  (is (string/find "(+ 1 2)" (tui/render-event {:type "call" :code "(+ 1 2)"})))
  (is (string/find "3" (tui/render-event {:type "result" :status "ok" :value "3"})))
  (is= "" (tui/render-event {:type "unknown"})))

(defn run-cli [args env &opt stdin]
  (def p (os/spawn [(or (dyn *executable*) "janet") bin ;args] :pe (merge (os/environ) env {:out :pipe :err :pipe}
                                                                (if stdin {:in :pipe} {}))))
  (when stdin (:write (p :in) stdin) (:close (p :in)))
  (def out (ev/read (p :out) :all))
  (def err (ev/read (p :err) :all))
  {:code (os/proc-wait p) :out (string out) :err (string err)})

(def script (string tmp "/script.json"))
(spit script (json/encode [{:code "(+ 40 2)"} {:text "answer 42"}]))

(deftest print-mode-runs-a-turn
  (def r (run-cli ["-p" "--model" "faux" "--script" script "what?"] {"PRIME_AGENT_DIR" (string tmp "/p")}))
  (is= 0 (r :code))
  (is= "answer 42\n" (r :out)))

(deftest rpc-mode-answers-lines
  (def dir (string tmp "/r"))
  (def r (run-cli ["--mode" "rpc"] {"PRIME_AGENT_DIR" dir}
                  (string (json/encode {:id 1 :method "sessions.list" :params {}}) "\n")))
  (is= 0 (r :code))
  (is= {:id 1 :result []} (json/decode (first (string/split "\n" (r :out))))))

(deftest daemon-starts-reports-and-shuts-down
  (def dir (string tmp "/d"))
  (os/mkdir dir)
  (def env (merge (os/environ) {"PRIME_AGENT_DIR" dir}))
  (def d (os/spawn [(or (dyn *executable*) "janet") bin "--mode" "daemon"] :pe (merge env {:out :pipe :err :pipe})))
  (var up false)
  (for _ 0 200 (when (os/stat (string dir "/daemon.port")) (set up true) (break)) (ev/sleep 0.05))
  (is up)
  (def s (run-cli ["status"] {"PRIME_AGENT_DIR" dir}))
  (is= 0 (s :code))
  (is (string/find "current" (s :out)))
  (is= 0 ((run-cli ["shutdown" "--force"] {"PRIME_AGENT_DIR" dir}) :code))
  (is= 0 (os/proc-wait d))
  (is= "No background services found.\n" ((run-cli ["status"] {"PRIME_AGENT_DIR" dir}) :out)))

(report)
