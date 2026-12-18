# The precompiled agent (agent_image.odin): the executable omp/build.sh embeds it in, run
# without OMP_ROOT from a directory that has no agent/, answers from its image: the CLI,
# a print-mode turn whose cell runs in a session worker loaded from the embedded worker
# image, and the bundled agent definitions it read while it was built.
(def base (string (or (os/getenv "TMPDIR") "/tmp") "/omp-image-" (os/time) "-" (math/floor (* 1e9 (math/random)))))
(def port (+ 1 (scan-number (or (os/getenv "OMP_TEST_PORT") "18471"))))
(def origin (string "http://127.0.0.1:" port))
(defn remove-tree [p]
  (when (= :directory (os/stat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/stat p) (os/rm p)))
(os/mkdir base)
(def project (string base "/project"))
(os/mkdir project)
(def env {"PATH" (os/getenv "PATH") "HOME" base "OMP_DATA" (string base "/data") "OMP_IMAGE_KEY" "k"
          "OMP_CREDENTIAL_BINDINGS" (string "OMP_IMAGE_KEY=" origin)})
(defn omp [& args]
  (def proc (os/spawn [(os/getenv "OMP_BIN") ;args] :pe (merge env {:cd project :out :pipe :err :pipe})))
  (def out (:read (proc :out) :all))
  (def err (:read (proc :err) :all))
  {:exit (os/proc-wait proc) :out (string (or out "")) :err (string (or err ""))})

# A one-request model: the first request runs a cell, the second answers with its result.
(def requests @[])
(defn sse [delta finish]
  (string "data: " (json-encode {:id "i" :model "m" :choices [{:index 0 :delta delta :finish_reason finish}]}) "\n\ndata: [DONE]\n\n"))
(defn answer [conn]
    (def buf @"")
    (var head nil)
    (while (and (nil? head) (:read conn 4096 buf)) (set head (string/find "\r\n\r\n" buf)))
    (def size (scan-number (or (last (peg/match ~(* (thru "\ncontent-length:") (any " ") (<- (some (range "09")))) (string/ascii-lower buf))) "0")))
    (while (< (- (length buf) head 4) size) (:read conn 4096 buf))
    (def body (json-decode (string/slice buf (+ head 4))))
    (array/push requests body)
    (def result (find |(= "tool" ($ :role)) (body :messages)))
    (:write conn (string "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                         (if result
                           (sse {:content (string "cell said " (result :content))} "stop")
                           (sse {:tool_calls [{:index 0 :id "c1" :type "function"
                                               :function {:name "eval" :arguments (json-encode {:code "[omp/worker-image (+ 40 2)]"})}}]}
                                "tool_calls")))))
(def server (net/listen "127.0.0.1" port))
(ev/go (fn [] (net/accept-loop server (fn [conn] (defer (:close conn) (try (answer conn) ([err] (eprint "fixture model: " err))))))))

(defer (do (:close server) (remove-tree base))
  (def version (omp "--version"))
  (if (string/find "cannot read agent/MODULES" (version :err))
    (print "Image fixtures skipped: the executable has no embedded image (OMP_BUILD_STAGES=1)")
    (do
      (assert (= 0 (version :exit)) (version :err))
      (assert (string/has-prefix? "omp " (version :out)) (version :out))
      (os/mkdir (env "OMP_DATA"))
      (spit (string (env "OMP_DATA") "/providers.jdn")
            (string/format "%j" [{:id :image :protocol :openai-chat :endpoint (string origin "/v1") :credential "OMP_IMAGE_KEY"}]))
      (def models (omp "models" "image"))
      (assert (= 0 (models :exit)) (models :err))
      (def turn (omp "-p" "--no-session" "--tools" "eval" "--model" "image/m" "go"))
      (assert (= 0 (turn :exit)) (string (turn :out) (turn :err)))
      # The session worker unmarshaled its kind's image from the executable.
      (assert (string/find "cell said" (turn :out)) (turn :out))
      (assert (string/find "true 42" (turn :out)) (turn :out))
      # OMP's tools: the task tool lists the bundled agents the image carries.
      (def omp-turn (omp "-p" "--no-session" "--model" "image/m" "hello"))
      (assert (= 0 (omp-turn :exit)) (string (omp-turn :out) (omp-turn :err)))
      (def task (find |(= "task" (get-in $ [:function :name])) ((last requests) :tools)))
      (assert task (string/format "%j" (map |(get-in $ [:function :name]) ((last requests) :tools))))
      (assert (string/find "scout" (get-in task [:function :description])) (get-in task [:function :description]))
      (print "Image fixtures passed"))))
