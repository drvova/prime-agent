# Auto-retry: how a turn's model request is retried after a provider
# failure, and when it is not.
#
# The loop (`run-with-retry`) takes its seams as functions, so its rules are
# tested without a provider: `attempt` makes one request, `emit` receives the
# retry events, `wait` sleeps a delay and answers false when the wait was
# aborted. A reply is the provider's turn ({:message :usage :stop}); a failed
# one is {:stop :error :error text :failure {:kind :status :retry-after}}.
#
# Rules (pa-core auto_retry and provider_retry):
# - A permanent failure (an invalid request other than a 404, a refusal,
#   safety, permission, payment) is never retried; auth is retried once.
#   A context overflow is never retried and discloses nothing: compaction
#   owns it.
# - Retries back off exponentially from the base delay, jittered by ±20%;
#   a throttled or overloaded provider stays at the first step. A
#   server-requested wait past the cap fails at once.
# - At most 8 retries per request, whatever the policy says.
# - A reply cut off at its output limit is continued (the caller keeps it
#   and adds a guiding message), at most 3 times in a row.
# - A reply whose stream dropped inside its text, with no call, is continued
#   behind a guiding row (the caller keeps the partial text), at most 2 drops
#   in a row; the next drop is retried like any other failure.
# - A settled reply that stalled (engine/stalled-reply) is continued behind
#   its guiding row while the prompt's stall budget lasts.

(import ./errors :as errors)
(import ./stalled-reply :as stalled-reply)

(def max-total-retries "The ceiling on retries of one request." 8)
(def max-output-limit-cuts "Replies cut off at the output limit in a row before the turn fails." 3)
(def jitter-fraction "How far a retry wait is spread around its step." 0.2)
(def max-stream-drop-continuations "Replies cut by a dropped stream in a row that are continued." 2)

(def stream-drop-continuation
  "The guiding row after a reply whose stream dropped."
  "[stream-drop] The connection dropped while your reply was streaming, so it was cut off. Continue from exactly where it stopped; do not repeat or recap what you already wrote.")

(def default-policy
  "Retries on, 3 of them from 2 s, a server-requested wait capped at 60 s."
  {:enabled true :max-retries 3 :base-delay 2 :max-retry-delay 60 :max-delay math/inf})

(def output-limit-continuation
  "The guiding message after a reply cut off at its output limit."
  "[output-limit] Your reply was cut off at the output limit. Continue from where it stopped; do not repeat or recap what you already wrote. If the remaining work is large, split it into smaller eval cells, or write long text to a file in parts.")

(defn jittered-delay
  "`delay` spread by `rand01` (a sample in [0, 1]; 0.5 is the identity)."
  [delay rand01]
  (def r (max 0 (min 1 rand01)))
  (* delay (+ 1 (* jitter-fraction (- (* 2 r) 1)))))

(defn retry-delay
  ```The wait before retry `attempt` (1-based): {:wait seconds}, or
  {:exceeds-cap retry-after} when the server asked for longer than the
  policy's cap.```
  [attempt retry-after policy]
  (if (and retry-after (pos? (policy :max-retry-delay)) (> retry-after (policy :max-retry-delay)))
    {:exceeds-cap retry-after}
    {:wait (max (min (* (policy :base-delay) (math/pow 2 (dec attempt))) (policy :max-delay))
                (or retry-after 0))}))

(defn permanent-kind?
  "Whether a failure kind is never retried (auth: after its one retry)."
  [kind retries status]
  (cond
    (and (= kind "invalid_request") (= status 404)) false
    (index-of kind ["invalid_request" "refusal" "permission" "safety" "payment_required"]) true
    # Auth retries once; so does a stream the loop guard cut, whose retry
    # carries the nudge: a model that loops again is never re-run in a loop.
    (or (= kind "auth") (= kind "repetition_loop")) (pos? retries)
    false))

(def- transport-texts
  ```What this port's own transport raises for a connection that broke, timed
  out or was refused mid-request (std/http, net, ev deadlines, a stream's
  error event), matched in lower case; Rust's disclosures do not name them.```
  [["overloaded" "overloaded"] ["deadline expired" "timeout"] ["timed out" "timeout"]
   ["unexpected end of stream" "stream_drop"]
   ["reset by peer" "network"] ["connection" "network"] ["unexpected end" "network"]])

(def repetition-nudge
  "What the retried request is told after its first attempt was cut for repeating itself."
  "[loop guard] Your previous reply was cut off because it started repeating the same text over and over. Do not repeat it: continue from where the work stands, and if you are stuck, say so briefly or take a different approach.")

(defn failure-of
  ```The failure a provider error's message describes, {:kind :status
  :retry-after}, or nil when the message is not a provider failure (it then
  propagates as is). :retry-after is the server's requested wait in seconds,
  read from the "(retry after <ms> ms)" the providers add (ai/turn).```
  [message]
  # A provider's error names its URL first; the status follows "returned".
  (def c (errors/classify (if-let [i (string/find " returned " message)] (string/slice message i) message)))
  (def status (c :http-status))
  (def kind
    (case (c :subtype)
      "credential_missing" "auth" "credential_invalid" "auth" "credential_expired" "auth"
      "authentication_rejected" (if (= status 403) "permission" "auth")
      "permission_denied" "permission"
      "model_access_denied" (if (= status 404) "invalid_request" "permission")
      "insufficient_balance" "payment_required"
      "quota_exceeded" "rate_limit"
      "rate_limited" "rate_limit"
      "provider_unavailable" (if (or (= status 529) (string/find "overloaded" message)) "overloaded" "server_error")
      "network_error" "network"
      "timeout" "timeout"
      "stream_drop" "stream_drop"
      "malformed_response" "malformed_response"
      "refusal" "refusal"
      "context_limit" "context_overflow"
      "cancelled" "aborted"
      (if (and status (<= 400 status 499))
        "invalid_request"
        (unless status
          (get (find |(string/find ($ 0) (string/ascii-lower message)) transport-texts) 1)))))
  (def wait (peg/match ~(* (thru "(retry after ") (number (some (range "09"))) " ms)") message))
  (cond
    (string/find "(repetition_loop)" message) {:kind "repetition_loop"}
    kind {:kind kind :status status :retry-after (when wait (/ (wait 0) 1000))}))

(defn run-with-retry
  ```Run one request under the retry policy and return the reply that ends
  it: a success, or the failure that settles it (its :stop :error, or
  :aborted when a wait was cancelled or `aborted?` answers true).
  `attempt` is (fn [kind previous-reply]) with kind :first, :retry,
  :continue-after-output-limit, :continue-after-stream-drop (the previous
  failure's :partial text is kept) or :continue-after-stalled-reply (its
  stall is `(stalled-reply/of previous-reply)`); `emit` gets {:type :retry
  :attempt :max-attempts :delay :error} and {:type :retry-end :success
  :attempt :error}; `wait` is (fn [seconds]) -> false when aborted. :rand01
  gives the jitter sample (default: random). :stalls is the prompt's stall
  budget, @{:left n} (none without it).```
  [policy attempt emit wait &named aborted? rand01 stalls]
  (default aborted? (fn [] false))
  (default rand01 math/random)
  (def max-retries (min (policy :max-retries) max-total-retries))
  (var retries 0)
  (var next :first)
  (var previous nil)
  (var cuts 0)
  (var drops 0)
  (var result nil)
  (defn settle [reply success err]
    (emit {:type :retry-end :success success :attempt retries :error err})
    (set result reply))
  (while (nil? result)
    (def reply (attempt next previous))
    (set previous reply)
    (set next :retry)
    (cond
      # A reply cut off at its output limit, without a call to run.
      (and (index-of (reply :stop) ["max_tokens" "length"])
           (empty? (get-in reply [:message :calls] [])))
      (do (++ cuts)
        (if (< cuts max-output-limit-cuts)
          (set next :continue-after-output-limit)
          (settle (merge reply {:stop :error :error (string "The model's reply was cut off at its output limit "
                                                            max-output-limit-cuts " times in a row")})
                  false (string "The model's reply was cut off at its output limit "
                                max-output-limit-cuts " times in a row"))))

      (and stalls (pos? (stalls :left)) (stalled-reply/of reply))
      (do (update stalls :left dec) (set cuts 0) (set next :continue-after-stalled-reply))

      (not= (reply :stop) :error)
      (if (pos? retries) (settle reply true nil) (set result reply))

      (and (= "stream_drop" (get-in reply [:failure :kind])) (< drops max-stream-drop-continuations)
           (not (empty? (string/trim (get reply :partial "")))) (zero? (get reply :partial-calls 0)))
      (do (++ drops) (set cuts 0) (set next :continue-after-stream-drop))

      (aborted?) (set result (merge reply {:stop :aborted}))

      (let [f (get reply :failure {})
            err (if (empty? (get reply :error "")) "Unknown error" (reply :error))]
        (set cuts 0)
        (set drops 0)
        (cond
          (= (f :kind) "context_overflow")
          (if (pos? retries) (settle reply false err) (set result reply))

          (or (not (policy :enabled)) (permanent-kind? (f :kind) retries (f :status)))
          (settle reply false err)

          (do
            (++ retries)
            (def step (if (index-of (f :kind) ["rate_limit" "overloaded"]) 1 retries))
            (def d (retry-delay step (f :retry-after) policy))
            (cond
              (d :exceeds-cap) (do (-- retries) (settle reply false err))
              (> retries max-retries) (do (-- retries) (settle reply false err))
              (let [delay (jittered-delay (d :wait) (rand01))]
                (emit {:type :retry :attempt retries :max-attempts max-retries :delay delay :error err})
                (unless (wait delay)
                  (emit {:type :retry-end :success false :attempt retries :error "Retry cancelled"})
                  (set result (merge reply {:stop :aborted}))))))))))
  result)
