# The agent dir: where settings, auth, sessions and the store live
# (`pa_types::platform::dirs`, `pa-cli` `config.rs` `get_agent_dir`).
#
# A Janet release installed over a Rust one opens the Rust release's agent
# dir, so it finds the same sessions, settings, auth and agent.db: the
# `--agent-dir` flag, else PRIME_AGENT_CODING_AGENT_DIR (a leading `~` or
# `~/` expanded against HOME, as the Rust build expands it), else
# PRIME_AGENT_DIR (the Janet build's own override, kept for its installs),
# else <HOME>/.prime/agent.
#
# Earlier Janet builds kept <HOME>/.prime-agent. The first launch that
# resolves the default dir moves what that dir holds into it once: each
# entry the new dir does not have is renamed over (never copied, never
# overwritten), a directory both hold is merged entry by entry the same
# way; an entry the new dir already holds (a Rust install's settings.json
# or auth.json) stays where it was, so nothing is lost, and
# the move's record, <old>/moved.json, names the new dir and what stayed.
# An old dir whose daemon is still running is left alone and used as it is,
# until that daemon stops.

(import ./std/json :as json)
(import ./lease :as lease)

(def env-var "The Rust build's agent dir override." "PRIME_AGENT_CODING_AGENT_DIR")
(def janet-env-var "The Janet build's own agent dir override." "PRIME_AGENT_DIR")
(def config-dir-name "The agent dir under the home directory." ".prime/agent")
(def old-dir-name "Where earlier Janet builds kept the agent dir, under the home directory." ".prime-agent")
(def moved-record "The record of the one-time move, in the old dir." "moved.json")

(def- transient
  "Old-dir entries that belong to a running process, never moved."
  ["session-leases" "daemon.port" "daemon.token" moved-record])

(defn- non-empty [x] (when (and x (not (empty? x))) x))

(defn expand-tilde
  "A leading `~` or `~/` expanded against `home`; any other value as it is (`~foo` is not an expansion)."
  [path home]
  (cond
    (nil? home) path
    (= path "~") home
    (string/has-prefix? "~/" path) (string home (string/slice path 1))
    path))

(defn move-old-dir
  ```Move the earlier Janet build's agent dir `old` into `new` once (see the
  module's notes). Returns the dir to use: `new`, or `old` while a daemon
  still holds it. A move already made (or nothing to move) changes nothing.```
  [old new]
  (if (or (not= :directory (os/stat old :mode)) (os/stat (string old "/" moved-record)))
    new
    (let [held (try (lease/acquire old (string old "/daemon") "agent dir move") ([_] nil))]
      (if (nil? held)
        old
        (defer (lease/release held)
          # Each directory on the way to `new` (<HOME>/.prime may not exist yet).
          (reduce (fn [above part]
                    (def dir (string above "/" part))
                    (unless (os/stat dir) (os/mkdir dir))
                    dir)
                  (if (string/has-prefix? "/" new) "" ".")
                  (filter |(not (empty? $)) (string/split "/" new)))
          (def moved @[])
          (def kept @[])
          # A directory both hold (skills/, prompts/) is merged entry by
          # entry, so what only the old one holds is not left behind.
          (defn move-entries [rel names]
            (each name (sort names)
              (def path (string rel name))
              (def from (string old "/" path))
              (def target (string new "/" path))
              (cond
                (nil? (os/lstat target))
                (let [[ok err] (protect (os/rename from target))]
                  (if ok (array/push moved path) (array/push kept [path (string err)])))
                (and (= :directory (os/stat target :mode)) (= :directory (os/lstat from :mode)))
                (move-entries (string path "/") (os/dir from))
                (array/push kept [path "the new dir has its own"]))))
          (move-entries "" (filter |(not (index-of $ transient)) (os/dir old)))
          (spit (string old "/" moved-record)
                (json/encode {:movedTo new :at (os/strftime "%Y-%m-%dT%H:%M:%SZ") :moved moved
                              :kept (map |{:name ($ 0) :reason ($ 1)} kept)}))
          new)))))

(defn resolve
  ```The agent dir for the `--agent-dir` flag's value `flag` (or nil) and the
  launch environment `env`; resolving the default dir makes the one-time
  move of an earlier Janet build's dir. Raises when neither HOME nor an
  override names one.```
  [flag env]
  (def home (non-empty (get env "HOME")))
  (cond
    (non-empty flag) flag
    (non-empty (get env env-var)) (expand-tilde (get env env-var) home)
    (non-empty (get env janet-env-var)) (get env janet-env-var)
    home (move-old-dir (string home "/" old-dir-name) (string home "/" config-dir-name))
    (errorf "HOME or %s is required for agent settings" env-var)))
