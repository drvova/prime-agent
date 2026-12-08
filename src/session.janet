# Saved sessions: their records and transcripts in the agent store, the
# leases that keep two processes from writing one session, and revival.
#
# A transcript is the recovery source: a session is rebuilt from it with a
# fresh kernel, and the model is told once that its kernel definitions from
# before are gone.

(import ./log :as log)
(import ./types :as types)
(import ./agent :as agent)
(import ./continual :as continual)

(def kernel-reset-notice
  "The note a revived session's model gets once."
  "[harness] This session was restored from its transcript with a fresh kernel: definitions from earlier cells are gone; define again what you still need.")

# ------------------------------------------------------------------
# Leases

(defn- own-pid [] (scan-number (os/readlink "/proc/self")))

(defn- alive? [pid] (and pid (os/stat (string "/proc/" pid))))

(defn acquire-lease
  ```Take the lease on session `id` under `dir`, or raise naming its holder.
  A lease whose holder process is gone is taken over.```
  [dir id]
  (def ldir (string dir "/leases"))
  (unless (os/stat ldir) (os/mkdir ldir))
  (def path (string ldir "/" id ".lock"))
  (defn try-create []
    (try (do (def f (os/open path :wce)) (ev/write f (string (own-pid))) (ev/close f) true)
      ([_] false)))
  (unless (try-create)
    (def holder (scan-number (string (or (try (slurp path) ([_] nil)) ""))))
    (if (alive? holder)
      (errorf "session %s is held by process %d" id holder)
      (do (os/rm path)
        (unless (try-create) (errorf "session %s: lost the race for its lease" id)))))
  path)

(defn release-lease "Give up a lease taken by `acquire-lease`." [path]
  (when (os/stat path) (os/rm path)))

# ------------------------------------------------------------------
# Transcripts

(defn- to-json-message [m]
  (merge m {:role (string (m :role))}))

(defn- from-json-message [m]
  (merge m {:role (keyword (m :role))
            :calls (when (m :calls) (tuple/slice (m :calls)))}))

(defn create
  "Record a new session; returns its record."
  [store &named cwd model id]
  (def id (or id (types/new-id "session")))
  (log/put-key store (string "session/" id) {:id id :cwd cwd :model (or model "faux") :created (os/time)}))

(defn record "A session's record, or nil." [store id] (log/get-key store (string "session/" id)))

(defn list-sessions "Every session record, newest first." [store]
  (reverse (sort-by |($ :created) (map |(log/get-key store $) (log/keys-with-prefix store "session/")))))

(defn save-new-messages
  "Append the session's messages not yet saved; returns how many were written."
  [store s]
  (def from (get s :saved 0))
  (def msgs (s :messages))
  (for i from (length msgs)
    (log/append store (string "transcript/" (s :id)) (to-json-message (msgs i))))
  (put s :saved (length msgs))
  (- (length msgs) from))

(defn load-messages "A session's saved messages." [store id]
  (map from-json-message (log/read-stream store (string "transcript/" id))))

# ------------------------------------------------------------------
# Opening, running and reviving

(defn open
  ```Open a saved session (creating it when :create is set) under its lease:
  a fresh kernel, the transcript's messages, the stored skills loaded, and
  the kernel-reset notice when it had history. Options as agent/open-session,
  plus :dir (lease directory), :env, :script.```
  [store id opts]
  (def rec (or (record store id)
               (if (opts :create)
                 (create store :cwd (opts :cwd) :model (opts :model) :id id)
                 (errorf "no saved session %s" id))))
  (def lease (acquire-lease (opts :dir) id))
  (def scope (types/make-scope :cwd (rec :cwd) :env (get opts :env {}) :session-id id))
  (def s (agent/open-session
           (merge opts {:scope scope :model (rec :model)
                        :host-handler (fn [call payload]
                                        (def r (continual/handle store call payload))
                                        (if (= r :unhandled) (errorf "unknown host call %s" call) r))
                        :skills (map |($ :name) (continual/entries store "skill"))
                        :notes (map |($ :text) (array/concat (continual/entries store "memory")
                                                            (continual/entries store "prompt")))})))
  (put s :id id)
  (put s :lease lease)
  (put s :skill-loads (continual/load-skills store (s :kernel)))
  (def history (load-messages store id))
  (array/concat (s :messages) history)
  (put s :saved (length history))
  (unless (empty? history)
    (array/push (s :messages) {:role :user :text kernel-reset-notice}))
  s)

(defn turn
  "Run a user turn and save the transcript (also when the turn fails)."
  [store s text]
  (defer (save-new-messages store s)
    (agent/run-turn s text)))

(defn close "Close a session's kernel and release its lease." [s]
  (agent/close-session s)
  (release-lease (s :lease)))
