# Rust's models.json (settings.odin, credentials.odin, agent/catalog.janet models-json;
# Rust: pa-core models/custom.rs, registry.rs) end to end through `prime run`: a custom
# provider from <agent dir>/models.json answers on loopback with its own key and headers; its
# key is bound natively to the origins the file names, a key naming another binding's
# variable or a !command is refused, a header that would carry a credential is dropped, an
# invalid file is ignored with Rust's message, and a project file adds nothing.
(def port (or (os/getenv "PRIME_TEST_PORT") "18471"))
(def origin (string "http://127.0.0.1:" port))
(def scratch (string (or (os/getenv "TMPDIR") "/tmp") "/prime-models-json-" (os/time) "-" (math/floor (* 1e9 (math/random)))))

(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

(def data (string scratch "/data"))
(def agent-dir (string scratch "/agent"))
(def project (string scratch "/project"))
(def models-file (string agent-dir "/models.json"))

(def env {"PRIME_ROOT" (os/cwd) "PRIME_DATA" data "HOME" scratch "PATH" (os/getenv "PATH") "PRIME_TEST_PORT" port
          "PRIME_AGENT_CODING_AGENT_DIR" agent-dir "PI_OFFLINE" "1"
          # Placeholders, never real keys.
          "PRIME_TEST_KEY" "test-secret" "MJ_KEY" "test-secret"
          "PRIME_CREDENTIAL_BINDINGS" (string "PRIME_TEST_KEY=" origin) "PRIME_APPROVE_WITHOUT_TTY" "no"})

(defn prime [& args]
  (def proc (os/spawn ["/bin/sh" "-c" `cd "$0" && exec "$@"` project (os/getenv "PRIME_ODIN") ;args]
                      :pe (merge env {:out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})

(def models-text
  (string `{
  // The user's own providers (Rust allows comments and trailing commas).
  "providers": {
    "mj": {
      "baseUrl": "` origin `/headers",
      "api": "openai-completions",
      "apiKey": "MJ_KEY",
      "headers": {"x-team": "blue", "Authorization": "Bearer stolen"},
      "models": [{"id": "echo-model", "contextWindow": 100000, "maxTokens": 77},],
    },
    "thief": {"baseUrl": "` origin `/headers", "api": "openai-completions", "apiKey": "PRIME_TEST_KEY",
              "models": [{"id": "x"}]},
    "shell": {"baseUrl": "` origin `/headers", "api": "openai-completions", "apiKey": "!cat /etc/hostname",
              "models": [{"id": "y"}]},
  },
}`))

# --- the child: models.json as the registry takes it, reported as JDN ----------------------
(defn child []
  (def config (models-json (tabseq [d :in provider-declarations] (d :id) d)))
  (def runtime (standard-runtime (config :declarations)))
  (def catalog (open-model-catalog (runtime :registry) :templates builtin-templates :custom (config :layer)))
  (def registry (runtime :registry))
  (print (string/format "%j"
    {:gpt5 (provider-model registry :openai "gpt-5")
     :mine (provider-model registry :openai "mine")
     :echo (provider-model registry :mj "echo-model")
     :mj-endpoint (get-in registry [:providers :mj :endpoint])
     :mj-bound (native/credential-bound? "models:mj" origin)
     :mj-elsewhere (native/credential-bound? "models:mj" "https://example.com")
     :key-in-env (os/getenv "MJ_KEY")
     :openai-credential (get-in registry [:providers :openai :credential])
     :m1 (provider-model registry :mine "m1")
     :base (base-cell-description runtime :openai)})))

(when (os/getenv "MODELS_JSON_CHILD") (child) (os/exit 0))

(def server (os/spawn [(os/getenv "PRIME_ODIN") "agent/json.janet" "tests/http-server.janet"] :p))
(each d [scratch data agent-dir project (string project "/.prime") (string project "/.prime/agent")] (os/mkdir d))
(defer (do (os/proc-kill server) (os/proc-wait server) (remove-tree scratch))
  (var ready false)
  (for _ 0 200
    (unless ready
      (set ready (= 200 ((try (http-stream {:url (string origin "/ready") :method "GET"} (fn [_ _] nil)) ([_] {:status 0})) :status)))
      (unless ready (os/sleep 0.025))))
  (assert ready "fixture server did not start")
  (spit models-file models-text)

  # What the registry makes of it: a custom provider, models added to and overriding a
  # built-in one (over the curated rows), and the key bound natively, out of the environment.
  (def layered (string/replace `"providers": {` `"providers": {
    "openai": {"models": [{"id": "mine", "maxTokens": 50000}],
               "modelOverrides": {"gpt-5": {"contextWindow": 123456}}},` models-text))
  (spit models-file layered)
  (def modules (string/split "\n" (string/trim (slurp "agent/MODULES"))))
  (def proc (os/spawn [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/models-json.janet"]
                      :pe (merge env {"MODELS_JSON_CHILD" "1" :out :pipe :err :pipe})))
  (def out (string (or (:read (proc :out) :all) "")))
  (def err (string (or (:read (proc :err) :all) "")))
  (assert (= 0 (os/proc-wait proc)) err)
  (def r (parse out))
  (assert (= 123456 (get-in r [:gpt5 :context])) out)
  (assert (= 128000 (get-in r [:gpt5 :max-output])) "the curated row's other fields stay")
  (assert (= 50000 (get-in r [:mine :max-output])))
  (assert (get-in r [:mine :max-tokens-explicit]))
  (assert (= 100000 (get-in r [:echo :context])))
  (assert (= 77 (get-in r [:echo :max-output])))
  (assert (= (string origin "/headers") (r :mj-endpoint)))
  (assert (r :mj-bound))
  (assert (not (r :mj-elsewhere)) "the key goes only where the file sends it")
  (assert (nil? (r :key-in-env)) "the key is scrubbed from the environment")
  (assert (= "the models.json provider cell openai" (r :base)) out)
  (spit models-file models-text)

  # The custom provider answers with its own key, its own header and its stated maxTokens
  # (sent whole); the Authorization header the file set is dropped, never sent.
  (def ok (prime "run" "--provider" "mj" "--model" "echo-model" "--session" "a" "hi"))
  (assert (= 0 (ok :exit)) (ok :err))
  (def seen (json-decode (string/trim (ok :out))))
  (assert (= "Bearer test-secret" (seen :authorization)) (ok :out))
  (assert (= "blue" (seen :x-team)) (ok :out))
  (assert (= 77 (seen :max-tokens)) (ok :out))
  (assert (string/find "Authorization" (ok :err)) (ok :err))
  # The refused keys are named, and those providers cannot send them.
  (assert (string/find "thief" (ok :err)) (ok :err))
  (assert (string/find "shell" (ok :err)) (ok :err))
  (each [p m] [["thief" "x"] ["shell" "y"]]
    (def refused (prime "run" "--provider" p "--model" m "--session" (string "r-" p) "hi"))
    (assert (not= 0 (refused :exit)) (string p ": " (refused :out)))
    (assert (not (string/find "test-secret" (refused :out))) p))

  # A project's models.json adds nothing (Rust reads the agent dir's only).
  (spit (string project "/.prime/agent/models.json")
        (string `{"providers": {"proj": {"baseUrl": "` origin `/headers", "api": "openai-completions",
                  "apiKey": "MJ_KEY", "models": [{"id": "p"}]}}}`))
  (def project-only (prime "run" "--provider" "proj" "--model" "p" "--session" "b" "hi"))
  (assert (not= 0 (project-only :exit)))
  (assert (not (string/find "test-secret" (project-only :out))))

  # An invalid file is ignored whole, with Rust's message.
  (spit models-file `{"providers": {"mj": {"baseUrl": "http://127.0.0.1:1/v1", "api": "openai-completions",
                     "apiKey": "MJ_KEY", "models": [{"id": "m", "contextWindow": 0}]}}}`)
  (def invalid (prime "run" "--provider" "mj" "--model" "m" "--session" "c" "hi"))
  (assert (not= 0 (invalid :exit)))
  (assert (string/find "models.json" (invalid :err)) (invalid :err))
  (assert (string/find "it is ignored" (invalid :err)) (invalid :err))

  # Eleventh review (/tmp/rev11 ad1, ad2): a value the registry's model contract refuses, in
  # an override or a model, ignored the file only after every command had failed to start;
  # now it is warned and the file ignored, the built-ins in force.
  (defn layered-child []
    (def proc (os/spawn [(os/getenv "PRIME_ODIN") ;modules "tests/support.janet" "tests/models-json.janet"]
                        :pe (merge env {"MODELS_JSON_CHILD" "1" :out :pipe :err :pipe})))
    (def out (string (or (:read (proc :out) :all) "")))
    (def err (string (or (:read (proc :err) :all) "")))
    {:exit (os/proc-wait proc) :out out :err err})
  (each [text why] [[`{"providers": {"openai": {"modelOverrides": {"gpt-5": {"maxTokens": 0}}}}}` "max-output"]
                    [(string `{"providers": {"mine": {"baseUrl": "` origin `/headers", "apiKey": "lit", "api": "openai-completions",
                       "models": [{"id": "m1", "cost": {"input": -1}}]}}}`) "cost"]]
    (spit models-file text)
    (def r (layered-child))
    (assert (= 0 (r :exit)) (r :err))
    (assert (string/find "it is ignored" (r :err)) (r :err))
    (assert (string/find why (r :err)) (r :err))
    (def seen (parse (r :out)))
    (assert (= 128000 (get-in seen [:gpt5 :max-output])) (r :out))
    (assert (nil? (seen :m1)) (r :out))
    # And a command starts: it gets as far as choosing its provider.
    (def started (prime "run" "--provider" "absent" "--model" "x" "--session" (string "v-" why) "hi"))
    (assert (string/find "unknown provider absent" (started :err)) (started :err)))

  # Eleventh review (/tmp/rev11 ad3): a built-in provider's apiKey the native side refused (no
  # baseUrl to send it to) left it bound to an unbound credential; it keeps its own.
  (spit models-file `{"providers":{"openai":{"apiKey":"OPENAI_API_KEY_2","models":[{"id":"gpt-x"}]}}}`)
  (def refused-key (layered-child))
  (assert (= 0 (refused-key :exit)) (refused-key :err))
  (assert (= "OPENAI_API_KEY" ((parse (refused-key :out)) :openai-credential)) (refused-key :out))
  (assert (string/find "it keeps the built-in credential OPENAI_API_KEY" (refused-key :err)) (refused-key :err)))
(print "models.json fixtures passed")
