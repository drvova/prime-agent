# The context window (pa-tui `context_view.rs`): what fills the model's
# context and where compaction stands, opened by `/context` or its key
# (`app.context.open`). It paints at once from what the tray already holds
# (the tokens, the window, the model), and the one
# `session.context_breakdown` call fills in the categories, the message
# count, the auto-compaction threshold, the context edits, the prompt cache,
# the compaction history and the sub-agents when it lands.
#
#   Context  faux · 2.3k / 200k tokens (1%)
#   ████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░
#     System prompt      2.1k   93%
#     Prompts              12    1%
#     Replies              40    2%
#     Cell results         90    4%
#     Messages              4
#     Auto-compaction      on at 80%
#     Dropped results    1a2b3c4d
#     Notes              1a2b3c4d  the note
#   Prompt cache
#     read 300 · write 300 · fresh 120 · hit 42% (last 94%)
#   Compaction
#     1 so far · the last replaced 5.0k, 2m ago
#   Subagents
#     waiter               1.2k/200k 1%   $0.00  running
#   c compact now · r refresh · Esc close
#
# The cache hit rate is the share of the prompt read from the cache,
# read / (fresh + read + written) (pa-tui `cache_hit_percent`); at most
# eight sub-agent rows show, the rest counted (`/context all` lists every
# agent, pa-tui's EveryAgent scope).
# `c` compacts now (the /compact command's call; the chat reports it), `r`
# reads the breakdown again.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)
(import ./status :as status)

(def max-bar "The usage bar's widest run." 48)
(def agent-rows "The sub-agent rows shown before the rest are counted." 8)

(defn ago
  "A span of `ms` milliseconds as pa-tui's countdown floors it: 45s, 13m, 2h 13m, 5h, 3d 4h."
  [ms]
  (def s (math/floor (/ (max 0 ms) 1000)))
  (def [d h m] [(div s 86400) (% (div s 3600) 24) (% (div s 60) 60)])
  (cond
    (< s 60) (string s "s")
    (< s 3600) (string m "m")
    (< s 86400) (if (zero? m) (string h "h") (string h "h " m "m"))
    (if (zero? h) (string d "d") (string d "d " h "h"))))

(kb/define "app.context.open" ["alt+x"] "Open the context window")

(commands/define "context" {:usage "/context [all]" :doc "what fills the model's context, and compaction"
                            :to (fn [args _]
                                  (case (first args)
                                    nil {:screen "context" :arg {:source "command"}}
                                    "all" {:screen "context" :arg {:source "command" :every-agent true}}
                                    {:error "Usage: /context [all]"}))})

(defn render
  ```The view's lines at `w` columns: `b` is the breakdown (nil while it
  loads), `st` the tray's status ({:model :context {:tokens :window}}),
  `now-ms` the wall clock (for the last compaction's age); `every-agent`
  lists every sub-agent rather than the first `agent-rows`.```
  [b st w now-ms &opt every-agent]
  (def tokens (or (get b :tokens) (get-in st [:context :tokens])))
  (def window (or (get b :window) (get-in st [:context :window])))
  (def share (when (and tokens window (pos? window)) (/ tokens window)))
  (def out @[(width/truncate-line
               @[["Context" :accent-bold]
                 [(string "  " (or (get b :model) (st :model) "")) :dim]
                 ;(if tokens [[(string " · " (status/token-count tokens)
                                       (if window (string " / " (status/token-count window)) "") " tokens"
                                       (if share (string/format " (%d%%)" (math/round (* 100 share))) ""))
                               :text]] [])]
               w)])
  (when share
    (def bar (min max-bar (max 1 (- w 4))))
    (def filled (min bar (math/round (* bar share))))
    (array/push out @[["  " nil] [(string/repeat "█" filled) (if (> share 0.8) :warning :accent)]
                      [(string/repeat "░" (- bar filled)) :border]]))
  (if (nil? b)
    (array/push out @[["  reading the breakdown…" :dim]])
    (do
      (def c (b :categories))
      (def total (max 1 (+ (c :system) (c :user) (c :assistant) (c :results))))
      (defn row [label detail &opt extra]
        (width/truncate-line @[[(string "    " label (string/repeat " " (max 1 (- 18 (length label))))) :text]
                               [detail :accent] ;(if extra [[(string "  " extra) :dim]] [])]
                             w))
      (each [label k] [["System prompt" :system] ["Prompts" :user] ["Replies" :assistant] ["Cell results" :results]]
        (array/push out (row label (string/format "%6s" (status/token-count (c k)))
                             (string/format "%3d%%" (math/round (* 100 (/ (c k) total)))))))
      (array/push out (row "Messages" (string/format "%6d" (b :messages))))
      (array/push out (row "Auto-compaction" (if (b :autoCompact)
                                               (string/format "on at %d%%" (math/round (* 100 (or (b :compactThreshold) 0.8))))
                                               "off")))
      (def edits (b :edits))
      (if (not (edits :enabled))
        (array/push out (row "Context edits" "off"))
        (do
          (unless (empty? (edits :dropped))
            (array/push out (row "Dropped results" (string/join (edits :dropped) " "))))
          (eachp [h note] (edits :notes)
            (array/push out (row "Note" (string h) (width/clean note))))))
      (defn note [text role] (array/push out (width/truncate-line @[["    " nil] [text role]] w)))
      (when-let [cache (b :cache)]
        (array/push out @[["  Prompt cache" :md-bold]])
        (defn hit [c] (let [total (+ (c :input) (c :cacheRead) (c :cacheWrite))]
                        (when (pos? total) (math/round (* 100 (/ (c :cacheRead) total))))))
        (if-let [h (hit cache)]
          (note (string "read " (status/token-count (cache :cacheRead)) " · write " (status/token-count (cache :cacheWrite))
                        " · fresh " (status/token-count (cache :input)) " · hit " h "%"
                        (if-let [l (and (cache :lastRequest) (hit (cache :lastRequest)))] (string " (last " l "%)") ""))
                :text)
          (note "No prompt tokens billed yet." :dim)))
      (when-let [c (b :compaction)]
        (array/push out @[["  Compaction" :md-bold]])
        (if-let [l (and (pos? (c :count)) (c :last))]
          (note (string (c :count) " so far · the last replaced " (status/token-count (l :tokensBefore))
                        (if (l :atMs) (string ", " (ago (- now-ms (l :atMs))) " ago") ""))
                :text)
          (note "No compactions yet." :dim)))
      (def agents (get b :agents []))
      (unless (empty? agents)
        (array/push out @[["  Subagents" :md-bold]])
        (each a (if every-agent agents (take agent-rows agents))
          (def tokens (a :contextTokens))
          (def win (a :contextWindow))
          (array/push out (row (string (string/repeat "  " (dec (a :depth))) (width/clean (a :label)))
                               (cond
                                 (and tokens win (pos? win))
                                 (string (status/token-count tokens) "/" (status/token-count win)
                                         (string/format " %d%%" (math/round (* 100 (/ tokens win)))))
                                 tokens (status/token-count tokens)
                                 "—")
                               (string/format "$%.2f  %s" (a :cost) (a :status)))))
        (when (and (not every-agent) (> (length agents) agent-rows))
          (note (string (- (length agents) agent-rows) " more · /context all lists every agent") :dim)))))
  (array/push out @[["c compact now · r refresh · Esc close" :dim]])
  out)

(screens/register "context"
  # `opened` is {:source "command"|"shortcut"|"click" :every-agent bool}; the
  # shortcut opens it with none.
  (fn [app opened]
    (screens/call app "session.context_breakdown" {} {:screen "context"})
    @{:breakdown nil :every-agent (get opened :every-agent false)
      # The run's adoption event (pa-tui `ContextViewSummary`): counts and enums only.
      :on-close (fn context-close [self app]
                  (def b (self :breakdown))
                  (screens/effect app :track "tui context window closed"
                                  {:source (get opened :source "shortcut")
                                   :breakdown (cond (get b :categories) "loaded" b "unavailable"
                                                    (self :error) "failed" "loading")
                                   :category_count (if (get b :categories) 4 0)
                                   :subagent_count (length (get b :agents []))}))
      :render (fn context-render [self app w h]
                (def out (if-let [e (self :error)]
                           @[@[["Context" :accent-bold]] @[[(string "✖ " e) :error]] @[["r refresh · Esc close" :dim]]]
                           (render (self :breakdown) (app :status) w (* 1000 (os/time)) (self :every-agent))))
                (if (> (length out) h) (array/slice out 0 h) out))
      :reply (fn context-reply [self app tag ok r]
               (if ok (put self :breakdown r) (put self :error (string r))))
      :key (fn context-key [self app k]
             (cond
               (or (kb/bound? (app :keymap) "tui.select.cancel" k) (kb/bound? (app :keymap) "app.modal.back" k)) :close
               (= k "c") (do (screens/call app "session.compact" {} {:command "compact"}) :close)
               (= k "r") (do (put self :breakdown nil) (put self :error nil)
                           (screens/call app "session.context_breakdown" {} {:screen "context"}))
               nil))}))
