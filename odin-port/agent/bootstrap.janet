# All definitions share the host VM environment.
# Candidate extensions are evaluated in a separate host process before activation.
(def capabilities @{})
(defn register-capability [name implementation]
  (assert (keyword? name) "capability name must be a keyword")
  (assert (function? implementation) "capability must be a function")
  (put capabilities name implementation)
  name)
(defn invoke [name & args]
  (def f (get capabilities name))
  (assert f (string "unknown capability: " name))
  (f ;args))
(register-capability :echo (fn [& args] args))
