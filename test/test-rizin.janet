# The rz-* functions over a stand-in `rizin` that speaks the -q0 pipe
# protocol (a NUL after each reply), as pa-core's rizin tests drive a fake
# program; a live rizin is used when the build machine has one.

(use ./harness)
(import ../src/rizin :as rizin)
(import ../src/types :as types)
(import ../src/dsl :as dsl)
(import ../src/kernel/worker :as worker)
(import ../src/kernel/processes :as processes)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-rizin-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/execute ["mkdir" "-p" (string tmp "/bin")] :p)
(spit (string tmp "/bin/rizin")
      ```#!/bin/sh
printf '%s\n' "$*" > "$RZ_ARGS"
printf 'loading target\n'
while IFS= read -r line; do
  case "$line" in
    "echo "*) printf '%s\n\0' "${line#echo }" ;;
    verj) printf '{"major":0,"minor":9,"patch":1}\n\0' ;;
    ij) printf 'WARNING: no debug info\n{"bin":{"arch":"x86","bits":64}}\n\0' ;;
    empty) printf '\0' ;;
    slow) trap 'printf "interrupted\n\0"' INT; sleep 5 & wait; trap - INT ;;
    hang) trap '' INT; sleep 30 ;;
    quit) exit 3 ;;
    *) printf 'ran %s\n\0' "$line" ;;
  esac
done
```)
(os/chmod (string tmp "/bin/rizin") 8r755)
(def args-file (string tmp "/args"))
(def here (let [f (dyn :current-file)] (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))))
(def rizin-module (string (string/slice here 0 (- (length here) (length "/test/test-rizin.janet"))) "/src/rizin"))
(def ctx {:scope (types/make-scope :cwd tmp :env {"PATH" (string tmp "/bin:/usr/bin:/bin") "RZ_ARGS" args-file})
          :kernel @{}})
(defn T [tool & args] ((dsl/bind-tool tool ctx) ;args))

(deftest without-rizin-rz-open-says-how-to-install-it
  (def bare {:scope (types/make-scope :cwd tmp :env {"PATH" "/nonexistent"}) :kernel @{}})
  (throws ((dsl/bind-tool rizin/rz-open bare) "/bin/ls") "rz-open: rizin is not installed: there is no `rizin` on this session's PATH"))

(var s nil)

(deftest a-session-opens-with-its-version-and-load-output
  (set s (T rizin/rz-open "prog" :arch "x86" :bits 64 :analyze true))
  (is= {:session "rz1" :target "prog" :pid (s :pid) :version "0.9.1" :debug false :write false
        :alive true :output "loading target\n"}
       s)
  (is= "-q0 -e scr.color=0 -e scr.interactive=false -e scr.utf8=false -A -a x86 -b 64 prog\n" (string (slurp args-file))))

(deftest commands-reply-with-their-text-or-parsed-json
  (is= "ran pd 10 @ main\n" (T rizin/rz-cmd s "pd 10 @ main"))
  (is= {:bin {:arch "x86" :bits 64}} (T rizin/rz-cmd "rz1" "ij" :json true))
  (is= nil (T rizin/rz-cmd s "empty" :json true))
  (throws (T rizin/rz-cmd s "a\nb") "one command line"))

(deftest a-command-past-its-timeout-is-interrupted-and-the-session-lives-on
  (is= "interrupted\n\n[interrupted after 0.3 s]" (T rizin/rz-cmd s "slow" :timeout-ms 300))
  (is= "ran next\n" (T rizin/rz-cmd s "next")))

(deftest a-rizin-that-ignores-its-interrupt-is-killed-and-the-session-is-dead
  (throws (T rizin/rz-cmd s "hang" :timeout-ms 200) "rz-cmd: rizin ended: it did not stop within 2 s")
  (is (not (processes/running? (s :pid))))
  (is= @[false] (map |($ :alive) (T rizin/rz-list)))
  (throws (T rizin/rz-cmd s "x") "the session is dead"))

(deftest a-session-whose-rizin-exits-says-how-it-ended
  (def t (T rizin/rz-open "--"))
  (throws (T rizin/rz-cmd t "quit") "rizin ended: its output ended (exit status 3)")
  (is= true (T rizin/rz-close t))
  (is= false (T rizin/rz-close t)))

(deftest the-kernels-close-ends-its-rizin-sessions
  (def k (worker/open-kernel {:scope (ctx :scope) :tool-modules [rizin-module]}))
  (def r (worker/kernel-eval k "(get (rz-open \"prog\") :pid)"))
  (def pid (scan-number (r :value)))
  (is (processes/running? pid))
  (worker/close-kernel k)
  (is (not (processes/group-alive? pid))))

(os/execute ["rm" "-rf" tmp] :p)
(report)
