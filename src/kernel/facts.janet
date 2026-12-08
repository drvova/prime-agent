# The kernel's adoption facts as telemetry events.
#
# A kernel reports what its features did (a command answered from the cache,
# a test run summarized, an output condensed) as facts: counts only, never a
# command, a path or output. The host hands each to the telemetry emitter,
# which never waits.

(import ../telemetry :as tm)

(tm/defevent kernel-command-cache-lookup {:source :string :hit :boolean})
(tm/defevent kernel-test-run-summarized {:failed :number :failures :number :stored :boolean})
(tm/defevent kernel-output-condensed {})

(def events
  "Each fact's event, by the name the kernel reports it under."
  {"command_cache.fact" kernel-command-cache-lookup
   "tests.summary" kernel-test-run-summarized
   "output.condensed" kernel-output-condensed})

(defn emit
  "Offer a kernel fact to the emitter `em`; a fact with no event is an error naming it."
  [em name props]
  (tm/emit em (or (events name) (errorf "kernel fact %s has no telemetry event" name)) props))
