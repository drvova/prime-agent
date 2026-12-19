# Trusted executable field declarations: [name check required? description? schema?].
# check is a predicate function (which may raise its own message instead of answering
# false) or a JSON type keyword; typed fields also derive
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

(defn contract-check "value if it passes field's check, else the field's error." [field value]
  (def [name check] field)
  (assert ((check-of check) value) (string "invalid field " name))
  value)

(defn contract-decode [fields input]
  (assert (dictionary? input) "expected object")
  (def out @{})
  (each field fields
    (def [name _ required] field)
    (def value (get input name))
    (if (nil? value)
      (assert (not required) (string "missing field " name))
      (put out name (contract-check field value))))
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

# OMP settings (config.yml, agent/omp-config.janet omp-settings) declared once by their
# owner: (settings-section owner prefix rows), each row [path check default doc], path
# OMP's dotted key, check as a field's. settings-read gives the owner its values by key:
# the path after prefix in kebab case ("compaction.thresholdPercent" under "compaction" is
# :threshold-percent); an unset value, or one its check refuses, is the default. /settings
# lists every declared path with its default and doc (settings-declared).
(def settings-sections "Every declared settings section, by owner." @{})

(defn settings-section [owner prefix rows]
  (def section {:owner owner :prefix prefix :rows rows})
  (put settings-sections owner section)
  section)

# One setting by its dotted path ("compaction.enabled") in settings (omp-settings, or a
# merged map): the nested value, else a key written with the dots in it, else default.
(defn setting [settings path &opt default]
  (def root (or (get settings :merged) settings))
  (var at root)
  (each p (string/split "." path) (set at (when (dictionary? at) (get at p))))
  (cond
    (not (nil? at)) at
    (not (nil? (get root path))) (get root path)
    default))

(defn settings-valid? "Whether value passes the declared row's check." [row value]
  (truthy? ((check-of (row 1)) value)))

(defn- settings-key [prefix path]
  (def rel (if (and prefix (string/has-prefix? (string prefix ".") path)) (string/slice path (+ 1 (length prefix))) path))
  (keyword (peg/replace-all '(+ (set "._") (range "AZ"))
                            |(if (index-of $ ["." "_"]) "-" (string "-" (string/ascii-lower $))) rel)))

(defn settings-read "Section's values in settings, by key." [section settings]
  (tabseq [row :in (section :rows) :let [[path _ default] row v (setting settings path)]]
    (settings-key (section :prefix) path)
    (if (and (not (nil? v)) (settings-valid? row v)) v default)))

(defn settings-declared "The declared row of path, or nil." [path]
  (some (fn [section] (find |(= path ($ 0)) (section :rows))) (values settings-sections)))
