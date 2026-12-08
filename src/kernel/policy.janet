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
#   {:deny ["tool-name" ...]}          refuse these tools whatever else applies

(def- reach-admits
  {:full :all
   :read-only [:pure :read]
   :web [:pure :net]
   :worktree [:pure :read :write]})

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
      (and (not= reach :full) (not (index-of effect (reach-admits reach))))
      (string "refused for a " (if (= reach :read-only) "read-only" (string reach))
              " worker: " (call :call))
      true)))
