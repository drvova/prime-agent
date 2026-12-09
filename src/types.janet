# Shared vocabulary: the session scope and identifiers.
#
# A session scope is an immutable struct carried explicitly into every tool,
# shell command and session. Session code never reads the process's working
# directory or environment and never calls `os/cd` or `os/setenv`: a scope is
# data, so many sessions share one process without sharing state.

(import ./std/json :as json)

(def priorities
  "Admission priorities a session may carry, highest first."
  [:interactive :normal :background])

(json/defschema scope-spec
  [:object {:cwd :string
            :env [:map :string]
            :profile [:maybe :string]
            :priority [:enum ;priorities]
            :log :function
            :session-id :string
            :trust [:enum :owner :untrusted]}
   :closed])

(defn- discard-log [& _] nil)

(defn normalize
  "Collapse `.`, `..` and repeated slashes in an absolute path."
  [path]
  (def parts @[])
  (each p (string/split "/" path)
    (case p
      "" nil
      "." nil
      ".." (array/pop parts)
      (array/push parts p)))
  (string "/" (string/join parts "/")))

(defn new-id
  "A random 128-bit identifier as lowercase hex, optionally prefixed."
  [&opt prefix]
  (def bytes (os/cryptorand 16))
  (def hex (string/join (map |(string/format "%02x" $) bytes)))
  (if prefix (string prefix "_" hex) hex))

(defn make-scope
  ```Build a validated session scope. Required: :cwd (absolute). Optional:
  :env (string->string), :profile, :priority, :log (fn [level msg data]),
  :session-id, :trust (:owner or :untrusted, default :owner).```
  [&named cwd env profile priority log session-id trust]
  (unless (and (string? cwd) (string/has-prefix? "/" cwd))
    (errorf "scope: cwd must be an absolute path, got %v" cwd))
  (scope-spec!
    {:cwd (normalize cwd)
     # Names are strings: an environment that came over the wire (JSON
     # objects decode with keyword keys) reads the same as the process's.
     :env (struct ;(mapcat (fn [[k v]] [(string k) v]) (pairs (or env {}))))
     :profile profile
     :priority (or priority :normal)
     :log (or log discard-log)
     :session-id (or session-id (new-id "session"))
     :trust (or trust :owner)}))

(defn scope-with
  "A scope derived from `scope` with some fields replaced (validated again)."
  [scope & kvs]
  (def changes (struct ;kvs))
  (when-let [e (changes :env)] (unless (struct? e) (errorf "scope: env must be a struct")))
  (def merged (merge scope changes))
  (def cwd (if (changes :cwd)
             (normalize (if (string/has-prefix? "/" (changes :cwd))
                          (changes :cwd)
                          (string (scope :cwd) "/" (changes :cwd))))
             (scope :cwd)))
  (scope-spec! (table/to-struct (merge merged {:cwd cwd}))))

(defn scope-getenv
  "Read a variable from the scope's environment (never the process's)."
  [scope k &opt dflt]
  (get-in scope [:env k] dflt))

(defn scope-path
  "Resolve `path` against the scope's working directory."
  [scope path]
  (normalize (if (string/has-prefix? "/" path) path (string (scope :cwd) "/" path))))

(defn scope-log
  "Write a structured log line through the scope's log function."
  [scope level msg &opt data]
  ((scope :log) level msg (or data {})))
