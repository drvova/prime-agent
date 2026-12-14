# runtime_daemon_e2e's create.rs against the Janet daemon: a session opens
# on an agent dir with no provider signed in (its state names the model it
# runs on), and a new session whose saved default model is not available
# starts on the built-in default and says so in its state.
(use ./harness)
(use ./daemon_bed)

(defn state-of [call work]
  (def sid ((call "session.create" {:cwd work}) :id))
  (call "session.snapshot" {:id sid :shape "state"}))

(deftest a-session-opens-with-no-provider-signed-in
  (with-daemon [c call dir "no-provider"]
    (def st (state-of call (fresh-dir "no-provider-work")))
    (is= ["claude-sonnet-5-5" nil] [(st :model) (st :modelFallbackMessage)])))

(deftest a-session-off-an-unavailable-default-says-which-model-it-runs-on
  (with-daemon [c call dir "fallback"]
    # A private Prime Inference id no catalog lists.
    (spit (string dir "/settings.json") `{"defaultProvider": "prime-inference", "defaultModel": "internal/glm-5.3-fast"}`)
    (def st (state-of call (fresh-dir "fallback-work")))
    (is= ["claude-sonnet-5-5"
          "Default model prime-inference/internal/glm-5.3-fast is not available. Using anthropic/claude-sonnet-5-5"]
         [(st :model) (st :modelFallbackMessage)])))

(remove-root)
(report)
