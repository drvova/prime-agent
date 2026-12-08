# The kernel's golden corpus: each case is a name and the cells it runs, in
# order, in one fresh session kernel. `make janet-golden` (BLESS=1 to
# re-bless) compares every cell's result with test/golden/expected.jsonl;
# review reads a re-blessed record's diff as the list of user-visible changes.
@[
 ["arithmetic" ["(+ 1 2)" "(/ 1 3)" "(* 1e300 1e300)" "(math/floor -2.5)" "(int? 3)"]]
 ["printing" [`"text"` "[1 2 3]" "@[1 2]" "{:b 2 :a 1}" "@{:a 1}" ":kw" "'sym" "nil" "(fn [] 1)" "(fn named [] 1)" "(fiber/new (fn [] 1))"]]
 ["definitions persist" ["(def x 41)" "(defn f [y] (+ x y))" "(f 1)" "(var v 1) (++ v) v"]]
 ["output and value" [`(print "hello") 42` `(prin "a") (prin "b") nil` `(eprint "to stderr") :ok`]]
 ["errors" ["(error \"boom\")" "(car 5)" "(+ 1 :a)" "(get-in nil [:a :b])" "(assert false \"no\")"]]
 ["unbound and escapes refused" ["(os/exit 1)" "(slurp \"/etc/passwd\")" "(os/shell \"id\")" "(eval '(+ 1 2))"
                                  "(require \"os\")" "(ffi/native)" "(file/open \"/tmp/x\" :w)" "(dyn :args)"]]
 ["limits" ["(string/repeat \"x\" 100000000)" "(array/new-filled 100000000 0)" "(var d '()) (for i 0 1000 (set d [d])) 1"
            "(defn deep [n] (+ 1 (deep n))) (deep 0)"]]
 ["reader" ["(+ 1" "))" "@[1 2" "\"unterminated"]]
 ["fibers and jobs" ["(def j (job-spawn \"(+ 20 22)\"))" "((job-wait j :timeout 5) :value)" "(par-map inc [1 2 3])" "(par |1 |2)"]]
 ["tool contracts" ["(fs-read)" "(fs-read 5)" "(fs-read \"x\" :bogus 1)" "(fs-read \"x\" :start)" "(todo :set [\"a\" \"b\"])" "(todo)"]]
 ["api-help" ["(string? (api-help))" "(not (nil? (string/find \"fs-read\" (api-help))))"]]
]
