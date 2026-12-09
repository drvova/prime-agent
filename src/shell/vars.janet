# The built-in shell's variables: a name holds a string, or an array, a
# table {:kind :indexed|:assoc :items {key value} :order [key...]} (an
# indexed array's keys are numbers and it may have holes; an associative
# array keeps its keys in the order they were first set). A shell's
# variables are its :vars table; these functions read and change it.

(defn array? "Whether `v` is an array." [v] (table? v))

(defn new-array
  "An empty array of `kind` (:indexed or :assoc)."
  [kind]
  @{:kind kind :items @{} :order @[]})

(defn keys-of
  "An array's keys in order: an indexed array's ascending."
  [a]
  (if (= (a :kind) :indexed)
    (sort (keys (a :items)))
    (filter |(has-key? (a :items) $) (a :order))))

(defn values-of
  "An array's values in its keys' order; a string is a one-element list."
  [v]
  (cond
    (nil? v) @[]
    (array? v) (map |((v :items) $) (keys-of v))
    @[v]))

(defn scalar
  "A value as a string reads it: an array's element 0 (or first key), nil when unset."
  [v]
  (if (array? v)
    (if (= (v :kind) :indexed) (get (v :items) 0) (get (v :items) "0"))
    v))

(defn copy
  "A copy of a variables table whose arrays are copies too (a subshell's)."
  [vars]
  (def out @{})
  (eachp [k v] vars
    (put out k (if (array? v) @{:kind (v :kind) :items (merge @{} (v :items)) :order (array/slice (v :order))} v)))
  out)

(defn element
  "Element `key` of variable `name` (a number for an indexed array, a string
  for an associative one); a string variable has only element 0."
  [vars name key]
  (def v (get vars name))
  (cond
    (nil? v) nil
    (array? v) (if (and (= (v :kind) :indexed) (number? key) (neg? key))
                 (let [ks (keys-of v)] (when-let [top (last ks)] (get (v :items) (+ top 1 key))))
                 (get (v :items) key))
    (= key 0) v))

(defn put-element
  "Set element `key` of `name`, making it an indexed array when it is not one."
  [vars name key0 value]
  (var key key0)
  (var v (get vars name))
  (unless (array? v)
    (def a (new-array :indexed))
    (when v (put (a :items) 0 v))
    (put vars name a)
    (set v a))
  (when (and (= (v :kind) :indexed) (number? key) (neg? key))
    (if-let [top (last (keys-of v))]
      (set key (+ top 1 key))
      (error @{:shell/error (string "bash: " name "[" key "]: bad array subscript")})))
  (unless (has-key? (v :items) key) (array/push (v :order) key))
  (put (v :items) key value))

(defn remove-element
  "Unset element `key` of `name`."
  [vars name key]
  (def v (get vars name))
  (cond
    (array? v) (put (v :items) key nil)
    (= key 0) (put vars name nil)))

(defn put-array
  "Give `name` the indexed array `values`, or append them with `append`."
  [vars name values append]
  (def old (get vars name))
  (def a (if (and append (array? old)) old (new-array (if (array? old) (old :kind) :indexed))))
  (when (and append (string? old)) (put (a :items) 0 old) (array/push (a :order) 0))
  (var next (if-let [top (last (keys-of a))] (if (number? top) (inc top) 0) 0))
  (each x values
    (put (a :items) next x)
    (array/push (a :order) next)
    (++ next))
  (put vars name a))
