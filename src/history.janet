# The kernel's view of past sessions; the search itself runs on the host
# (session/search-history), which owns the store.

(use ./dsl)

(def-tool history-read
  ```Read past sessions: (history-read :session "id") gives its last messages
  (:limit, default 50); (history-read :search "text") finds the messages that
  mention it across every session.```
  {:effect :read}
  [&named session [:maybe :string] search [:maybe :string] limit [:maybe :integer]]
  ((ctx :host-call) "history.read" {:session session :search search :limit limit}))
