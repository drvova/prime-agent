# Call policy: the decision asked before every tool call runs.
#
# A policy is data (it crosses into a session's kernel thread), turned into a
# function there by `policy-fn`. The function receives
# {:tool :effect :args :call} and answers true or the refusal text.
#
#   {:trust :owner}                    everything is admitted
#   {:trust :untrusted}                only :pure and :read effects
#   {:reach :read-only}                a read-only worker: :pure and :read
#   {:reach :web}                      a web worker: :pure and :net
#   {:reach :worktree :root dir}      a worktree worker: :pure, :read, and :write under dir
#   {:deny ["tool-name" ...]}          refuse these tools whatever else applies

(def- reach-admits
  {:full :all
   :read-only [:pure :read]
   :web [:pure :net]
   :worktree [:pure :read :write]})

(import ../types :as types)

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

(defn policy-fn
  "Turn a policy spec into the function `bind-tool` asks."
  [spec]
  (def trust (get spec :trust :owner))
  (def reach (get spec :reach :full))
  (def deny (get spec :deny []))
  (unless (index-of reach (keys reach-admits)) (errorf "policy: unknown reach %v" reach))
  (fn policy [call]
    (def effect (call :effect))
    (cond
      (index-of (call :tool) deny) (string "refused by policy: " (call :call))
      (and (= trust :untrusted) (not (index-of effect [:pure :read])))
      (string "refused for an untrusted turn: " (call :call))
      # A worktree worker writes only inside its worktree (:root): every
      # writing tool names its path first, and one that names none is refused.
      (and (= reach :worktree) (= effect :write)
           (not (inside? (or (spec :root) (error "policy: a worktree reach needs :root")) (first (call :args)))))
      (string "refused for a worktree worker: " (call :call))
      (and (not= reach :full) (not (index-of effect (reach-admits reach))))
      (string "refused for a " (if (= reach :read-only) "read-only" (string reach))
              " worker: " (call :call))
      true)))
