# The last attach's tray in the next launch's first frame (pa-tui
# `PrepaintChrome`, pa-cli's tui-prepaint.json).
(use ./harness)
(import ../src/tui/prepaint :as prepaint)
(import ../src/tui/status :as status)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-prepaint-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(deftest an-attached-tray-is-recorded-and-shown-dim-before-the-next-attach
  (defer (do (protect (os/rm (string tmp "/" prepaint/file-name))) (os/rmdir tmp))
    (is= nil (prepaint/load tmp))
    (def attached @{:model "anthropic/claude-x" :effort "high" :context {:tokens 1200 :window 200000}})
    (def chrome (prepaint/of-status attached))
    (prepaint/record tmp chrome nil)
    (def cached (prepaint/load tmp))
    (is= {:modelId "anthropic/claude-x" :thinkingSuffix "high" :contextTokens 1200 :contextWindow 200000} cached)
    # The next launch's status before its attach shows it, the model dim.
    (def st @{})
    (is= true (prepaint/apply-to st cached))
    (is= ["anthropic/claude-x:high" :dim] (tuple/slice (last (status/tray st 120))))
    # Nothing recorded, or nothing changed, writes nothing.
    (is= nil (prepaint/apply-to @{} nil))
    (os/rm (string tmp "/" prepaint/file-name))
    (prepaint/record tmp chrome cached)
    (is= nil (os/stat (string tmp "/" prepaint/file-name)))))
