# The shell reference against the shell: every utility and feature that
# `api-help "shell"`'s "What `bash` is" (pa-core's
# prompts/capabilities/shell.md, as the Janet port has it) names, run on the
# built-in shell. Expected texts were recorded from bash 5.2 with GNU
# coreutils, sed 4.9, find 4.9 and jq 1.7 where the shell does what they do.

(use ./harness)
(import ../src/shell/interp :as interp)
(import ../src/shell/streams :as streams)
(import ../src/shell/utilities :as utilities)
(import ../src/kernel/api_help :as api-help)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-shell-reference-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)
(var dirs 0)

(defn- remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each n (os/dir p) (remove-tree (string p "/" n))))
  (os/rm p))

(def- no-programs "/nonexistent-bin")
(def- programs "/usr/bin:/bin")

(defn- run
  ```Run `script` on a fresh shell in a directory of its own (also its HOME)
  with `path` as PATH: [status output counts].```
  [script path]
  (def dir (string tmp "/d" (++ dirs)))
  (os/mkdir dir)
  (def output @"")
  (def out @{:write (fn [s] (buffer/push output s)) :close (fn [] nil)})
  (def sh (interp/new-shell dir @{"PATH" path "HOME" dir}))
  (def status (ev/with-deadline 60 (interp/run-script sh script {0 (streams/no-input) 1 out 2 out})))
  (interp/wait-all sh)
  (interp/stop sh)
  [status (string output) (table/to-struct (get-in sh [:shared :counts]))])

(defer (remove-tree tmp)

  (deftest the-reference-names-exactly-the-built-in-utilities
    (def named (peg/match ~(* (thru "`, `export`, ...) and `") (<- (to "`")))
                          api-help/shell-reference))
    (is= (sorted (keys utilities/table)) (sorted (string/split " " (first named)))))

  (deftest every-utility-the-reference-names-runs-with-no-program
    (is= [0 ``y
q
/p
hi
-rw-------
b
one
three
z
UTC
X=1
2
a/b/f.txt
1:hi
hi
hi
hi
1
one
rmdir=1
rmdir=0
1,2,3,
hi
      2 a
      1 b
hi
1
Linux
sed: Prime Agent built-in
who
a
b
y
y

`` {:in-process 41 :spawned 0 :handed-over 0 :unavailable 0}]
         (run ``mkdir -p a/b && touch a/b/f.txt a/z && echo hi > a/one
printf 'x y\n' | cut -d' ' -f2
basename /p/q.txt .txt; dirname /p/q.txt
cat a/one; chmod 600 a/one; ls -l a/one | cut -c1-10
cp a/one a/two; mv a/two a/three; ls a
date -u +%Z
X=1 env | grep '^X='; X=2 printenv X
find a -name '*.txt'
grep -n hi a/one
head -n1 a/one; tail -n1 a/one; tac a/one
echo '{"a":1}' | jq -c .a
realpath a/one | sed 's|.*/||'
rm a/three; rmdir a/b 2>/dev/null; echo rmdir=$?; rm a/b/f.txt; rmdir a/b; echo rmdir=$?
seq 3 | tr '\n' ,; echo
sleep 0; sort -r a/one; printf '%s\n' a a b | uniq -c
echo hi | tee a/t >/dev/null; cat a/t; wc -l < a/one
uname -s; which sed
whoami >/dev/null && echo who; echo a b | xargs -n1 echo; yes | head -2
`` no-programs)))

  (deftest bashs-language-works-as-written
    (is= [1 ``3 2
f:z
1
2
match
procsub
heredoc 3
sub
and
pipefail=1
a
readval
1
isdir
builtin

`` {:in-process 5 :spawned 0 :handed-over 0 :unavailable 0}]
         (run ``arr=(1 2 3); echo ${#arr[@]} ${arr[1]}
f() { echo "f:$1"; }; f z
for i in 1 2; do echo $i; done; while false; do :; done
[[ abc == a* ]] && echo match
cat <(echo procsub)
cat <<END
heredoc $((1+2))
END
x=$(echo sub); echo $x
true && echo and || echo or
(set -euo pipefail; false | true; echo notreached); echo pipefail=$?
mkdir a; cd a && pwd | sed 's|.*/||'; cd ..
read -r v <<< "readval"; echo $v; export E=1; printenv E
test -d a && echo isdir
PRIME_AGENT_SHELL=builtin; echo $PRIME_AGENT_SHELL
set -eu; false; echo not-reached
`` no-programs)))

  (deftest an-option-a-utility-lacks-goes-to-the-program-or-fails-naming-it
    (is= [0 ``date: the operand -d is not supported by Prime Agent's built-in date, and no date program is installed on this machine
rc=2
1970-01-01

`` {:in-process 0 :spawned 1 :handed-over 1 :unavailable 1}]
         (do (def [s1 o1 c1] (run "date -d @0 +%F; echo rc=$?" no-programs))
           (def [s2 o2 c2] (run "date -u -d @0 +%F" programs))
           [(+ s1 s2) (string o1 o2) (table/to-struct (tabseq [k :keys c1] k (+ (c1 k) (c2 k))))])))

  (deftest anything-else-is-a-program-and-a-path-runs-the-program
    (is= [0 "path-rc=0\nfrom-sh\n" {:in-process 0 :spawned 2 :handed-over 0 :unavailable 0}]
         (run "/bin/sleep 0; echo path-rc=$?\nsh -c 'echo from-sh'" programs)))

  (deftest dollar-dollar-and-bang-are-job-numbers-that-wait-and-kill-take
    # Whether the killed job had started its program yet is a race: the
    # counts are left out.
    (is= [0 "pid=1\nbang=2\nwait=3\nkilled=143\n"]
         (take 2 (run ``echo "pid=$$"
( exit 3 ) & j=$!; echo "bang=$j"; wait $j; echo "wait=$?"
/bin/sleep 30 & k=$!; kill $k; wait $k; echo "killed=$?"
`` programs))))

  (deftest traps-run-for-exit-err-debug-and-return-only-and-process-builtins-are-refused
    (def refusal ": not available in Prime Agent's built-in shell: it would change the process every session shares (run the script under a system shell with `bash -c` or `sh -c` instead)\n")
    (is= [0 (string ``trap -- 'echo int-handler' SIGINT
 1) SIGHUP	 2) SIGINT	 3) SIGQUIT	 4) SIGILL	 5) SIGTRAP
inf
ret
insub
sub-exit
err
dbg

``
                    "umask" refusal "rc=1\nulimit" refusal "suspend" refusal "exec-ran\n")
          {:in-process 1 :spawned 0 :handed-over 0 :unavailable 0}]
         (run ``trap 'echo int-handler' INT; trap -p INT; trap -l | head -1
f() { trap 'echo ret' RETURN; echo inf; }; f
( trap 'echo sub-exit' EXIT; echo insub )
(set -e; trap 'echo err' ERR; false; echo no)
(trap 'echo dbg' DEBUG; : one)
umask; echo rc=$?; ulimit; suspend
exec echo exec-ran
echo not-reached
`` no-programs)))

  (deftest names-sort-find-sed-and-sed-in-place-without-their-programs
    (is= [0 ``B
_c
a
B
_
a
b
d
d/e
d/e/2
d/e/10
d/e/1
a+a+b
a
b
X
new
old
-rw-r-----
aa
xa
xb
ex d/e/1
exd ./2
1
2

`` {:in-process 21 :spawned 1 :handed-over 0 :unavailable 0}]
         (run ``touch B a _c; ls; printf 'b\nB\n_\na\n' | sort
mkdir -p d/e; touch d/e/2 d/e/1 d/e/10; find d
printf 'a\na\nb\n' | sed ':x; N; s/\n/+/; bx'
printf 'aXb\n' | sed 's/X/\n/; tdone; s/^/no/; :done'
echo aa | sed -E 's/(a)\1/X/'
echo old > h; ln h h2; chmod 640 h; sed -i s/old/new/ h; cat h h2; ls -l h | cut -c1-10
echo aa | grep -E '(a)\1'
printf 'a\0b\0' | sed -z 's/^/x/' | tr '\0' '\n'
find d -name 1 -exec echo ex {} \;; find d -name 2 -execdir echo exd {} +; find d -name 10 -delete; ls d/e
`` programs)))

  (deftest an-expansion-past-the-bounds-ends-its-line
    (is= [0 "bash: brace expansion: 1000001 words is more than this shell expands (at most 1000000 words and 33554432 bytes)\nnext-line\n"
          {:in-process 0 :spawned 0 :handed-over 0 :unavailable 0}]
         (run "echo {1..1000001} | wc -c; echo same-line\necho next-line" no-programs)))

  (deftest jq-takes-jq-1-7s-options-and-features
    (def nested (string/repeat "[" 257))
    (is= [2 (string ``[1.0,1.50,100000000000000000001]
1
jq: parse error: Exceeds depth limit for parsing at line 1, column 257
0
jq: error (at <unknown>): the filter's functions call each other more than 50000 deep
[["a",0],1]
[["a",1],2]
[["a",1]]
[["a"]]
1
2
1
2
1
true
true
32400
"09 JST"
2
3
"from-home"
jq: option -a is not supported by Prime Agent's built-in jq, and no jq program is installed on this machine

``)
          {:in-process 16 :spawned 0 :handed-over 0 :unavailable 1}]
         (run (string ``echo '[1.0, 1.50, 100000000000000000001]' | jq -c '., (.[0]+0)'
echo '`` nested ``' | jq .
jq -n 'def f: if . == 0 then 0 else . - 1 | f end; 40000 | f'
jq -n 'def f: if . == 0 then 0 else . - 1 | f end; 60000 | f'
echo '{"a":[1,2]}' | jq -c --stream .
printf '\x1e1\n\x1e2\n' | jq --seq -c . | tr -d '\036'
printf '1\n2\n' | jq 'input_line_number'
echo '[[1,2]]' | jq -c '.[] as [$a] ?// $a | $a'
echo '"foobar"' | jq 'test("foo(?=bar)")'
echo '"ABC"' | jq 'test("(?i)abc")'
TZ=Asia/Tokyo jq -n '0 | localtime | mktime, (0|strflocaltime("%H %Z"))'
mkdir -p lib; echo 'def inc: . + 1;' > lib/m.jq; jq -n -L lib 'import "m" as m; 1 | m::inc'
jq -n -L lib 'include "m"; 2 | inc'
echo 'def home: "from-home";' > .jq; jq -n 'home'
jq -a -n '"x"'
``) no-programs))))

(report)
