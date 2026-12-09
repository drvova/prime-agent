# The agent dir a Janet release opens (pa_types `dirs.rs` tests): the Rust
# release's, so an upgrade finds its sessions, and the earlier Janet build's
# dir moved into it once, losing nothing.
(use ./harness)
(import ../src/std/json :as json)
(import ../src/agent_dir :as agent-dir)
(import ../src/lease :as lease)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-agent-dir-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest the-rust-overrides-and-default-resolve-as-the-rust-build-resolves-them
  (is= "/flag" (agent-dir/resolve "/flag" {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "/opt/state"}))
  (is= "/opt/state" (agent-dir/resolve nil {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "/opt/state" "PRIME_AGENT_DIR" "/j"}))
  (is= "/h/state" (agent-dir/resolve nil {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "~/state"}))
  (is= "/h" (agent-dir/resolve nil {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "~"}))
  (is= "~foo" (agent-dir/resolve nil {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "~foo"}))
  # An empty override is no override.
  (is= "/j" (agent-dir/resolve nil {"HOME" "/h" "PRIME_AGENT_CODING_AGENT_DIR" "" "PRIME_AGENT_DIR" "/j"}))
  (def home (string tmp "/fresh"))
  (os/mkdir home)
  (is= (string home "/.prime/agent") (agent-dir/resolve nil {"HOME" home}))
  (throws (agent-dir/resolve nil {}) "HOME or PRIME_AGENT_CODING_AGENT_DIR is required"))

(deftest an-earlier-janet-dir-moves-once-and-a-rust-installs-files-win
  (def home (string tmp "/upgrade"))
  (def old (string home "/.prime-agent"))
  (def new (string home "/.prime/agent"))
  (each d [home old (string home "/.prime") new (string old "/orphans") (string old "/skills") (string new "/skills")] (os/mkdir d))
  # A directory both hold is merged: the old one's own skill comes over.
  (spit (string old "/skills/janet.md") "janet skill")
  (spit (string new "/skills/rust.md") "rust skill")
  (spit (string old "/agent.wal") "janet store")
  (spit (string old "/orphans/s.jsonl") "journal")
  (spit (string old "/settings.json") "{\"janet\":true}")
  (spit (string new "/settings.json") "{\"rust\":true}")
  (spit (string new "/agent.db") "SQLite format 3\0")
  (is= new (agent-dir/resolve nil {"HOME" home}))
  (is= "janet store" (string (slurp (string new "/agent.wal"))))
  (is= "journal" (string (slurp (string new "/orphans/s.jsonl"))))
  (is= "{\"rust\":true}" (string (slurp (string new "/settings.json"))))
  # What the new dir had stays, and so does the old dir's own copy of it.
  (is= "{\"janet\":true}" (string (slurp (string old "/settings.json"))))
  (def record (json/decode (slurp (string old "/moved.json"))))
  (is= @["janet skill" "rust skill"] (map |(string (slurp (string new "/skills/" $))) ["janet.md" "rust.md"]))
  (is= {:movedTo new :moved ["agent.wal" "orphans" "skills/janet.md"] :kept [{:name "settings.json" :reason "the new dir has its own"}]}
       {:movedTo (record :movedTo) :moved (record :moved) :kept (record :kept)})
  # Once: a later Janet file in the old dir is not moved again.
  (spit (string old "/late.json") "{}")
  (is= new (agent-dir/resolve nil {"HOME" home}))
  (is (nil? (os/stat (string new "/late.json")))))

(deftest an-old-dir-whose-daemon-runs-is-used-as-it-is
  (def home (string tmp "/running"))
  (def old (string home "/.prime-agent"))
  (os/mkdir home)
  (os/mkdir old)
  (spit (string old "/agent.wal") "janet store")
  (def held (lease/acquire old (string old "/daemon") "daemon"))
  (is= old (agent-dir/resolve nil {"HOME" home}))
  (is (os/stat (string old "/agent.wal")))
  (lease/release held)
  (is= (string home "/.prime/agent") (agent-dir/resolve nil {"HOME" home}))
  (is (os/stat (string home "/.prime/agent/agent.wal"))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
