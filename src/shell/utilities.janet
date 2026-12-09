# The built-in shell's utilities by name: the commands that run inside the
# daemon rather than as programs (pa-shell util/mod.rs's table). Each is
# (fn [u] status) of an invocation (./util/invocation).

(import ./util/files :as files)
(import ./util/text :as text)
(import ./util/grep :as grep)
(import ./util/sed :as sed)
(import ./util/ls :as ls)
(import ./util/find :as find)
(import ./util/system :as system)
(import ./util/jq :as jq)

(def table
  "Utility name -> its function."
  @{"cat" files/cat "head" files/head "tail" files/tail "tac" files/tac "wc" files/wc
   "tee" files/tee "touch" files/touch "mkdir" files/mkdir "rmdir" files/rmdir "rm" files/rm
   "cp" files/cp "mv" files/mv "chmod" files/chmod "basename" files/basename
   "dirname" files/dirname "realpath" files/realpath
   "sort" text/sort-cmd "uniq" text/uniq "cut" text/cut "tr" text/tr "seq" text/seq-cmd
   "yes" text/yes
   "grep" grep/grep "sed" sed/sed "ls" ls/ls "find" find/find-cmd
   "xargs" system/xargs "sleep" system/sleep "env" system/env "printenv" system/env
   "which" system/which "date" system/date "uname" system/uname "whoami" system/whoami
   "jq" jq/jq})
