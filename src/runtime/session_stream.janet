# A session's live stream (`agent/<id>/stream`): every frame a daemon sends
# for a session goes out here, through the session's text coalescer
# (engine/wire `coalesce`) when it has one, so streamed updates are paced
# and merged and never overtake, nor are overtaken by, the frames around
# them; each frame is settled (engine/wire `settled`) as it is sent.

(import ./bus :as bus)
(import ../engine/wire :as wire)

(defn topic "A session's stream topic." [id] (string "agent/" id "/stream"))

(defn coalescer
  ```A coalescer for session `id`'s stream on `rt`'s bus: it publishes there
  and paces by the stream's subscribers (the slowest one's backlog, the
  frames they dropped).```
  [rt id]
  (def t (topic id))
  (wire/make-coalescer
    |(bus/publish (rt :bus) t (wire/settled $))
    :lag (fn []
           (def subs (filter |(bus/matches? ($ :pattern) t) (get-in rt [:bus :subs] [])))
           [(max 0 ;(map |(ev/count ($ :chan)) subs)) (+ 0 ;(map |($ :dropped) subs))])))

(defn publish
  ```Publish `data` on session `id`'s live stream; the bus numbers it by the
  session's own event sequence (an attach drops what its snapshot already
  holds). An update parked by the coalescer goes out at its trailing edge, from
  a timer fiber of its own.```
  [rt id data]
  (if-let [c (get-in rt [:sessions id :coalescer])]
    (when-let [due (wire/coalesce c data)]
      (unless (c :timer)
        (put c :timer
             (ev/go (fn []
                      (var wait due)
                      (while wait
                        (ev/sleep (/ wait 1000))
                        (set wait (wire/flush-due c)))
                      (put c :timer nil))
                    nil (ev/chan 1)))))
    (bus/publish (rt :bus) (topic id) (wire/settled data))))
