# Command-line parsing from a declarative spec.
#
#   (def spec {:name "prime-agent" :doc "..."
#              :options {:mode {:kind :string :short "m" :doc "run mode" :default "tui"
#                               :choices ["tui" "daemon" "rpc"]}
#                        :verbose {:kind :flag :short "v"}
#                        :tag {:kind :string :many true}}
#              :positional [{:name :prompt :many true}]})
#   (parse spec ["--mode" "daemon" "hello"])
#   # => {:mode "daemon" :verbose false :tag @[] :prompt @["hello"]}

(defn- opt-name [k] (string "--" k))

(defn- convert [k o raw]
  (def v (case (get o :kind :string)
           :string raw
           :int (let [n (scan-number raw)]
                  (unless (int? n) (errorf "option %s expects an integer, got %v" (opt-name k) raw))
                  n)
           :number (or (scan-number raw) (errorf "option %s expects a number, got %v" (opt-name k) raw))
           (errorf "option %s has unknown kind %v" (opt-name k) (o :kind))))
  (when-let [cs (o :choices)]
    (unless (index-of v cs)
      (errorf "option %s must be one of %s, got %v" (opt-name k) (string/join cs ", ") v)))
  v)

(defn parse
  "Parse `args` (strings) against `spec`; raises a message naming the bad argument."
  [spec args]
  (def options (get spec :options {}))
  (def by-long @{})
  (def by-short @{})
  (eachp [k o] options
    (put by-long (string k) k)
    (when-let [s (o :short)] (put by-short s k)))
  (def out @{})
  (eachp [k o] options
    (put out k (cond (o :many) @[]
                     (= (o :kind) :flag) false
                     (o :default))))
  (def rest @[])
  (var i 0)
  (var only-positional false)
  (while (< i (length args))
    (def a (args i))
    (cond
      only-positional (array/push rest a)
      (= a "--") (set only-positional true)
      (and (string/has-prefix? "-" a) (> (length a) 1))
      (let [long? (string/has-prefix? "--" a)
            body (string/slice a (if long? 2 1))
            eq (string/find "=" body)
            name (if eq (string/slice body 0 eq) body)
            inline (when eq (string/slice body (inc eq)))
            k (if long? (by-long name) (by-short name))]
        (unless k (errorf "unknown option %s" a))
        (def o (options k))
        (if (= (o :kind) :flag)
          (do
            (when inline (errorf "option %s takes no value" (opt-name k)))
            (put out k true))
          (let [raw (or inline
                        (do (++ i)
                          (when (>= i (length args)) (errorf "option %s needs a value" (opt-name k)))
                          (args i)))
                v (convert k o raw)]
            (if (o :many) (array/push (out k) v) (put out k v)))))
      (array/push rest a))
    (++ i))
  (def pos (get spec :positional []))
  (var j 0)
  (each p pos
    (cond
      (p :many) (do (put out (p :name) (array/slice rest j)) (set j (length rest)))
      (< j (length rest)) (do (put out (p :name) (rest j)) (++ j))
      (p :required) (errorf "missing argument <%s>" (p :name))))
  (when (< j (length rest)) (errorf "unexpected argument %v" (rest j)))
  (table/to-struct out))

(defn help
  "Render usage text for a spec."
  [spec]
  (def buf @"")
  (buffer/push buf "Usage: " (spec :name) " [options]")
  (each p (get spec :positional [])
    (buffer/push buf " " (if (p :required) "<" "[") (string (p :name)) (if (p :many) "..." "")
                 (if (p :required) ">" "]")))
  (buffer/push buf "\n")
  (when-let [d (spec :doc)] (buffer/push buf "\n" d "\n"))
  (def options (get spec :options {}))
  (unless (empty? options)
    (buffer/push buf "\nOptions:\n")
    (each k (sort (keys options))
      (def o (options k))
      (def left (string (if (o :short) (string "-" (o :short) ", ") "    ")
                        "--" k (if (= (o :kind) :flag) "" " <value>")))
      (buffer/push buf "  " left (string/repeat " " (max 1 (- 28 (length left))))
                   (get o :doc "")
                   (if (o :choices) (string " (" (string/join (o :choices) "|") ")") "")
                   (if (and (o :default) (not= (o :kind) :flag)) (string " [default: " (o :default) "]") "")
                   "\n")))
  (string buf))
