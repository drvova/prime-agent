(use ./harness)
(import ../src/log :as log)
(import ../src/session :as session)
(import ../src/lease :as lease)
(import ../src/std/sha256 :as sha256)
(import ../src/std/json :as json)
(import ../src/sources :as sources)
(import ../src/kernel/worker :as w)
(import ../src/std/http :as http)
(use ../src/dsl)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-store-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest crc32-matches-the-standard
  (is= 0xCBF43926 (log/crc32 "123456789")))

(deftest streams-and-keys-survive-reopening
  (def p (string tmp "/a.wal"))
  (def st (log/open p))
  (is= 0 (log/append st "t/1" {:role "user" :text "hi"}))
  (is= 1 (log/append st "t/1" {:role "assistant" :text "yo"}))
  (log/put-key st "session/1" {:id "1"})
  (log/put-key st "gone" 1)
  (log/delete-key st "gone")
  (log/close st)
  (def st2 (log/open p))
  (is= @[{:role "user" :text "hi"} {:role "assistant" :text "yo"}] (log/read-stream st2 "t/1"))
  (is= @[{:role "assistant" :text "yo"}] (log/read-stream st2 "t/1" 1))
  (is= {:id "1"} (log/get-key st2 "session/1"))
  (is (nil? (log/get-key st2 "gone")))
  (log/close st2))

(deftest a-torn-tail-is-cut-back-to-the-last-good-record
  (def p (string tmp "/b.wal"))
  (def st (log/open p))
  (log/append st "s" 1)
  (log/append st "s" 2)
  (log/close st)
  # A crash mid-write: half a record at the end.
  (def full (log/frame `{"op":"append","s":"s","v":3}`))
  (spit p (string (slurp p) (string/slice full 0 20)) :w)
  (def st2 (log/open p))
  (is= @[1 2] (log/read-stream st2 "s"))
  (is= 20 (st2 :repaired))
  (log/append st2 "s" 4)
  (log/close st2)
  (is= @[1 2 4] (log/read-stream (log/open p) "s")))

(deftest a-corrupt-record-ends-the-valid-prefix
  (def p (string tmp "/c.wal"))
  (def st (log/open p))
  (log/append st "s" "aaaa")
  (log/append st "s" "bbbb")
  (log/close st)
  (def text (string (slurp p)))
  (spit p (string/replace "bbbb" "bxbb" text))
  (is= @["aaaa"] (log/read-stream (log/open p) "s")))

(deftest compaction-keeps-only-live-records
  (def p (string tmp "/d.wal"))
  (def st (log/open p))
  (for i 0 50 (log/put-key st "k" i))
  (log/append st "s" "x")
  (log/compact st)
  (is= 2 (st :records))
  (log/put-key st "k2" true)
  (log/close st)
  (def st2 (log/open p))
  (is= [49 true @["x"]] [(log/get-key st2 "k") (log/get-key st2 "k2") (log/read-stream st2 "s")]))

(deftest leases-exclude-and-stale-ones-are-taken-over
  (def path (string tmp "/sessions/s1.jsonl"))
  (def l (lease/acquire tmp path "s1"))
  (is= (lease/lease-directory tmp path) (l :dir))
  (is (string/has-suffix? (string (sha256/digest (lease/canonical-session-path path)) ".lock") (l :dir)))
  (throws (lease/acquire tmp path "s1") (string "Session is already active in s1: " (l :session-path)))
  (lease/release l)
  (lease/release (lease/acquire tmp path))
  # An owner whose process is gone (pid 0x7ffffff0 does not exist), and one
  # whose pid now names another process (its start identity differs).
  (each owner [{:version 1 :token "t" :pid 2147483632 :sessionPath path}
               {:version 1 :token "t" :pid (lease/own-pid) :processStartId "proc:1" :sessionPath path}]
    (def dir (lease/lease-directory tmp path))
    (os/mkdir dir)
    (spit (string dir "/owner.json") (json/encode owner))
    (is= nil (lease/live-owner tmp path))
    (lease/release (lease/acquire tmp path "s1")))
  # A live owner without a session id is named by its pid.
  (def dir (lease/lease-directory tmp path))
  (os/mkdir dir)
  (spit (string dir "/owner.json") (json/encode {:version 1 :token "t" :pid (lease/own-pid) :sessionPath path}))
  (throws (lease/acquire tmp path) (string "another process (pid " (lease/own-pid) ")"))
  (is= 0 (lease/reclaim-dead-owner-leases tmp))
  (spit (string dir "/owner.json") (json/encode {:version 1 :token "t" :pid 2147483632 :sessionPath path}))
  (is= 1 (lease/reclaim-dead-owner-leases tmp))
  (is= nil (os/stat dir)))

(deftest a-session-hosted-by-a-rust-daemon-is-held-while-its-host-lives
  # lease.rs: a hosted session's owner names a hosted id (no process) and
  # its daemon as `host`; the lease is the host's while the host lives.
  (def path (string tmp "/sessions/hosted.jsonl"))
  (def dir (lease/lease-directory tmp path))
  (defn owner-with [host]
    (os/mkdir dir)
    (spit (string dir "/owner.json")
          (json/encode {:version 1 :token "t" :pid (+ lease/hosted-pid-base 7) :processStartId "hosted:1:g"
                        :activeSessionId "s-hosted" :sessionPath path :host host})))
  (owner-with {:pid 1 :processStartId (lease/process-start-id 1)})
  (throws (lease/acquire tmp path) "Session is already active in s-hosted")
  (is= 0 (lease/reclaim-dead-owner-leases tmp))
  # A host whose pid now names another process, and no host at all: gone.
  (owner-with {:pid 1 :processStartId "proc:0"})
  (lease/release (lease/acquire tmp path "s1"))
  (owner-with nil)
  (lease/release (lease/acquire tmp path "s1")))

(deftest the-open-path-outlasts-a-fresh-guard-of-a-dead-holder
  # A holder killed mid-change leaves an owner that is gone and a brand-new
  # guard: the open waits the guard out (never stealing it early) and wins.
  (def path (string tmp "/sessions/guarded.jsonl"))
  (def dir (lease/lease-directory tmp path))
  (os/mkdir dir)
  (spit (string dir "/owner.json") (json/encode {:version 1 :token "t" :pid 2147483632 :sessionPath path}))
  (os/mkdir (string dir ".guard"))
  (def started (os/clock :monotonic))
  (def l (lease/acquire tmp path "s1"))
  (def waited (- (os/clock :monotonic) started))
  (is (>= waited (- lease/stale-guard-after 1.25)) (string "the fresh guard was not waited out: " waited))
  (is (nil? (os/stat (string dir ".guard"))))
  (lease/release l)
  (is (nil? (os/stat dir))))

(deftest a-stale-guard-of-a-live-owner-is-never-stolen
  (def path (string tmp "/sessions/live-guard.jsonl"))
  (def l (lease/acquire tmp path "s1"))
  (def guard (string (l :dir) ".guard"))
  (os/mkdir guard)
  (os/touch guard 1000 1000)
  # The release fails fast and leaves the lease; the open answers the owner.
  (lease/release l)
  (is (os/stat (l :dir)))
  (throws (lease/acquire tmp path) "Could not coordinate session lease")
  (is (os/stat guard))
  (os/rmdir guard)
  (lease/release l)
  (is (nil? (os/stat (l :dir)))))

(deftest sha256-matches-the-standard
  (is= ["e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"]
       [(sha256/digest "") (sha256/digest "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")]))

(deftest sessions-persist-and-revive-with-a-fresh-kernel
  (def p (string tmp "/agent.wal"))
  (def st (log/open p))
  (def opts {:dir tmp :create true :cwd tmp :model "faux"
             :script @[{:code "(def secret 41) (harness-put \"skill\" \"twice\" \"(defn twice [x] (* 2 x))\")"}
                       {:code "(harness-put \"memory\" \"pref\" \"user likes tabs\")"}
                       {:text "noted"}]})
  (def s (session/open st "sess1" opts))
  (is= {:text "noted" :steps 3 :stop :answered} (session/turn st s "remember"))
  (session/close s)
  # The process "dies": reopen the store from disk.
  (log/close st)
  (def st2 (log/open p))
  (def s2 (session/open st2 "sess1" {:dir tmp :script @[{:code "(twice 21)"} {:code "secret"} {:text "ok"}]}))
  (is= @[{:name "twice" :status :ok :error nil}] (s2 :skill-loads))
  (is= session/kernel-reset-notice ((last (s2 :messages)) :text))
  (session/turn st2 s2 "again")
  # The memory reaches the model in the harness digest delivered before the prompt.
  (is (string/find "- [local:pref] user likes tabs" ((last (filter |(= ($ :custom) "harness_digest") (s2 :messages))) :text)))
  (def texts (map |($ :text) (filter |(= ($ :role) :tool) (s2 :messages))))
  (is= ["42" "error: compile error: unknown symbol secret"] (tuple/slice texts -3 -1))
  (session/close s2)
  # The revived session's first turn carries the digest of the kept state.
  (is= 14 (length (session/load-messages (log/open p) "sess1"))))

(deftest a-sessions-own-harness-entries-reach-only-it
  # Rust's per-session harness store: an entry stays with the session that
  # kept it unless :global true puts it in the cross-session one.
  (def st (log/open (string tmp "/own-harness.wal")))
  (def a (session/open st "own-a" {:dir tmp :create true :cwd tmp :model "faux"
                                   :script @[{:code "(harness-put \"memory\" \"mine\" \"only here\") (harness-put \"memory\" \"ours\" \"everywhere\" :global true) (map |($ :name) (harness-query))"}
                                             {:text "kept"}]}))
  (session/turn st a "keep")
  (session/close a)
  (def b (session/open st "own-b" {:dir tmp :create true :cwd tmp :model "faux"
                                   :script @[{:code "[(map |($ :name) (harness-query)) (map |($ :name) (harness-query :global true)) (harness-get \"memory\" \"mine\") (harness-get \"memory\" \"global:ours\") (harness-get \"memory\" \"local:ours\" :global true)]"}
                                             {:text "read"}]}))
  (session/turn st b "read")
  (session/close b)
  (def c (session/open st "own-c" {:dir tmp :create true :cwd tmp :model "faux" :kept-nowhere true
                                   :script @[{:code "[(harness-query) (harness-get \"memory\" \"mine\")]"}
                                             {:code "(harness-put \"memory\" \"x\" \"y\")"} {:text "no"}]}))
  (session/turn st c "try")
  # Its reads find an empty store; only a write is refused.
  (def c-read ((find |(= ($ :role) :tool) (c :messages)) :text))
  (session/close c)
  (defn tool-text [s] ((last (filter |(= ($ :role) :tool) (s :messages))) :text))
  # A name written as the digest shows it, global:<name>, reads the
  # cross-session store; local:<name> leaves the store :global names.
  (is= ["@[\"mine\"]" "(@[] @[\"ours\"] nil \"everywhere\" \"everywhere\")" "(@[] nil)"
        "error: harness: an unsaved session has no store of its own: pass :global true"]
       [(tool-text a) (tool-text b) c-read (tool-text c)]))

(deftest watch-and-webhook-sources
  (def dir (string tmp "/watched"))
  (os/mkdir dir)
  (def seen (ev/chan 4))
  (def stop-w (sources/start-watch "w" dir |(ev/give seen $) :interval 0.05))
  (spit (string dir "/f.txt") "x")
  (is= [(string dir "/f.txt")] (tuple/slice ((ev/take seen) :changed)))
  (stop-w)
  (def hooks (ev/chan 4))
  (def hook (sources/start-webhook "h" "/hook" "s3cret" |(ev/give hooks $)))
  (def url (string "http://127.0.0.1:" (hook :port) "/hook"))
  (is= 401 ((http/request "POST" url {:body "x" :headers {"Authorization" "Bearer nope"}}) :status))
  (is= 202 ((http/request "POST" url {:body "{\"a\":1}" :headers {"Authorization" "Bearer s3cret"}}) :status))
  (def ev (ev/take hooks))
  (is= ["{\"a\":1}" :untrusted] [(ev :body) (ev :trust)])
  ((hook :stop)))

(def-source fs-changes "Changes under a folder." {:kind :watch :path "/nonexistent"} [ev] ev)

(deftest def-source-starts-through-start
  (def stop (sources/start fs-changes))
  (stop))

(os/execute ["rm" "-rf" tmp] :p)
(report)
