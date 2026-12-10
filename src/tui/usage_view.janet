# The `/usage` page (pa-tui `usage_page.rs`, `usage_page/cards.rs`,
# `usage_page/format.rs`): per-provider subscription quotas with when each
# limit resets, over the local spend history. Opening it reads the daemon's
# `usage` (src/usage_report.janet: the quota cards and the spend history);
# `r` reads it again past the quota cache; Up/Down scroll; Esc closes.
#
#   Usage  checked 0s ago
#     Provider quotas
#     ● Anthropic · max
#       5-hour  ━━━━━━──────────  37% used  resets in 2h 13m
#
#     Spend · local sessions
#       Today      $0.42  12.3k tokens  3 calls
#
# The overview only: the Rust page's details view (per-model and daily
# tables), its local reset clock and the request pacing rows are not here.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./screens :as screens)

(kb/define "app.usage.refresh" ["r"] "Usage page: refresh provider quotas and spend")

(def- minute-ms 60000)
(def- hour-ms 3600000)
(def- day-ms 86400000)
(def- row-indent "    ")
(def- chrome-indent "  ")
(def- separator " · ")
(def- min-bar 8)
(def- max-bar 24)
(def- max-label 18)

(defn countdown
  ```A span of milliseconds as the page's countdown: `45s`, `13m`, `2h 13m`,
  `3d 4h`. Floors each unit, so the label only ever ticks down.```
  [span-ms]
  (def span (max 0 span-ms))
  (defn whole [unit] (math/floor (/ span unit)))
  (defn part [unit of] (math/floor (/ (% span of) unit)))
  (cond
    (< span minute-ms) (string (whole 1000) "s")
    (< span hour-ms) (string (whole minute-ms) "m")
    (< span day-ms) (let [m (part minute-ms hour-ms)] (if (zero? m) (string (whole hour-ms) "h") (string (whole hour-ms) "h " m "m")))
    (let [h (part hour-ms day-ms)] (if (zero? h) (string (whole day-ms) "d") (string (whole day-ms) "d " h "h")))))

(defn money
  "US dollars: `$0.42`, `$12.30`, `$1,234`; a nonzero amount under a cent reads `<$0.01`."
  [cost]
  (cond
    (and (> cost 0) (< cost 0.005)) "<$0.01"
    (< cost 1000) (string/format "$%.2f" cost)
    (let [whole (string/format "%.0f" (math/round cost))
          digits (map string/from-bytes whole)]
      (string "$" (string/join (seq [[i d] :pairs digits]
                                 (if (and (> i 0) (zero? (% (- (length whole) i) 3))) (string "," d) d)))))))

(defn tokens
  "A compact token count: `950`, `12.3k`, `4.5M`, `1.2B`."
  [n]
  (cond
    (< n 1000) (string n)
    (< n 1e6) (string/format "%.1fk" (/ n 1e3))
    (< n 1e9) (string/format "%.1fM" (/ n 1e6))
    (string/format "%.1fB" (/ n 1e9))))

(defn- provider-name [p]
  (get {"anthropic" "Anthropic" "openai-codex" "ChatGPT (Codex)" "github-copilot" "GitHub Copilot"
        "synthetic" "Synthetic" "prime-inference" "Prime Inference" "openai" "OpenAI" "google" "Google"
        "xai" "xAI"} p p))

(defn- used-fraction [w]
  (when (and (w :limit) (> (w :limit) 0)) (/ (w :used) (w :limit))))

(defn- pressure-tone [w]
  (def f (used-fraction w))
  (cond (nil? f) :success (>= f 1) :error (>= f 0.9) :warning :success))

(defn- amount
  # `37% used` (a percent window), `88 / 300 · 29%` (a counted one), `88 used` (no cap).
  [w]
  (def f (used-fraction w))
  (cond
    (= (string (w :unit)) "percent") (string/format "%.0f%% used" (w :used))
    f (string/format "%.0f / %.0f · %.0f%%" (w :used) (w :limit) (* 100 f))
    (string/format "%.0f used" (w :used))))

(defn- reset-label [now at]
  (if (> at now)
    (string "resets in " (countdown (- at now)))
    (string "reset " (countdown (- now at)) " ago")))

(defn- pad [s n] (string s (string/repeat " " (max 0 (- n (width/str-width s))))))

(defn- note [w tone text] (width/truncate-line @[[row-indent nil] [text tone]] w))

(defn- card-rows
  # One quota card: the pressure dot, the name and its account and plan, then
  # a row per window (label, gauge, amount, reset), or the card's failure.
  [card w now columns]
  (def state (card :state))
  (def windows (get state :windows []))
  (def tone (case (state :kind)
              "failed" :error
              (let [tones (map pressure-tone windows)]
                (cond (index-of :error tones) :error (index-of :warning tones) :warning :success))))
  (def meta (filter identity [(card :account) (card :plan) "from provider"]))
  @[(width/truncate-line @[[chrome-indent nil] ["● " tone] [(provider-name (card :provider)) :md-bold]
                           [(string separator (string/join meta separator)) :dim]] w)
    ;(cond
       (= (state :kind) "failed") [(note w :error (string (state :error)))]
       (empty? windows) [(note w :dim "no limits reported")]
       (seq [win :in windows]
         (def label (win :label))
         (def bar (columns :bar))
         (def filled (when bar (min bar (math/round (* bar (max 0 (min 1 (or (used-fraction win) 0))))))))
         (width/truncate-line
           @[[row-indent nil] [(pad label (columns :label)) :text] [" " nil]
             ;(if bar [[(string/repeat "━" filled) (pressure-tone win)] [(string/repeat "─" (- bar filled)) :dim] [" " nil]] [])
             [(pad (amount win) (columns :amount)) (pressure-tone win)]
             ;(if-let [at (win :resets-at-ms)] [[(string "  " (reset-label now at)) :dim]] [])]
           w)))])

(defn- quota-rows [report w now]
  (def cards (get report :providers []))
  (def out @[@[[chrome-indent nil] ["Provider quotas" :accent-bold]]])
  (when (empty? cards)
    (array/push out (note w :dim "No subscription sign-in reports quotas (/login adds one).")))
  (def windows (mapcat |(get-in $ [:state :windows] []) cards))
  (def label (min max-label (max 0 ;(map |(width/str-width ($ :label)) windows))))
  (def amount-width (max 0 ;(map |(width/str-width (amount $)) windows)))
  (def reset-width (max 0 ;(map |(if-let [at ($ :resets-at-ms)] (+ 2 (width/str-width (reset-label now at))) 0) windows)))
  (def base (+ (length row-indent) label 1 amount-width reset-width))
  (def columns {:label label :amount amount-width
                :bar (when (< (+ base min-bar) w) (max min-bar (min max-bar (- w base 1))))})
  (eachp [i card] cards
    (when (> i 0) (array/push out @[]))
    (array/concat out (card-rows card w now columns)))
  out)

(defn- spend-rows [history w]
  (def out @[@[[chrome-indent nil] ["Spend · local sessions" :accent-bold]]])
  (if (zero? (get-in history [:allTime :requests] 0))
    (array/push out (note w :dim "No billed model calls in local sessions yet."))
    (let [spans [["Today" :today] ["7 days" :last7Days] ["30 days" :last30Days] ["All time" :allTime]]
          total |(+ ($ :inputTokens) ($ :outputTokens) ($ :cacheReadTokens) ($ :cacheWriteTokens))
          calls |(string $ " call" (if (= $ 1) "" "s"))
          cost-width (max ;(map |(length (money (get-in history [($ 1) :cost]))) spans))
          token-width (max ;(map |(length (tokens (total (history ($ 1))))) spans))]
      (each [label k] spans
        (def t (history k))
        (def quiet (zero? (t :requests)))
        (array/push out (width/truncate-line
                          @[[row-indent nil] [(pad label 8) :dim] ["  " nil]
                            [(string (string/repeat " " (- cost-width (length (money (t :cost))))) (money (t :cost)))
                             (if quiet :dim :text)]
                            [(string "  " (string/repeat " " (- token-width (length (tokens (total t))))) (tokens (total t)) " tokens") :dim]
                            [(string "  " (calls (t :requests))) :dim]]
                          w)))))
  out)

(screens/register "usage"
  (fn [app _]
    (def fetch (fn [refresh] (screens/call app "usage" (if refresh {:refresh true} {}) {:screen "usage"})))
    (fetch false)
    @{:loading true :data nil :error nil :checked nil :scroll 0
      :render
      (fn usage-render [self app w h]
        (def now (math/floor (* 1000 (os/time))))
        (def status (cond
                      (and (self :loading) (self :data)) ["refreshing…" :dim]
                      (self :error) [(string "refresh failed: " (self :error)) :warning]
                      (self :checked) [(string "checked " (countdown (- now (self :checked))) " ago") :dim]
                      ["loading…" :dim]))
        (def body
          (if-let [d (self :data)]
            @[;(quota-rows (d :quotas) w now) @[] ;(spend-rows (d :spend) w)]
            @[(note w (if (self :error) :error :dim)
                    (if (self :error) (string "Usage unavailable (" (self :error) ").") "Loading provider quotas…"))]))
        (def room (max 1 (- h 3)))
        (put self :scroll (max 0 (min (self :scroll) (- (length body) room))))
        @[@[["Usage" :accent-bold] [(string "  " (status 0)) (status 1)]]
          ;(array/slice body (self :scroll) (min (length body) (+ (self :scroll) room)))
          @[["↑↓ scroll · r refresh · Esc close" :dim]]])
      :reply
      (fn usage-reply [self app tag ok r]
        (put self :loading false)
        (if ok
          (do (put self :data r) (put self :error nil) (put self :checked (math/floor (* 1000 (os/time)))))
          (put self :error (string r))))
      :key
      (fn usage-key [self app k]
        (def km (app :keymap))
        (cond
          (kb/bound? km "tui.select.cancel" k) :close
          (kb/bound? km "app.usage.refresh" k) (do (put self :loading true) (fetch true))
          (kb/bound? km "tui.select.up" k) (put self :scroll (max 0 (dec (self :scroll))))
          (kb/bound? km "tui.select.down" k) (put self :scroll (inc (self :scroll)))
          nil))}))
