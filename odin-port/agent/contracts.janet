# Trusted executable field declarations: [name predicate required?].
# Return a fresh validated object; unknown fields are refused.
(defn contract-decode [fields input]
  (assert (or (table? input) (struct? input)) "expected object")
  (def out @{})
  (each [name predicate required] fields
    (def value (get input name))
    (if (nil? value)
      (assert (not required) (string "missing field " name))
      (do
        (assert (predicate value) (string "invalid field " name))
        (put out name value))))
  (each key (keys input)
    (assert (not (nil? (get out key))) (string "unknown or null field " key)))
  out)
