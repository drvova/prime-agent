(import ../src/shell :as shell)
(import ../src/types :as types)
(def scope (types/make-scope :cwd "/tmp" :env {"PATH" "/usr/bin:/bin" "HOME" "/root"}))
(each c ["echo hi there" "x=5; echo $((x*2+1)) ${x:-d} ${y:-def}" "printf '%s-%d\\n' a 3 b 4"
         "seq 1 5 | grep -v 3 | sort -r | head -2" "for i in a b c; do echo $i; done | wc -l"
         "echo {1..3} {a,b}x" "f() { echo f:$1; return 3; }; f q; echo $?" "cat <<EOF\nhello $HOME\nEOF"
         "if [ -d /tmp ]; then echo dir; else echo no; fi" "case abc in a*) echo A;; *) echo B;; esac"
         "echo foo | sed 's/o/0/g'" "ls /nonexist; echo $?" "/bin/echo prog | tr a-z A-Z" "set -e; false; echo no"
         "yes | head -3" "echo $(echo sub) `echo bt`" "i=0; while [ $i -lt 3 ]; do i=$((i+1)); done; echo $i"
         "cd /usr && pwd && ls -d bin" "x='a b'; for w in $x; do echo [$w]; done; for w in \"$x\"; do echo [$w]; done"
         "s=hello.tar.gz; echo ${s%%.*} ${s#*.} ${s/l/L} ${s//l/L} ${#s}" "echo x >&2" "sleep 0.1 & wait; echo done"
         "echo a > /tmp/claude-0/s/049007051512/scratchpad/o.txt; cat < /tmp/claude-0/s/049007051512/scratchpad/o.txt" "nosuchcmd" "echo 'unterminated"]
  (pp [c (shell/run-builtin scope c :timeout 5)]))
