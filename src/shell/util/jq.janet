# `jq`: run a jq filter over JSON on the built-in jq (src/shell/jq/*), with
# jq 1.7's command line, printed values and exit codes (pa-shell
# util/jq.rs).
#
# Options: -r -j -c -n -s -e -S -R -M -f, -L DIR, --tab, --indent N, --arg
# NAME VALUE, --argjson NAME JSON, --slurpfile NAME FILE, --rawfile NAME
# FILE, --args, --jsonargs, --seq, --stream, --unbuffered, and their long
# names. Anything else (-a, -C, --stream-errors, ...) is the program's, as
# is a filter that does not compile here when a jq program is installed (jq
# then says in its own words whether the filter is wrong). Several input
# files are one stream; `env` and `$ENV` are the shell's exported
# variables; `localtime` and `strflocaltime` read the shell's TZ; `import`
# and `include` find modules in the directories -L names (~/.jq when none
# does), and a ~/.jq file is included in every filter. `debug`, `stderr`
# and errors go to the command's standard error; `halt` ends the command.
# JSON nested deeper than 256 levels (jq 1.7's MAX_PARSING_DEPTH) is refused wherever it is read, and
# a filter longer than 16 KiB or nesting brackets deeper than 256 goes to
# the program. A long filter yields now and then, so a stop ends it.

(import ../streams :as io)
(import ./invocation :as inv)
(import ../jq/value :as v)
(import ../jq/parse :as parse)
(import ../jq/eval :as jq-eval)

(def- filter-bytes "The longest filter run here." (* 16 1024))
(def- filter-depth "The deepest nesting of brackets in a filter run here." 256)

(def- short-names
  {"r" "raw-output" "j" "join-output" "c" "compact-output" "n" "null-input" "s" "slurp"
   "e" "exit-status" "S" "sort-keys" "R" "raw-input" "M" "monochrome-output" "f" "from-file" "L" "library-path"})

(def- usage-hint
  "What jq 1.7 says after an argument it cannot use."
  "Use jq --help for help with command-line options,\nor see the jq manpage, or online docs  at https://jqlang.github.io/jq")

(defn jq
  "`jq [OPTIONS] [FILTER] [FILES...]`"
  [u]
  (def o @{:indent "  "})
  (var positional :files)
  (def named @[])
  (var filter nil)
  (def files @[])
  (def positionals @[])
  (def library @[])
  (var options-ended false)
  (var misuse nil)
  (def args (u :args))
  (var i 0)
  (defn next-word [] (++ i) (get args i))
  (while (and (< i (length args)) (nil? misuse))
    (def word (args i))
    (cond
      (or options-ended (= word "-") (not (string/has-prefix? "-" word)))
      (cond
        (nil? filter) (set filter word)
        (= positional :files) (array/push files word)
        (= positional :strings) (array/push positionals word)
        (array/push positionals [:json word]))
      (= word "--") (set options-ended true)
      (and (string/has-prefix? "-L" word) (> (length word) 2))
      (array/push library (string/slice word (if (string/has-prefix? "-L=" word) 3 2)))
      (each flag (if (string/has-prefix? "--" word)
                   [(string/slice word 2)]
                   (map |(or (short-names (string/from-bytes $)) (inv/unsupported (string "option -" (string/from-bytes $))))
                        (string/slice word 1)))
        (case flag
          "raw-output" (put o :raw true)
          "join-output" (do (put o :raw true) (put o :join true))
          "compact-output" (put o :indent nil)
          "null-input" (put o :null-input true)
          "slurp" (put o :slurp true)
          "exit-status" (put o :exit-status true)
          "sort-keys" (put o :sort true)
          "raw-input" (put o :raw-input true)
          "from-file" (put o :from-file true)
          "tab" (put o :indent "\t")
          "monochrome-output" nil
          "unbuffered" (put o :unbuffered true)
          "seq" (put o :seq true)
          "stream" (put o :stream true)
          "library-path" (if-let [d (next-word)] (array/push library d) (set misuse "-L takes a parameter: (e.g. -L /search/path or -L/search/path)"))
          "indent" (let [w (next-word) k (and w (peg/match ~(* (number (some (range "09"))) -1) w))]
                     (cond
                       (nil? k) (set misuse "--indent takes a number")
                       (> (k 0) 7) (set misuse "Cannot indent more than 7 characters")
                       (put o :indent (if (= (k 0) 0) nil (string/repeat " " (k 0))))))
          "args" (set positional :strings)
          "jsonargs" (set positional :json)
          (if (index-of flag ["arg" "argjson" "slurpfile" "rawfile"])
            (let [name (next-word) value (next-word)]
              (if (and name value)
                (array/push named [flag name value])
                (set misuse (string "--" flag " takes two parameters"))))
            (inv/unsupported (string "option --" flag))))))
    (++ i))
  # A file named by an option: its text, or why it cannot be read.
  (defn read-file [p]
    (var why nil)
    (def text (inv/read-text u p |(set why $)))
    (if why [nil (string "Could not open " p ": " why)] [text nil]))
  (def source
    (cond
      misuse nil
      (o :from-file) (let [[text why] (read-file (or filter "."))] (when why (set misuse why)) text)
      (or filter ".")))
  (when (and source (> (length source) filter-bytes))
    (inv/unsupported (string "a filter longer than " filter-bytes " bytes")))
  (when source
    (var depth 0) (var deepest 0)
    (each c source
      (cond (index-of c [40 91 123]) (do (++ depth) (set deepest (max deepest depth)))
            (index-of c [41 93 125]) (set depth (max 0 (dec depth)))))
    (when (> deepest filter-depth)
      (inv/unsupported (string "a filter that nests brackets more than " filter-depth " deep"))))
  # Modules: the directories searched (jq's ~/.jq default when -L names
  # none), and a source's [text dir file] there, or nil.
  (def home ((u :env) "HOME"))
  (defn expand-dir [d from]
    (cond
      (and home (or (= d "~") (string/has-prefix? "~/" d))) (string home (string/slice d 1))
      (string/has-prefix? "/" d) d
      (string from "/" d)))
  (def search-dirs
    (if (empty? library)
      (let [d (and home (string home "/.jq"))] (if (and d (= :directory (os/stat d :mode))) [d] []))
      (map |(expand-dir $ (u :cwd)) library)))
  (defn locate [path ext search from]
    (var found nil)
    (def base (last (string/split "/" path)))
    (each d (if search (map |(expand-dir $ from) search) search-dirs)
      (each candidate [(string d "/" path ext) (string d "/" path "/" base ext)]
        (when (and (nil? found) (= :file (os/stat candidate :mode)))
          (when-let [text (try (slurp candidate) ([_] nil))]
            (set found [(string text) (string/slice candidate 0 (last (string/find-all "/" candidate))) candidate])))))
    found)
  (def implicit
    (when-let [p (and home (string home "/.jq"))]
      (when (= :file (os/stat p :mode))
        (when-let [text (try (slurp p) ([_] nil))] [(string text) home]))))
  (var filter-env nil)
  # Compiled: the tree, or the faults that keep it from running.
  (def compiled
    (when source
      (try
        (let [program (parse/parse-program source)
              tree (program :tree)
              env (jq-eval/link (program :directives) locate (u :cwd) implicit)
              faults (jq-eval/undefined tree [;(map |($ 1) named) "ARGS" "ENV" "__prog_args"] env)]
          (set filter-env env)
          (if (empty? faults) tree faults))
        ([e f] (if-let [m (v/jq-error e)] @[m] (propagate e f))))))
  (when (and (array? compiled) ((u :find-program) "jq"))
    (inv/unsupported "this filter"))
  (cond
    misuse (do (inv/err u "jq: error: " misuse "\n") 2)
    (array? compiled)
    (do (each fault compiled (inv/err u "jq: error: " fault "\n"))
      (inv/err u "jq: " (length compiled) " compile error" (if (= 1 (length compiled)) "" "s") "\n")
      3)
    (do
      # The variables: the named arguments, $ARGS and $ENV.
      (def vars @{})
      (def named-pairs @[])
      (each [flag name value] named
        (unless misuse
          (def bound
            (case flag
              "arg" value
              "argjson" (try (v/parse-json value)
                          ([e f] (if-let [m (v/jq-error e)] (do (set misuse (string "invalid JSON text passed to --argjson\n" usage-hint)) nil)
                                   (propagate e f))))
              "rawfile" (let [[text why] (read-file value)] (if why (do (set misuse (string "Bad JSON in --rawfile " name " " value ": " why)) nil) text))
              "slurpfile" (let [[text why] (read-file value)]
                            (if why (do (set misuse (string "Bad JSON in --slurpfile " name " " value ": " why)) nil)
                              (try (let [next-value (v/reader (let [left @[text]] |(array/pop left)))
                                         out @[]]
                                     (while (def x (next-value)) (array/push out x))
                                     (tuple ;out))
                                ([e f] (if-let [m (v/jq-error e)] (do (set misuse (string "Bad JSON in --slurpfile " name " " value ": " m)) nil)
                                         (propagate e f))))))))
          (unless misuse
            (put vars name bound)
            (array/push named-pairs [name bound]))))
      (def positional-values
        (seq [p :in positionals :until misuse]
          (if (tuple? p)
            (try (v/parse-json (p 1))
              ([e f] (if-let [m (v/jq-error e)] (do (set misuse (string "invalid JSON text passed to --jsonargs\n" usage-hint)) :null)
                       (propagate e f))))
            p)))
      (if misuse
        (do (inv/err u "jq: " misuse "\n") 2)
        (do
          (def environment ((u :environment)))
          (put vars "ENV" (v/make-obj (map |[$ (environment $)] (sort (keys environment)))))
          (put vars "ARGS" (v/make-obj [["positional" (tuple ;positional-values)] ["named" (v/make-obj named-pairs)]]))
          (put vars "__prog_args" [])
          # The inputs: the files in turn, or the command's input.
          (var unopened false)
          (def sources @[])
          (if (empty? files) (array/push sources [:null (u :in)]))
          (each f files
            (if (= f "-")
              (array/push sources [:null (u :in)])
              (when-let [in (inv/open-input u f (fn [why] (inv/err u "jq: error: Could not open " f ": " why "\n") (set unopened true)))]
                (array/push sources [f in]))))
          # The newlines read of the current input, for input_line_number.
          (def lines @{:count 0})
          (def ctx @{:filename :null :stderr |(inv/err u $) :tz ((u :env) "TZ")
                     :line-number (fn [] (lines :count))
                     :locate locate})
          (var at 0)
          # The inputs are one stream, read as jq reads them: a value or a
          # raw line may run on from one file into the next, the parser's
          # line and column go on across them, and input_filename and
          # input_line_number name the file being read.
          (var open-in nil)
          (def joined @{:pending @"" :pos 0
                        :read (fn []
                                (var chunk nil)
                                (while (and (nil? chunk) (or open-in (< at (length sources))))
                                  (unless open-in
                                    (def [name in] (sources at))
                                    (++ at)
                                    (put ctx :filename name)
                                    (put lines :count 0)
                                    (set open-in in))
                                  (set chunk (io/read-chunk open-in))
                                  (unless chunk (set open-in nil)))
                                chunk)})
          (def current (if (o :raw-input)
                         (fn [] (when-let [[line] (io/read-line-raw joined)] line))
                         (v/reader |(io/read-chunk joined) :lines lines :seq (o :seq)
                                   :warn |(inv/err u "jq: ignoring parse error: " $ "\n"))))
          (var current-done false)
          (var broken false)
          # With --stream, the events of the value read last, not yet given.
          (def events @[])
          (var events-at 0)
          (def to-stream (when (o :stream) (parse/parse "tostream")))
          (defn next-value []
            (var out nil)
            (while (and (nil? out) (not broken) (or (< events-at (length events)) (not current-done)))
              (if (< events-at (length events))
                (do (set out (events events-at)) (++ events-at))
                (do
                  (def got (try (current) ([e f] (set broken true) (propagate e f))))
                  (cond
                    (nil? got) (set current-done true)
                    to-stream (do (array/clear events) (set events-at 0)
                                (jq-eval/run-filter to-stream got @{} @{:stderr |(inv/err u $)} |(array/push events $)))
                    (set out got)))))
            out)
          (put ctx :next-input next-value)
          # jq's output is a stdio stream on a pipe: written a 4096-byte
          # block at a time and at exit (each value with --unbuffered), so
          # its errors come out ahead of the values printed before them.
          (def pending-out @"")
          (defn flush-out [upto]
            (when (pos? upto)
              (inv/out u (string/slice pending-out 0 upto))
              (def rest (buffer/slice pending-out upto))
              (buffer/clear pending-out)
              (buffer/push pending-out rest)))
          (defn print-value [x]
            (when (o :seq) (buffer/push pending-out "\x1e"))
            (if (and (o :raw) (string? x))
              (buffer/push pending-out x)
              (v/write-value pending-out x (o :indent) (o :sort)))
            (unless (o :join) (buffer/push pending-out "\n"))
            (flush-out (if (o :unbuffered) (length pending-out) (* 4096 (div (length pending-out) 4096)))))
          (var failure nil)
          (var last-truth nil)
          (var halted false)
          # The main inputs: null once (-n), all as one (-s), or each in turn.
          (var main-done false)
          (defn next-main []
            (cond
              main-done nil
              (o :null-input) (do (set main-done true) :null)
              (and (o :slurp) (o :raw-input))
              (do (set main-done true)
                (string/join (map (fn [[_ in]] (io/read-all in)) sources)))
              (o :slurp)
              (do (set main-done true)
                (def all @[])
                (while (def x (next-value)) (array/push all x))
                (tuple ;all))
              (next-value)))
          (defer (flush-out (length pending-out))
           (while (not halted)
            (def input (try (next-main)
                         ([e f] (if-let [m (v/jq-error e)]
                                  (do (inv/err u "jq: parse error: " (v/to-text m) "\n") (set failure 5) nil)
                                  (propagate e f)))))
            (if (nil? input)
              (set halted true)
              (do
                (set failure nil)
                (try (jq-eval/run-filter compiled input vars ctx
                                    (fn [x] (set last-truth (v/truthy x)) (print-value x))
                                    filter-env)
                  ([e f]
                    (cond
                      (v/jq-error e)
                      # jq names where in the input it was: the file
                      # and the newlines read of it, `<unknown>` before
                      # any input was opened (-n).
                      (let [m (v/jq-error e)
                            where (if (= at 0) "<unknown>"
                                    (string (if (= (ctx :filename) :null) "<stdin>" (ctx :filename)) ":" (lines :count)))]
                        (if (string? m)
                          (inv/err u "jq: error (at " where "): " m "\n")
                          (inv/err u "jq: error (at " where ") (not a string): " (v/to-json m) "\n"))
                        (set failure 5))
                      (and (table? e) (not= nil (e :jq/halt)))
                      (do (set failure (e :jq/halt)) (set halted true))
                      (propagate e f)))))))
          (cond
            unopened 2
            failure failure
            (not (o :exit-status)) 0
            (= last-truth true) 0
            (= last-truth false) 1
            4)))))))
