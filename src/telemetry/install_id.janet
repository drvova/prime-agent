# The pseudonymous installation identity (`pa-telemetry` `install_id`):
# <agentDir>/telemetry.json {"version": 1, "installationId": "<uuid>"},
# created once, mode 0600, and validated on every read. Two processes that
# create it at once agree on one id: the file is published by a hard link,
# which only one of them wins, so no reader ever sees half a file.

(import ../std/json :as json)
(import ./catalog :as catalog)

(def state-file "The identity's file name in the agent dir." "telemetry.json")
(def- state-version 1)

(defn uuid-v4
  "A random (version 4) uuid in the canonical dashed shape."
  []
  (def b (buffer (os/cryptorand 16)))
  (put b 6 (bor 0x40 (band (b 6) 0x0f)))
  (put b 8 (bor 0x80 (band (b 8) 0x3f)))
  (def hex (string/join (map |(string/format "%02x" $) b)))
  (string (string/slice hex 0 8) "-" (string/slice hex 8 12) "-" (string/slice hex 12 16) "-"
          (string/slice hex 16 20) "-" (string/slice hex 20 32)))

(defn- read-id
  "The valid id in the file at `path`, or nil (missing, unreadable or not a valid state)."
  [path]
  (def text (try (slurp path) ([_] nil)))
  (def state (when text (try (json/decode text) ([_] nil))))
  (when (and (dictionary? state) (= state-version (state :version)) (catalog/uuid? (state :installationId)))
    (state :installationId)))

(defn existing-install-id
  "The agent dir's installation id, or nil when none was created (or the file is not valid)."
  [dir]
  (read-id (string dir "/" state-file)))

(defn- write-exclusive
  "Create `path` with `payload`, mode 0600; false when it exists already."
  [path payload]
  (def f (try (os/open path :wce 8r600) ([_] nil)))
  (when f
    (defer (:close f) (:write f payload))
    true))

(defn install-id
  ```The agent dir's installation id, created (0600) when there is none. A
  file that is not a valid state is replaced. Raises when the dir cannot be
  written.```
  [dir]
  (or (existing-install-id dir)
      (do
        (unless (os/stat dir) (os/mkdir dir))
        (def path (string dir "/" state-file))
        (def payload (json/encode {:version state-version :installationId (uuid-v4)}))
        (def tmp (string path "." (uuid-v4) ".tmp"))
        (unless (write-exclusive tmp payload) (errorf "cannot create %s" tmp))
        (def linked (try (do (os/link tmp path) true) ([_] false)))
        (os/rm tmp)
        (or (existing-install-id dir)
            (do
              # A file is there but not a valid state (a broken earlier write): replace it.
              (when linked (errorf "cannot read back %s" path))
              (def tmp2 (string path "." (uuid-v4) ".tmp"))
              (unless (write-exclusive tmp2 payload) (errorf "cannot create %s" tmp2))
              (os/rename tmp2 path)
              (or (existing-install-id dir) (errorf "cannot read back %s" path)))))))
