# The capability gate as a whole (capabilities.odin): every operation, at every access
# level, with and without the web, for an owner's and an untrusted turn, gives exactly the
# verdict recorded here. Recorded from the gate before its operations became one table, so
# that refactor (and any later change) is checked to be permission-identical.
#   +  passed the gate (performed; it may still fail on its own terms)
#   u  refused for an untrusted turn      r w s  refused: may not read / write / run
#   W  refused: may not use the web       ?      unknown capability request
# Each row: access none read write shell, each with the web off then on.
(def root (string (or (os/getenv "TMPDIR") "/tmp") "/prime-matrix-" (os/time) "-"
                  (math/floor (* 1e9 (math/random)))))
(defn remove-tree [p]
  (when (= :directory (os/lstat p :mode))
    (each name (os/dir p) (remove-tree (string p "/" name)))
    (os/rmdir p))
  (when (os/lstat p) (os/rm p)))

# op -> [arity owner's-row untrusted-row]; "todo" and "rlm-query" are hosted (the session
# grants them; only todo is admitted for an untrusted turn), "mcp-list" is a hosted name
# this session did not grant, and "chmod" no operation at all.
(def expected
  {"read" [3 "rr++++++" "rr++++++"]
   "find" [2 "rr++++++" "rr++++++"]
   "grep" [3 "rr++++++" "rr++++++"]
   "lines" [3 "rr++++++" "rr++++++"]
   "walk" [6 "rr++++++" "rr++++++"]
   "search" [6 "rr++++++" "rr++++++"]
   "image" [1 "rr++++++" "rr++++++"]
   "ast" [7 "rr++++++" "rr++++++"]
   "syntax" [3 "rr++++++" "rr++++++"]
   "write" [2 "wwww++++" "uuuuuuuu"]
   "edit" [3 "wwww++++" "uuuuuuuu"]
   "checkpoint-create" [1 "wwww++++" "uuuuuuuu"]
   "checkpoint-restore" [1 "wwww++++" "uuuuuuuu"]
   "checkpoint-list" [0 "rr++++++" "uuuuuuuu"]
   "bash" [2 "ssssss++" "uuuuuuuu"]
   "job-start" [1 "ssssss++" "uuuuuuuu"]
   "job-status" [2 "ssssss++" "uuuuuuuu"]
   "job-wait" [2 "ssssss++" "uuuuuuuu"]
   "job-cancel" [1 "ssssss++" "uuuuuuuu"]
   "job-list" [0 "ssssss++" "uuuuuuuu"]
   "worktree-create" [3 "ssssss++" "uuuuuuuu"]
   "worktree-list" [0 "ssssss++" "uuuuuuuu"]
   "worktree-diff" [1 "ssssss++" "uuuuuuuu"]
   "worktree-merge" [3 "ssssss++" "uuuuuuuu"]
   "worktree-remove" [2 "ssssss++" "uuuuuuuu"]
   "fetch" [2 "W+W+W+W+" "uuuuuuuu"]
   "web-api" [7 "W+W+W+W+" "uuuuuuuu"]
   "web-key" [1 "W+W+W+W+" "uuuuuuuu"]
   "ask" [1 "++++++++" "uuuuuuuu"]
   "todo" [nil "++++++++" "++++++++"]
   "rlm-query" [nil "++++++++" "uuuuuuuu"]
   "mcp-list" [nil "????????" "uuuuuuuu"]
   "chmod" [nil "????????" "uuuuuuuu"]})

(def verdict-cell
  ``(do
     (defn verdict [op n]
       (try (do (cap/call op ;(seq [_ :range [0 n]] "0")) "+")
         ([err]
           (def e (string err))
           (cond
             (string/has-prefix? "refused for an untrusted turn: " e) "u"
             (= e "refused: this session may not read files") "r"
             (= e "refused: this session may not write files") "w"
             (= e "refused: this session may not run commands") "s"
             (= e "refused: this session may not use the web") "W"
             (= e "unknown capability request") "?"
             "+"))))
     (def out @{})
     (each [op n] (pairs OPS) (put out op (verdict op (or n 1))))
     (string/format "%j" (table/to-struct out)))``)

(defn ops-source [] (string/format "%j" (tabseq [[op [n]] :pairs expected] op (or n false))))

(defer (remove-tree root)
  (os/mkdir root)
  (def handlers {"todo" (fn [_ _] "[]") "rlm-query" (fn [_ _] "answer")})
  # A verdict per op for each column, in the order of the header.
  (def got @{})
  (each untrusted [false true]
    (each access [:none :read :write :shell]
      (each web [false true]
        (def s (open-eval-session :timeout 60 :handlers handlers
                                  :limits {:root root :access access :web web
                                           :untrusted-hosted ["todo"]}))
        (put s :untrusted untrusted)
        (def reply (eval-cell s (string/replace "OPS" (string "(quote " (ops-source) ")") verdict-cell)))
        (assert (reply :ok) (string/format "%q" reply))
        (eachp [op v] (parse (reply :value))
          (put got [op untrusted] (string (get got [op untrusted] "") v)))
        (close-eval-session s))))
  (eachp [op [_ owner untrusted]] expected
    (assert (= owner (got [op false])) (string/format "%s, owner's turns: %s, expected %s" op (got [op false]) owner))
    (assert (= untrusted (got [op true])) (string/format "%s, untrusted turns: %s, expected %s" op (got [op true]) untrusted)))

  # Arity: each operation is performed with exactly its declared number of arguments.
  (def s (open-eval-session :timeout 60 :handlers handlers :limits {:root root :access :shell :web true}))
  (def arity-cell
    ``(do
       (def out @{})
       (each [op n] (pairs OPS)
         (when n
           (put out op (seq [k :range [0 9]
                             :when (not= "unknown capability request"
                                         (try (do (cap/call op ;(seq [_ :range [0 k]] "0")) "")
                                           ([err] (string err))))]
                         k))))
       (string/format "%j" (table/to-struct out)))``)
  (def reply (eval-cell s (string/replace "OPS" (string "(quote " (ops-source) ")") arity-cell)))
  (assert (reply :ok) (string/format "%q" reply))
  (eachp [op ks] (parse (reply :value))
    (assert (deep= ks @[(get-in expected [op 0])]) (string/format "%s takes %q arguments" op ks)))
  # A hosted operation is admitted for an untrusted turn only as its host says (this session
  # names none in :untrusted-hosted).
  (put s :untrusted true)
  (assert (string/find "refused for an untrusted turn: todo" ((eval-cell s `(cap/call "todo" "get")`) :error)))
  (close-eval-session s)
  (def refused (try (eval-cell (open-eval-session :limits {:untrusted-hosted ["rlm-query"]}) "1") ([err] err)))
  (assert (= "untrusted-hosted names only hosted operations" refused) "only hosted operations are admitted"))
