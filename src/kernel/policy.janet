# Call policy: the decision asked before every tool call runs (the trust
# gate, pa-runtime's `trust/`).
#
# A policy is data (it crosses into a session's kernel thread), turned into a
# function there by `policy-fn`. The function receives
# {:tool :effect :args :call} and answers true or the refusal text.
#
#   {:trust :owner}             everything is admitted
#   {:trust :untrusted :cwd d}  an untrusted turn: the local set under d
#   {:reach :read-only :cwd d}  a local read-only worker: the local set
#   {:reach :web :domains [..]} a web read-only worker: the web reads on its
#                               domains (any when none) and nothing else
#   {:reach :worktree :root d}  a worktree worker: the local set and the file
#                               writes under its worktree d
#   {:deny ["tool-name" ...]}   refuse these tools whatever else applies
#
# What a limited gate admits goes by the function's class
# (src/kernel/call_classes.janet): the local set is the :kernel and
# :own-session functions and the :workspace-read ones whose every path is
# under the directory. A refusal reads "refused for an untrusted turn:
# <call>", "refused for a read-only worker: <call>" (both reaches) or
# "refused for a worktree worker: <call>".

(import ../types :as types)
(import ./call_classes :as classes)

(def- reaches [:full :read-only :web :worktree])

(defn- resolved
  "An absolute path with symlinks resolved as far as it exists."
  [path]
  (var head path)
  (var tail "")
  (while (and (not (os/stat head)) (not= head "/"))
    (def i (last (string/find-all "/" head)))
    (set tail (string (string/slice head i) tail))
    (set head (if (zero? i) "/" (string/slice head 0 i))))
  (types/normalize (string (or (try (os/realpath head) ([_] nil)) head) tail)))

(defn- inside? [root path]
  (and (string? path)
       (let [r (resolved root)
             p (resolved (types/normalize (if (string/has-prefix? "/" path) path (string root "/" path))))]
         (or (= p r) (string/has-prefix? (string r "/") p)))))

(defn web-host-admitted?
  ```Whether a web worker limited to `domains` (empty: any) may read `url`:
  an http or https URL whose host is one of them or under one.```
  [url domains]
  (def u (string/trim url))
  (def lower (string/ascii-lower u))
  (def scheme-end (cond (string/has-prefix? "http://" lower) 7 (string/has-prefix? "https://" lower) 8))
  (when scheme-end
    (def authority (first (peg/match ~(<- (any (if-not (set "/?#") 1))) (string/slice u scheme-end))))
    (def host-port (last (string/split "@" authority)))
    (def host (string/ascii-lower
                (string/trimr (if (string/has-prefix? "[" host-port)
                                (first (string/split "]" (string/slice host-port 1)))
                                (first (string/split ":" host-port)))
                              ".")))
    (and (not (empty? host))
         (or (empty? domains)
             (truthy? (some |(let [d (string/ascii-lower (string/trim (string/trim $) "."))]
                               (or (= host d) (string/has-suffix? (string "." d) host)))
                            domains))))))

(defn policy-fn
  "Turn a policy spec into the function `bind-tool` asks."
  [spec]
  (def trust (get spec :trust :owner))
  (def reach (get spec :reach :full))
  (def deny (get spec :deny []))
  (unless (index-of reach reaches) (errorf "policy: unknown reach %v" reach))
  (when (and (= reach :worktree) (nil? (spec :root))) (error "policy: a worktree reach needs :root"))
  (def [limit refused-for]
    (case reach
      :read-only [:local "a read-only worker"]
      :web [:web "a read-only worker"]
      :worktree [:worktree "a worktree worker"]
      :full (if (= (keyword trust) :untrusted) [:local "an untrusted turn"] [nil nil])))
  (def dir (if (= reach :worktree) (spec :root) (spec :cwd)))
  (defn under-dir? [path] (and dir (inside? dir path)))
  (fn policy [call]
    (def tool (call :tool))
    (def args (get call :args []))
    (def admitted
      (or (nil? limit)
          (case [(classes/class-of tool (call :effect)) limit]
            [:kernel :local] true [:kernel :web] true [:kernel :worktree] true
            [:own-session :local] true [:own-session :worktree] true
            # A search names no URL; a read and a crawl are admitted on the domains.
            [:web :web] (or (= tool "web-search")
                            (let [url (first args)] (and (string? url) (web-host-admitted? url (get spec :domains [])))))
            [:workspace-read :local] (let [ps (classes/paths tool args)]
                                       (and ps (all under-dir? ps) (classes/pattern-stays? tool args)))
            [:workspace-read :worktree] (let [ps (classes/paths tool args)]
                                          (and ps (all under-dir? ps) (classes/pattern-stays? tool args)))
            [:workspace-write :worktree] (let [ps (classes/paths tool args)] (and ps (all under-dir? ps)))
            false)))
    (cond
      (index-of tool deny) (string "refused by policy: " (call :call))
      admitted true
      (string "refused for " refused-for ": " (call :call)))))
