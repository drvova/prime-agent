# Rizin for a session's kernel: the `rz-*` functions drive the `rizin`
# program the user has installed. Nothing of rizin is linked in: each open
# session is a `rizin` child that reads commands from a pipe, so a crash
# inside rizin ends that one child.
#
# Ported from pa-core's `kernel/scheme/rizin` (rizin.rs, registry.rs,
# session.rs). rizin runs with `-q0`: it reads one command per line and
# writes a NUL after each reply. A NUL alone cannot end a reply (a command's
# own output may hold one), so each command is followed by an `echo` of a
# token no output can contain, and the reply ends where `token newline NUL`
# arrives. A command that outlives its :timeout-ms is interrupted as Ctrl-C
# would (SIGINT to rizin's process group) and the session stays usable; a
# rizin that does not stop within 2 s is killed and the session is dead.
# rizin is looked for on the session's PATH at each `rz-open`; without it
# the call raises one error that says how to install it. Every session is
# killed when its kernel closes.
#
# The Janet kernel's job verbs are its cells', so sessions are listed and
# closed by `rz-list` and `rz-close` (as persistent shells have shell-list
# and shell-kill).

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)
(import ./std/json :as json)
(import ./kernel/processes :as processes)

(def minimum-version "The oldest rizin the pipe protocol was run against." [0 7 4])
(def interrupt-grace "Seconds a command may take to stop after its interrupt." 2)
(def max-reply-bytes "Bytes of a reply kept: past it the middle is dropped and counted." (* 4 1024 1024))
(def not-installed
  (string "rizin is not installed: there is no `rizin` on this session's PATH. Ask the user to install it "
          "(https://rizin.re: `brew install rizin`, `pacman -S rizin`, `apt install rizin` on Kali, or a "
          "release archive from the rizinorg/rizin releases page unpacked onto PATH), then call again"))

(defn find-program
  "The path of `name` on the scope's PATH, or nil."
  [scope name]
  (some (fn [dir]
          (def p (string (if (= dir "") "." dir) "/" name))
          (def st (os/stat p))
          (when (and st (= (st :mode) :file) (not= 0 (band (st :int-permissions) 8r111))) p))
        (string/split ":" (get-in scope [:env "PATH"] ""))))

(defn- registry [ctx]
  (def K (ctx :kernel))
  (unless (K :rizin)
    (put K :rizin @{:next 0 :sessions @{}})
    # The kernel's close kills every rizin it started.
    (unless (K :closers) (put K :closers @[]))
    (array/push (K :closers)
                (fn [] (each s (values (get-in K [:rizin :sessions])) (when (s :alive) (processes/signal-group (s :pid) "KILL"))))))
  (K :rizin))

(defn- describe [s]
  {:session (s :id) :target (s :target) :pid (s :pid) :version (s :version)
   :debug (s :debug) :write (s :write) :alive (s :alive) :reason (s :reason)})

(defn- ended [s why]
  (put s :alive false)
  (processes/signal-group (s :pid) "KILL")
  (def code (try (os/proc-wait (s :proc)) ([_] nil)))
  (put s :reason (string why (if code (string " (exit status " code ")") "")
                         (let [tail (string/trim (s :last))] (if (empty? tail) "" (string "; its last output: " tail)))))
  (string "rizin ended: " (s :reason)))

(defn- run
  ```Send one command line and read its reply, interrupting it after `limit`
  seconds (nil for none). Returns the reply's text.```
  [s command limit]
  (unless (s :alive) (errorf "the session is dead: %s" (s :reason)))
  (when (s :busy) (error "the session is running another command"))
  (put s :busy true)
  (defer (put s :busy false)
    (def mark (string (s :token) "x" (++ (s :count))))
    (def fence (string mark "\n\0"))
    (def written (protect (ev/write (s :in) (if (= command "") (string "echo " mark "\n") (string command "\necho " mark "\n")))))
    (unless (first written) (error (ended s "it stopped reading commands")))
    (def buf (s :buf))
    (var dropped 0)
    (var reply nil)
    (defn read-reply []
      (while (not reply)
        (def from (max 0 (- (length buf) (length fence))))
        (def chunk (ev/read (s :out) 65536))
        (unless chunk (error (ended s "its output ended")))
        (buffer/push buf chunk)
        (when-let [at (string/find fence buf from)]
          (set reply (string/slice buf 0 at))
          (def rest (string/slice buf (+ at (length fence))))
          (buffer/clear buf)
          (buffer/push buf rest))
        # A reply too long to keep loses its middle, never its end.
        (unless reply
          (when (> (length buf) max-reply-bytes)
            (def cut (- (length buf) (div max-reply-bytes 2)))
            (def keep-head (div max-reply-bytes 2))
            (+= dropped (- cut keep-head))
            (def tail (string/slice buf cut))
            (buffer/popn buf (- (length buf) keep-head))
            (buffer/push buf tail)))))
    (def [ok err] (protect (if limit (ev/with-deadline limit (read-reply)) (read-reply))))
    (unless ok
      (unless (= err "deadline expired") (error err))
      (processes/signal-group (s :pid) "INT")
      (def [ok2 err2] (protect (ev/with-deadline interrupt-grace (read-reply))))
      (unless ok2
        (unless (= err2 "deadline expired") (error err2))
        (error (ended s "it did not stop within 2 s of its interrupt, so it was killed"))))
    # The NUL before the fence is the command's own end.
    (def text (string/replace-all "\e[2K\r" "" (if (string/has-suffix? "\0" reply) (string/slice reply 0 -2) reply)))
    (put s :last (string/slice text (max 0 (- (length text) 400))))
    (string (if (zero? dropped) "" (string/format "[%d bytes of this reply were dropped from its middle]\n" dropped))
            text
            (if ok "" (string "\n[interrupted after " limit " s]")))))

(defn- seconds [timeout-ms] (when timeout-ms (/ timeout-ms 1000)))

(def-tool rz-open
  ```Start a rizin (0.7.4 or newer, from this session's PATH) on `target` (a
  path, a URI such as "malloc://512" or "gdb://host:port", a pid with :debug
  true, or "--" for no file) and return the session {:session :target :pid
  :version :debug :write :alive :reason :output}; :output is what rizin
  printed while loading. :write true opens the file for writing (-w),
  :debug true starts it under the debugger (-d) with :args (a list of
  strings) and its stdin from :stdin (a file; nothing by default). :arch,
  :bits and :base override the file's own (-a, -b, -B), :raw true skips
  binary parsing (-n), :analyze true runs aaa first (-A), :flags (a list of
  strings) are further rizin options. :timeout-ms (default 120000) bounds
  the load. Without rizin on PATH it raises how to install it.```
  {:effect :exec}
  [target :string &named write [:boolean false] debug [:boolean false] args [:array :string]
   arch [:maybe :string] bits [:maybe :integer] base [:maybe :string] raw [:boolean false]
   analyze [:boolean false] stdin [:maybe :string] flags [:array :string] timeout-ms [:maybe :integer]]
  (def scope (ctx :scope))
  (when (= target "") (error "rz-open: the target must be a path, a URI (malloc://512, gdb://host:port), a pid, or \"--\" for none"))
  (when (= target "-") (error "rz-open: the target cannot be stdin: write the bytes to a file and open that"))
  (when (and (not debug) (not (empty? (or args [])))) (error "rz-open: args needs :debug true"))
  (def program (or (find-program scope "rizin") (error (string "rz-open: " not-installed))))
  (def argv @["-q0" "-e" "scr.color=0" "-e" "scr.interactive=false" "-e" "scr.utf8=false"])
  (each [on opt] [[write "-w"] [debug "-d"] [raw "-n"] [analyze "-A"]] (when on (array/push argv opt)))
  (each [v opt] [[arch "-a"] [bits "-b"] [base "-B"]] (when v (array/push argv opt (string v))))
  # A debugged program that read rizin's own stdin would take its commands.
  (when debug (array/push argv "-R" (string "stdin=" (or stdin "/dev/null"))))
  (array/concat argv (or flags []) [target] (or args []))
  (def setsid (if (os/stat "/usr/bin/setsid") ["/usr/bin/setsid"] []))
  (def script (string "cd -- " (shell/sh-quote (scope :cwd)) " && exec \"$0\" \"$@\" 2>&1"))
  (def proc (os/spawn [;setsid "/bin/sh" "-c" script program ;argv] :e
                      (merge (scope :env) {"TERM" "dumb" :in :pipe :out :pipe})))
  (def reg (registry ctx))
  (def id (string "rz" (++ (reg :next))))
  (def s @{:id id :proc proc :pid (proc :pid) :in (proc :in) :out (proc :out) :buf @"" :count 0
           :token (string/join (map |(string/format "%02x" $) (os/cryptorand 8))) :last ""
           :target target :debug debug :write write :alive true})
  (put (reg :sessions) id s)
  (def [ok output]
    (protect
      (def output (run s "" (seconds (or timeout-ms 120000))))
      (def v (try (json/decode (string/trim (run s "verj" interrupt-grace))) ([_] nil)))
      (def version (when (dictionary? v) (tuple ;(map |(get v $) [:major :minor :patch]))))
      (unless (and version (all int? version) (>= (compare version minimum-version) 0))
        (errorf "the installed rizin is older than %s, the oldest this can drive (`rizin -v` shows its version): upgrade it"
                (string/join (map string minimum-version) ".")))
      (put s :version (string/join (map string version) "."))
      output))
  (unless ok
    (when (s :alive) (ended s "it could not be opened"))
    (put (reg :sessions) id nil)
    (error (string "rz-open: " output)))
  (table/to-struct (merge (describe s) {:output output})))

(defn- session-of [ctx session]
  (def id (if (dictionary? session) (session :session) session))
  (or (get-in (registry ctx) [:sessions id]) (errorf "no rizin session %v" id)))

(def-tool rz-cmd
  ```Run one rizin command line in a session (the struct rz-open returned, or
  its :session id) and return what it printed, errors and warnings
  included. Join commands with `;`. :json true parses the reply of a
  command's JSON form (ij, aflj, pdfj) and returns it (nil for no output).
  :timeout-ms (default 120000, nil for none): past it the command is
  interrupted as Ctrl-C would and the session stays usable; a rizin that
  does not stop within 2 s is killed. `(rz-cmd s "?*~word")` searches
  rizin's own help.```
  {:effect :exec}
  [session :any command :string &named json [:boolean false] timeout-ms [:maybe :integer]]
  (when (string/find "\n" command) (error "rz-cmd: one command line; join commands with ;"))
  (def s (session-of ctx session))
  (def text (try (run s command (seconds (or timeout-ms 120000))) ([err] (error (string "rz-cmd: " err)))))
  (if json
    (let [body (string/trim text)
          # Warnings printed before the JSON are dropped.
          at (or (find-index |(index-of $ [123 91]) body) (length body))]
      (unless (= at (length body))
        (try (json/decode (string/slice body at))
          ([_] (errorf "rz-cmd: the reply is not JSON: %s" body)))))
    text))

(def-tool rz-list
  "This kernel's rizin sessions, dead ones too (with :reason, how rizin ended)."
  {:effect :read}
  []
  (map describe (sort-by |($ :id) (values ((registry ctx) :sessions)))))

(def-tool rz-close
  "Kill a rizin session and what it started, and forget it: true, or false when there is no such session."
  {:effect :exec}
  [session :any]
  (def reg (registry ctx))
  (def id (if (dictionary? session) (session :session) session))
  (if-let [s (get-in reg [:sessions id])]
    (do (when (s :alive) (ended s "closed"))
      (put (reg :sessions) id nil)
      true)
    false))
