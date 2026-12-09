# Profiles: named overlays in one agent dir (pa_core::settings::profiles).
#
# `<agent dir>/profiles/<name>.json` holds
# {"version": 1, "credentials": {<provider>: "<credential id>" | "default"},
#  "settings": {...}}: the credential a new session pins per provider, and a
# sparse settings overlay with the keys of settings.json that layers between
# the global and the project settings. A session's profile is its scope's
# `:profile` (data, never process state); no profile behaves as before.

(import ./std/json :as json)
(import ./locked_file :as locked)

(def dir-name "The directory beside settings.json that holds the profiles." "profiles")
(def env-var "The variable that selects a profile when no --profile flag does." "PRIME_AGENT_PROFILE")
(def default-credential "The credential value that names a provider's default slot." "default")
(def- version 1)
(def- max-name-chars 40)

(defn validate-name
  "Raise unless `name` is 1-40 ASCII letters, digits, '-' or '_' and not \"default\"."
  [name]
  (when (or (empty? name) (> (length name) max-name-chars))
    (errorf "a profile name is 1 to %d characters" max-name-chars))
  (unless (peg/match ~(* (some (+ (range "az" "AZ" "09") (set "-_"))) -1) name)
    (error "a profile name uses only letters, digits, '-' and '_'"))
  (when (= (string/ascii-lower name) default-credential)
    (error "\"default\" means no profile; choose another name"))
  name)

(defn profile-path
  "`<agent dir>/profiles/<name>.json` (the name validated)."
  [agent-dir name]
  (validate-name name)
  (string agent-dir "/" dir-name "/" name ".json"))

(defn load-profile
  ```The stored profile `name` as {:version :credentials :settings}, nil when
  it does not exist. Raises when it cannot be parsed or a newer build wrote it.```
  [agent-dir name]
  (def path (profile-path agent-dir name))
  (when (os/stat path)
    (def doc (try (json/decode (slurp path))
               ([err] (errorf "profile '%s': %s" name err))))
    (unless (dictionary? doc) (errorf "profile '%s': expected a JSON object" name))
    (def v (get doc :version 0))
    (when (> v version)
      (errorf "profile '%s' was written by a newer Prime Agent (version %d); update to use it" name v))
    {:version v
     :credentials (let [c (get doc :credentials {})] (if (dictionary? c) c {}))
     :settings (let [s (get doc :settings {})] (if (dictionary? s) s {}))}))

(defn save-profile
  "Store `profile` ({:credentials :settings}) as `name`: owner-only, locked, atomic."
  [agent-dir name profile]
  (def path (profile-path agent-dir name))
  (locked/make-dirs (locked/parent-dir path))
  (locked/with-lock path
    |(locked/write-private path (locked/pretty-json {:version version
                                                     :credentials (get profile :credentials {})
                                                     :settings (get profile :settings {})}))))

(defn list-profiles
  "Every stored profile's name, sorted."
  [agent-dir]
  (def dir (string agent-dir "/" dir-name))
  (sort (seq [f :in (or (try (os/dir dir) ([_] nil)) [])
              :when (string/has-suffix? ".json" f)
              :let [stem (string/slice f 0 -6)]
              :when (try (validate-name stem) ([_] nil))]
          stem)))

(defn credential-for
  ```The named credential id `profile` pins a new session to: its mapping for
  `provider` (else the profile's own defaultProvider), else its one named
  credential when no provider is known. "default" mappings pin nothing.```
  [profile &opt provider]
  (def provider (or provider (get-in profile [:settings :defaultProvider])))
  (def named (seq [[p id] :pairs (get profile :credentials {}) :unless (= id default-credential)]
               [(string p) id]))
  (if provider
    (when-let [hit (find |(= ($ 0) provider) named)] (hit 1))
    (when (= 1 (length named)) ((first named) 1))))
