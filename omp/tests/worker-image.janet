# Worker images (image.odin): workers after the first load the trusted modules from the
# host's image, built natively from the files alone, and fall back to the sources when the
# files change.
(def dir (string (or (os/getenv "TMPDIR") "/tmp") "/prime-image-" (os/time) "-" (math/rng-int (math/rng) 1000000)))
(os/mkdir dir)
# A private copy of the trusted modules: a file list of its own, and files the test may edit.
(def modules (seq [[i path] :pairs (agent-modules)]
               (def copy (string dir "/" i "-" (last (string/split "/" path))))
               (spit copy (slurp path))
               copy))

(defn first-snippet [code]
  (def session (open-eval-session :modules modules :timeout 10))
  (defer (close-eval-session session)
    (def reply (eval-in-session session code))
    (assert (reply :ok) (reply :error))
    (parse (reply :value))))

(defn imaged [code]
  (var found nil)
  (for _ 0 100
    (unless found
      (def [image value] (first-snippet (string "[omp/worker-image " code "]")))
      (if image (set found [value]) (os/sleep 0.05))))
  (assert found "a later worker loads the image")
  (first found))

(defer (os/rm dir)
  (defer (each m modules (os/rm m))
    (assert (= false (first (first-snippet "[omp/worker-image]"))) "the first worker loads the sources")
    # The image holds what the sources define, and the sandbox still follows it.
    (assert (= `{"a":1}` (imaged `(json-encode {:a 1})`)))
    (assert (string/find "forbidden by sandbox" (imaged `(try (slurp "agent/MODULES") ([e] e))`)))
    (assert (string/find "unavailable" (imaged `(try (native/http-open {}) ([e] e))`)))
    # What a cell does to its worker's trusted environment stays in that worker.
    (imaged `(put (table/getproto (curenv)) 'image-poison @{:value 1})`)
    (assert (= false (imaged `(has-key? (table/getproto (curenv)) 'image-poison)`)))
    # A changed file is loaded from source until the image is rebuilt from it.
    (spit (last modules) "\n(def image-probe 7)\n" :a)
    (assert (deep= [false 7] (first-snippet "[omp/worker-image image-probe]")) "a stale image is not used")
    (assert (= 7 (imaged "image-probe")) "the image is rebuilt from the changed file")
    # Isolated evaluation (a capability-free session) uses the image too.
    (var isolated nil)
    (for _ 0 100
      (unless isolated
        (def run (isolated-eval "[omp/worker-image (+ 1 2)]" :modules modules))
        (assert (run :ok) (run :error))
        (if (= "(true 3)" (run :value)) (set isolated true) (os/sleep 0.05))))
    (assert isolated "an isolated evaluation loads the image")
    (print "Worker image fixtures passed")))
