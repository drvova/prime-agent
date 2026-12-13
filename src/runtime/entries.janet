# The open sessions a runtime's commands reach. A reopened parent's live
# children are passive (pa-runtime's `open_passive`, runtime/open-session):
# seeded in its family with no session of their own until their first use,
# which a command on one is (a message, a read of its live state, a switch,
# a tree move, a `!` command): it opens the child's session first.

(defn live
  ```Session `id`'s open entry in runtime `rt`, its session opened first when
  it is a passive child (through the runtime's :open-passive); nil when it
  is neither open nor passive.```
  [rt id]
  (or (get-in rt [:sessions id])
      (when (get-in rt [:passive id]) ((rt :open-passive) id))))
