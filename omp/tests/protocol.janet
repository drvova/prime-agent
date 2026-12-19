# The daemon protocol is declared once (agent/protocol.janet): dispatch, request
# validation, the messages sent, the clients' reply handling and README.md's reference all
# derive from it.

# Dispatch: every declared request kind has a handler, and every handler a declared kind.
(assert (deep= (sorted (keys daemon-handlers)) (sorted (keys daemon-requests)))
        (string/format "handlers %q, declared %q" (sorted (keys daemon-handlers)) (sorted (keys daemon-requests))))
(eachp [kind r] daemon-requests
  (each k [;(r :replies) ;(or (r :events) [])]
    (assert (daemon-messages k) (string kind " names an undeclared message " k))))

# The reference in README.md is the declaration's (protocol-doc); regenerate it from there.
(def readme (string (slurp "README.md")))
(def begin "<!-- protocol-doc: generated from agent/protocol.janet, checked by tests/protocol.janet -->\n")
(def end "\n<!-- end protocol-doc -->")
(def at (string/find begin readme))
(assert at "README.md has no protocol-doc section")
(def section (string/slice readme (+ at (length begin)) (string/find end readme)))
(unless (= section (protocol-doc))
  (eprint (protocol-doc))
  (error "README.md's daemon protocol section differs from (protocol-doc) (printed above)"))

(def data (string (or (os/getenv "TMPDIR") "/tmp") "/omp-protocol-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(def home (os/getenv "HOME"))
(os/mkdir data)
(os/setenv "HOME" data)
(def registry (standard-registry))
(define-provider registry {:id :script :protocol :openai-chat :endpoint "http://127.0.0.1:9/none" :credential "OMP_TEST_KEY"})
(define-models registry :script {"m" {:name "Scripted" :context 2000}})
(def daemon (new-daemon {:registry registry :no-session true}))

(defn handle [request]
  (def seen @[])
  (daemon-local daemon request |(array/push seen $))
  seen)
(defn error-of [request]
  (def seen (handle request))
  (assert (and (one? (length seen)) (= "error" ((first seen) :type))) (string/format "%q -> %q" request seen))
  ((first seen) :error))

(defer (do (daemon-close daemon) (os/setenv "HOME" home) (remove-tree data))
  # One valid request of each kind: its messages are declared (send checks each) and it
  # ends with one of its declared replies, after only its declared events.
  (def valid {"prompt" {:session "p" :text "/help" :cwd data :provider "script" :model "m"}
              "answer" {:id "q0" :answer "yes"}
              "cancel" {:session "p"}
              "history" {:session "p"}
              "sessions" {}
              "commands" {:session "p" :cwd data}
              "state" {:session "p"}
              "close" {:session "p"}})
  (assert (deep= (sorted (keys valid)) (sorted (keys daemon-requests))) "a valid request of each kind")
  (eachp [kind fields] valid
    (def seen (handle (merge fields {:type kind})))
    (def r (daemon-requests kind))
    (assert (index-of ((last seen) :type) (r :replies)) (string/format "%s -> %q" kind seen))
    (each m (slice seen 0 -2)
      (assert (index-of (m :type) (or (r :events) [])) (string/format "%s sent %s before its reply" kind (m :type)))))

  # Malformed requests get the declared error and run nothing.
  (assert (= "unknown request type nope" (error-of {:type "nope"})))
  (assert (= "unknown request type " (error-of {:session "p"})))
  (assert (= "expected object" (error-of [1 2])))
  (eachp [kind r] daemon-requests
    (def good (merge (valid kind) {:type kind}))
    (assert (= "unknown or null field bogus" (error-of (merge good {:bogus 1}))) kind)
    (each [name check required] (r :fields)
      (when required
        (assert (= (string "missing field " name) (error-of (put (merge good) name nil))) (string kind " " name)))
      (when (keyword? check)
        (def wrong (if (= check :string) 1 "x"))
        (assert (= (string "invalid field " name) (error-of (merge good {name wrong}))) (string kind " " name)))))
  # Fields whose checks give their own message.
  (def prompt (merge (valid "prompt") {:type "prompt"}))
  (each [field value message]
        [[:session "../d" "session names use lowercase letters, digits and dashes"]
         [:access "root" "access must be none, read, write or shell"]
         [:steps 0 "steps must be a positive integer"]
         [:steps 1.5 "steps must be a positive integer"]
         [:context-budget -1 "context-budget must be a positive integer"]
         [:untrusted "" "untrusted names the outside source, 1 to 200 characters"]
         [:untrusted (string/repeat "x" 201) "untrusted names the outside source, 1 to 200 characters"]]
    (assert (= message (error-of (merge prompt {field value}))) (string field)))
  (assert (= "session names use lowercase letters, digits and dashes" (error-of {:type "history" :session "../d"})))
  (assert (= "invalid field session" (error-of {:type "commands" :session "A"})))
  # Checks that need the daemon's state stay in the handler (a new session's cwd and model).
  (assert (= "cwd must be an existing directory" (error-of (merge prompt {:session "q" :cwd (string data "/none")}))))
  (assert (= "provider and model are required" (error-of {:type "prompt" :session "q" :text "x" :cwd data})))

  # The daemon sends only declared messages.
  (assert (= "unknown message type nope" (try (protocol-decode daemon-messages {:type "nope"}) ([e] e))))
  (assert (= "missing field delta" (try (protocol-decode daemon-messages {:type "text"}) ([e] e))))

  # A client reads up to a kind's reply (or an error): an answer on another connection
  # ends with its refusal, a prompt with done.
  (assert (deep= ["error" "answered" "answer-refused"] ["error" ;((daemon-requests "answer") :replies)]))
  (def answer (answer-request {:id "q1"} @[@["a"] "b"] @[]))
  (assert (deep= {:type "answer" :id "q1" :answer @["a"] :more @["b"] :notes @[]} answer) (string/format "%q" answer))
  (assert (deep= {:type "answer" :id "q1"} (answer-request {:id "q1"})))
  (assert (deep= {:type "answer" :id "q1" :answer "yes"} (answer-request {:id "q1"} "yes")))
  (each a [answer (answer-request {:id "q1"}) (answer-request {:id "q1"} "yes")]
    (protocol-decode daemon-requests a)))
(print "Protocol fixtures passed")
