# Minimal in-house test harness: deftest, is, throws, and a summary.

# No test reaches the published model catalog: a runtime's live catalog
# serves its cache only (a test that needs a fetch names its own catalog
# server and sets PI_OFFLINE=0 in the runtime's launch environment). It
# also forces telemetry off, so a test of telemetry clears it for its run.
(os/setenv "PI_OFFLINE" "1")

(def- results @{:pass 0 :fail 0})

(def- temp-dirs @[])

(defn temp-dir
  ```A new empty directory `<TMPDIR>/pa-<name>-<unique>`, removed with
  everything in it when the file's `report` runs.```
  [name]
  (def d (string (os/getenv "TMPDIR" "/tmp") "/pa-" name "-" (os/time) "-"
                 (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
  (os/mkdir d)
  (array/push temp-dirs d)
  d)

(defn record
  "Record a test outcome (used by `deftest`)."
  [name f res]
  (if (= (fiber/status f) :error)
    (do
      (update results :fail inc)
      (eprint "  FAIL " name ": " res)
      (debug/stacktrace f res ""))
    (do (update results :pass inc) (print "  ok   " name)))
  (flush))

(defmacro is
  "Assert that `form` is truthy; records the form text on failure."
  [form &opt msg]
  ~(unless ,form
     (error (string "assertion failed: " ,(or msg (string/format "%j" form))))))

(defmacro is=
  "Assert that two values are deep-equal, showing both on failure."
  [expected actual]
  (with-syms [e a]
    ~(let [,e ,expected ,a ,actual]
       (unless (deep= ,e ,a)
         (error (string/format "expected %q\n      got %q\n  in %j" ,e ,a ',actual))))))

(defmacro throws
  "Assert that `form` raises; returns the error. With `pattern`, the error text must contain it."
  [form &opt pattern]
  (with-syms [r]
    ~(let [,r (try (do ,form [:no-error]) ([err] [:error err]))]
       (when (= (first ,r) :no-error)
         (error (string "expected an error from " ,(string/format "%j" form))))
       ,(when pattern
          ~(unless (string/find ,pattern (string (,r 1)))
             (error (string/format "error %q does not contain %q" (,r 1) ,pattern))))
       (,r 1))))

(defmacro deftest
  "Define and run a named test, recording pass or fail."
  [name & body]
  (with-syms [f]
    ~(let [,f (fiber/new (fn [] ,;body) :e)]
       (,record ,(if (symbol? name) (string name) name) ,f (resume ,f)))))

(defn report
  ```Print the summary, remove the `temp-dir`s and exit: non-zero on any
  failure. The exit is explicit
  so a test that leaves a task behind (a crashed kernel's thread) cannot keep
  its file's process, and the run, waiting.```
  []
  (print (string/format "%d passed, %d failed" (results :pass) (results :fail)))
  (flush)
  (unless (empty? temp-dirs) (os/execute ["rm" "-rf" ;temp-dirs] :p))
  (os/exit (if (zero? (results :fail)) 0 1)))
