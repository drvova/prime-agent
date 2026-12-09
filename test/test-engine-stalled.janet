# Ported from pa-core session_engine/stalled_reply/tests.rs and auto_retry's
# stall and stream-drop continuations.
(use ./harness)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/engine/retry :as retry)
(import ../src/engine/stalled-reply :as stalled-reply)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-stalled-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)

(defn reply [stop text &opt calls]
  {:stop stop :message {:role :assistant :text text :calls (or calls [])}})

(deftest only-a-clean-stop-that-owes-its-announced-step-or-wrote-its-call-as-text-stalls
  (def texts
    [# Announced steps that never ran.
     "I found the bug in `parse_header`.\n\nLet me fix it now."
     "The build fails on a missing include.\nNext, I'll add it to `main.c`."
     "**Now let me run the test suite:**"
     "Here is the plan:"
     "Now I’ll patch the loader."
     # Calls written as text.
     "<tool_call>\n{\"name\": \"eval\", \"arguments\": {\"code\": \"(bash \\\"make\\\")\"}}\n</tool_call>"
     "Running it:\n```json\n{\"name\":\"eval\",\"arguments\":{\"code\":\"(fs-read \\\"a\\\")\"}}\n```"
     "[TOOL_CALLS][{\"name\": \"eval\"}]"
     # Ends its turn as before.
     "The fix is in and all 42 tests pass."
     "Let me know if you want the old behaviour back."
     "I'll fix the parser if you want; it is a two-line change."
     "Should I also update the docs?"
     "The build is running in the background. I'll check the result once its done notice arrives."
     "Option 1 is simpler. If you pick it, I'll start with the config loader."
     "Changes:\n- `a.rs`: the guard\n- `b.rs`: its test"
     ""])
  (def a :announced-action)
  (def t :text-tool-call)
  (is= @[a a a a a t t t nil nil nil nil nil nil nil nil]
       (map |(stalled-reply/of (reply :stop $)) texts))
  # A reply that makes a call runs it, and any other stop is its own failure.
  (is= @[nil nil nil]
       (map stalled-reply/of [(reply :stop "Let me run it." [{:id "c1" :code "(+ 1 2)"}])
                              (reply :length "Let me run it.")
                              (reply :error "Let me run it.")])))

(defn session [script]
  (agent/open-session {:scope (types/make-scope :cwd tmp) :script script :retry-base 0.001}))

(deftest a-stalled-reply-is-continued-behind-its-guiding-row-twice-per-prompt
  (def s (session @[{:text "Let me run the tests now."} {:text "Next, I'll fix it."}
                    {:text "Let me check once more."} {:text "unused"}]))
  (defer (agent/close-session s)
    # The third stall ends the turn on that reply.
    (is= {:text "Let me check once more." :steps 1 :stop :answered} (agent/run-turn s "fix it"))
    (is= @[[:user nil] [:assistant nil] [:user "stalled_reply_recovery"] [:assistant nil]
           [:user "stalled_reply_recovery"] [:assistant nil]]
         (map |[($ :role) ($ :custom)] (s :messages)))
    (is= (stalled-reply/guidance :announced-action) (get-in s [:messages 2 :text]))))

(def dropped "provider: Anthropic stream ended before message_stop (unexpected end of stream)")

(deftest a-reply-whose-stream-dropped-in-its-text-is-continued-from-its-text
  (def s (session @[{:text "The first half" :error dropped} {:text " and the rest."}]))
  (defer (agent/close-session s)
    (is= {:text " and the rest." :steps 1 :stop :answered} (agent/run-turn s "write"))
    (is= [{:role :assistant :text "The first half" :calls [] :model "faux"}
           {:role :user :custom "stream_drop_continuation" :text retry/stream-drop-continuation}]
         (slice (s :messages) 1 3))))

(deftest a-drop-before-any-text-is-re-sent
  (def again @{:text "whole"})
  (def s (session @[{:error dropped} again]))
  (defer (agent/close-session s)
    (agent/run-turn s "write")
    (is= 1 (length (again :seen)))))

(report)
