# The chrome (pa-tui `chrome.rs`): the top bar (the chat's name centered,
# its spend beside it) and the tray under the editor (the context gauge, the
# context label, the thinking glyph and `model:effort`). The tray gives up
# segments whole as the width drops: the gauge first, then the label's
# tokens (the percent stays), the effort, the model, the percent last.
#
# Status is {:name :cost :model :effort :context {:tokens :window
# :estimated} :hint}: what the attach snapshot and the stream's events said.

(import ./width :as width)

(defn token-count
  "A token count as the tray shows it: 950, 1.2k, 45k, 1.5M, 12M."
  [n]
  (cond (< n 1000) (string n)
        (< n 10000) (string/format "%.1fk" (/ n 1000))
        (< n 1000000) (string/format "%dk" (math/round (/ n 1000)))
        (< n 10000000) (string/format "%.1fM" (/ n 1000000))
        (string/format "%dM" (math/round (/ n 1000000)))))

(defn display-name
  "The chat's name for an unnamed session: its directory's last segment."
  [cwd]
  (def parts (filter |(not (empty? $)) (string/split "/" (or cwd ""))))
  (if (empty? parts) (or cwd "") (last parts)))

(defn top-bar
  "The top bar at `w`: the name centered, `$x.xx` after it; a long name ends in …."
  [st w]
  (def name (string/trim (width/clean (or (st :name) ""))))
  (if (empty? name) @[]
    (let [tail (if-let [c (st :cost)] (string "  $" (string/format "%.2f" c)) "")
          tw (width/str-width tail)
          name (width/truncate name (max 1 (- w tw)))
          nw (width/str-width name)
          start (min (div (max 0 (- w nw)) 2) (max 0 (- w nw tw)))]
      (width/truncate-line @[[(string/repeat " " start) nil] [name :text] [tail :dim]] w))))

(def- effort-glyphs
  {"off" ["○" :thinking-off] "minimal" ["◔" :thinking-low] "low" ["◑" :thinking-low]
   "medium" ["◕" :thinking-medium] "high" ["●" :thinking-high] "xhigh" ["◉" :thinking-xhigh]
   "max" ["◉" :thinking-xhigh]})

(defn- percent [ctx]
  (if (pos? (get ctx :window 0)) (* 100 (/ (ctx :tokens) (ctx :window))) 0))

(defn- right-lane
  "The tray's right lane at shrink step `step` (0 full .. 4 nothing)."
  [st step]
  (def out @[])
  (def sep [" · " :dim])
  (when-let [ctx (st :context)]
    (when (< step 4)
      (def window (token-count (get ctx :window 0)))
      (def mark (if (ctx :estimated) "~" ""))
      (if (pos? (get ctx :tokens 0))
        (do
          (array/push out [(if (< step 1) (string mark (token-count (ctx :tokens)) "/" window " ") mark) :dim])
          (array/push out (if (> (ctx :tokens) (ctx :window)) [">100%" :warning]
                            [(string/format "%.0f%%" (percent ctx)) :dim])))
        (array/push out [(if (< step 1) (string "?/" window) "?") :dim]))))
  (when-let [model (st :model)]
    (when (< step 3)
      (unless (empty? out) (array/push out sep))
      (def effort (when (< step 2) (st :effort)))
      (when-let [[glyph role] (effort-glyphs effort)]
        (array/push out [(string glyph " ") role]))
      (array/push out [(if effort (string model ":" effort) model) :dim])))
  out)

(defn tray
  ```The tray at `w`: the hint (left), the context gauge between, the right
  lane. The gauge is ━ for the used share and ─ for the rest, amber from 70%
  and red from 90%, drawn only where at least six cells are free.```
  [st w]
  (def left (if-let [h (st :hint)] @[[h :muted]] @[]))
  (def lw (width/line-width left))
  (var step 0)
  (var right (right-lane st 0))
  (while (and (< step 4) (> (+ lw (width/line-width right) 1) w))
    (++ step)
    (set right (right-lane st step)))
  (def rw (width/line-width right))
  (def gap (max 0 (- w lw rw)))
  (def ctx (st :context))
  (def middle
    (if (and ctx (>= gap 6) (pos? (get ctx :tokens 0)))
      (let [cells (- gap 2)
            p (percent ctx)
            used (min cells (math/round (/ (* cells p) 100)))
            tone (cond (>= p 90) :error (>= p 70) :warning :accent)]
        @[[" " nil] [(string/repeat "━" used) tone] [(string/repeat "─" (- cells used)) :border] [" " nil]])
      @[[(string/repeat " " gap) nil]]))
  (width/truncate-line @[;left ;middle ;right] w ""))
