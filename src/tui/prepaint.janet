# The last attach's tray values in the next launch's first frame (pa-tui
# `client_settings.rs` `PrepaintChrome`, pa-cli's `tui-prepaint.json`): each
# attach records the model, thinking level, service tier and context reading
# it confirmed in <agent dir>/tui-prepaint.json ({:modelId :modelProvider
# :thinkingSuffix :serviceTier :contextTokens :contextWindow}, written beside
# and renamed over, off the paint path, never synced: a cache, so a lost
# write draws the plain tray once). A launch that does not name its model
# reads it before its first frame, which then shows those values (the
# tray's model is dim until the attach replaces them); `tui first frames`
# reports whether it did (`prepainted`).

(import ../std/json :as json)

(def file-name "The record's name in the agent dir." "tui-prepaint.json")

(defn load
  "The recorded tray values in agent dir `dir`, or nil when none or unreadable."
  [dir]
  (def [ok r] (protect (json/decode (slurp (string dir "/" file-name)))))
  (when (and ok (dictionary? r) (string? (get r :modelId))) r))

(defn apply-to
  ```Show `cached` (a record) in status `st` before the attach: the model as
  the attach would set it, its level, and the context reading. True when
  something was shown.```
  [st cached]
  (when cached
    (put st :model (cached :modelId))
    (when-let [level (cached :thinkingSuffix)] (put st :effort level))
    (when-let [t (cached :contextTokens) w (cached :contextWindow)]
      (put st :context {:tokens t :window w}))
    (put st :predicted true)
    true))

(defn of-status
  "The record of what status `st` shows once attached (nil without a model)."
  [st]
  (when-let [m (st :model)]
    (table/to-struct
      @{:modelId m :modelProvider (st :provider) :thinkingSuffix (st :effort) :serviceTier (st :service-tier)
        :contextTokens (get-in st [:context :tokens]) :contextWindow (get-in st [:context :window])})))

(defn record
  ```Write `chrome` (an `of-status` record) to agent dir `dir` unless it is
  what is there (`previous`): beside, then renamed over; a failed write
  removes its partial file and is dropped. Run off the paint path.```
  [dir chrome previous]
  (unless (or (nil? chrome) (= chrome previous))
    (def path (string dir "/" file-name))
    (def partial (string path ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4)))))
    (def [ok _] (protect (spit partial (json/encode chrome)) (os/rename partial path)))
    (unless ok (protect (os/rm partial)))))
