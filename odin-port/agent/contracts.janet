# Trusted executable field declarations: [name check required? description? default?].
# check is a predicate function or a JSON type keyword; typed fields also derive
# JSON schema, so a declaration is the single source of validation and schema.
# Decoding returns a fresh validated object; unknown fields are refused. An absent
# optional field with a default decodes as its default (Rust: serde defaults beside the
# schema's "default"), which the schema states.

(def json-types
  {:string string? :integer int? :number number? :boolean boolean?
   :object dictionary? :array indexed?})

(defn- check-of [check]
  (if (keyword? check)
    (or (json-types check) (error (string "unknown field type " check)))
    check))

(defn- checked-default [name check required default]
  (unless (nil? default)
    (assert (not required) (string "required field " name " has a default"))
    (assert ((check-of check) default) (string "invalid default for field " name)))
  default)

(defn contract-decode [fields input]
  (assert (dictionary? input) "expected object")
  (def out @{})
  (each [name check required _ default] fields
    (def value (get input name))
    (if (nil? value)
      (do
        (assert (not required) (string "missing field " name))
        (put out name (checked-default name check required default)))
      (do
        (assert ((check-of check) value) (string "invalid field " name))
        (put out name value))))
  (each key (keys input)
    (assert (not (nil? (get out key))) (string "unknown or null field " key)))
  out)

(defn contract-schema [fields]
  (def properties @{})
  (each [name check required description default] fields
    (assert (keyword? check) (string "field " name " has no JSON type"))
    (def property @{:type check})
    (when description (put property :description description))
    (unless (nil? (checked-default name check required default)) (put property :default default))
    (put properties name (table/to-struct property)))
  {:type "object" :properties properties :additionalProperties false
   :required (seq [[name _ required] :in fields :when required] name)})
