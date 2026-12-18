# Trusted executable field declarations: [name check required? description? schema?].
# check is a predicate function or a JSON type keyword; typed fields also derive
# JSON schema, so a declaration is the single source of validation and schema.
# Decoding returns a fresh validated object; unknown fields are refused.

(def json-types
  {:string string? :integer int? :number number? :boolean boolean?
   :object dictionary? :array indexed?})

(defn strings? "Whether v is a list of strings." [v] (and (indexed? v) (all string? v)))

(defn- check-of [check]
  (if (keyword? check)
    (or (json-types check) (error (string "unknown field type " check)))
    check))

(defn contract-decode [fields input]
  (assert (dictionary? input) "expected object")
  (def out @{})
  (each [name check required] fields
    (def value (get input name))
    (if (nil? value)
      (assert (not required) (string "missing field " name))
      (do
        (assert ((check-of check) value) (string "invalid field " name))
        (put out name value))))
  (each key (keys input)
    (assert (not (nil? (get out key))) (string "unknown or null field " key)))
  out)

# A field may carry its property's JSON schema as a fifth element (nested items, enums,
# unions); its check (then any predicate) still validates the value.
(defn contract-schema [fields]
  (def properties @{})
  (each [name check _ description schema] fields
    (assert (or schema (keyword? check)) (string "field " name " has no JSON type"))
    (def property (or schema {:type check}))
    (put properties name (if description (merge property {:description description}) property)))
  {:type "object" :properties properties :additionalProperties false
   :required (seq [[name _ required] :in fields :when required] name)})
