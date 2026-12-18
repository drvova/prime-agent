# The host loads every agent module; the legacy bootstrap capability table is gone:
# behaviour is contributed by cells (agent/lifecycle.janet) and the system is reached
# only through native capabilities (capabilities.odin).
(each name ['invoke 'register-capability 'capabilities]
  (assert (nil? (dyn name)) (string name " is no longer defined")))
(assert (function? (get-in (curenv) ['new-runtime :value])))
(print "Janet module smoke test passed")
