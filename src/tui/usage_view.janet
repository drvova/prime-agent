# The `/usage` page (pa-tui `usage_page.rs`, `usage_page/cards.rs`,
# `usage_page/format.rs`): per-provider subscription quotas with when each
# limit resets, over the local spend history. Opening it reads the daemon's
# `usage` (src/usage_report.janet: the quota cards and the spend history);
# `r` reads it again past the quota cache; Tab switches between the
# overview and the details view (each card's age, then the spend per model
# and per day over the last 30 days); Up/Down scroll; Esc closes. A reset
# reads with its local clock, `resets 14:30 (in 2h 13m)` (the weekday within
# the coming week, else the date), dropped first when the row is narrow.
#
#   Usage  checked 0s ago
#     Provider quotas
#     ● Anthropic · max
#       5-hour  ━━━━━━──────────  37% used  resets 14:30 (in 2h 13m)
#
#     Spend · local sessions
#       Today      $0.42  12.3k tokens  3 calls
#
# Under the cards, the daemon's live request pacing (src/ai/admission.janet
# `pacing`): each provider/model's requests in flight against what its
# controller allows, its ceiling, its rate and why it last changed.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./screens :as screens)

(kb/define "app.usage.refresh" ["r"] "Usage page: refresh provider quotas and spend")
(kb/define "app.usage.overview" ["tab"] "Usage page: switch between overview and details")

(def- minute-ms 60000)
(def- hour-ms 3600000)
(def- day-ms 86400000)
(def- row-indent "    ")
(def- chrome-indent "  ")
(def- separator " · ")
(def- min-bar 8)
(def- max-bar 24)
(def- max-label 18)
(def- max-table-label 28)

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

(def- weekdays ["Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat"])
(def- months ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"])

(defn local-when
  ```The local wall-clock time of a reset at `at` (epoch ms) seen at `now`
  (pa-tui `format.rs`): the clock alone on the same local day, the weekday
  within the coming week, else the weekday and date.```
  [now at]
  (def t (os/date (math/floor (/ at 1000)) true))
  (def n (os/date (math/floor (/ now 1000)) true))
  (def clock (string/format "%02d:%02d" (t :hours) (t :minutes)))
  (cond
    (= [(t :year) (t :month) (t :month-day)] [(n :year) (n :month) (n :month-day)]) clock
    (< (math/abs (- at now)) (* 6 day-ms)) (string (weekdays (t :week-day)) " " clock)
    (string (weekdays (t :week-day)) " " (inc (t :month-day)) " " (months (t :month)) " " clock)))

(defn reset-label
  ```A reset's label: `resets 14:30 (in 2h 13m)` ahead of it, `reset 14:30
  (5m ago)` once passed; without `clock`, `resets in 2h 13m`.```
  [now at &opt clock]
  (def span (countdown (math/abs (- at now))))
  (def when (and clock (local-when now at)))
  (cond
    (and (> at now) when) (string "resets " when " (in " span ")")
    (> at now) (string "resets in " span)
    when (string "reset " when " (" span " ago)")
    (string "reset " span " ago")))

(defn- pad [s n] (string s (string/repeat " " (max 0 (- n (width/str-width s))))))

(defn- note [w tone text] (width/truncate-line @[[row-indent nil] [text tone]] w))

(defn- card-rows
  # One quota card: the pressure dot, the name and its account and plan (in
  # the details view, how old the card is), then a row per window (label,
  # gauge, amount, reset), or the card's failure.
  [card w now columns details]
  (def state (card :state))
  (def windows (get state :windows []))
  (def tone (case (state :kind)
              "failed" :error
              (let [tones (map pressure-tone windows)]
                (cond (index-of :error tones) :error (index-of :warning tones) :warning :success))))
  (def meta (filter identity [(card :account) (card :plan) "from provider"
                               (when (and details (card :fetchedAtMs))
                                 (string "fetched " (countdown (- now (card :fetchedAtMs))) " ago"))]))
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
             ;(if-let [at (win :resets-at-ms)] [[(string "  " (reset-label now at (columns :clock))) :dim]] [])]
           w)))])

(def- pacing-reasons
  "Why the controller last changed a pacing row, as pa-tui words it."
  {"initial" "starting point" "restored" "restored" "headroom" "scaling up" "limit_reported" "provider limit"
   "throttled" "backed off (429)" "overloaded" "backed off (overloaded)" "latency_rise" "backed off (latency)"
   "decay" "re-probing"})

(defn- quota-rows [report w now details]
  (def cards (get report :providers []))
  (def out @[@[[chrome-indent nil] ["Provider quotas" :accent-bold]]])
  (when (empty? cards)
    (array/push out (note w :dim "No subscription sign-in reports quotas (/login adds one).")))
  (def windows (mapcat |(get-in $ [:state :windows] []) cards))
  (def label (min max-label (max 0 ;(map |(width/str-width ($ :label)) windows))))
  (def amount-width (max 0 ;(map |(width/str-width (amount $)) windows)))
  (defn reset-width [clock]
    (max 0 ;(map |(if-let [at ($ :resets-at-ms)] (+ 2 (width/str-width (reset-label now at clock))) 0) windows)))
  # The reset's clock drops first when the row is too narrow for it.
  (def clock (< (+ (length row-indent) label 1 amount-width (reset-width true) min-bar) w))
  (def base (+ (length row-indent) label 1 amount-width (reset-width clock)))
  (def columns {:label label :amount amount-width :clock clock
                :bar (when (< (+ base min-bar) w) (max min-bar (min max-bar (- w base 1))))})
  (eachp [i card] cards
    (when (> i 0) (array/push out @[]))
    (array/concat out (card-rows card w now columns details)))
  # The live request pacing: what the admission controller allows each
  # provider/model now, and why it last changed.
  (def pacing (get report :pacing []))
  (unless (empty? pacing)
    (array/push out @[])
    (array/push out @[[chrome-indent nil] ["Request pacing" :accent-bold]])
    (def labels (map |(string ($ :provider) "/" ($ :model)) pacing))
    (def label-width (min max-table-label (max 0 ;(map width/str-width labels))))
    (each [row label] (map tuple pacing labels)
      (def detail (filter identity [(string (row :inFlight) "/" (row :concurrency) " in flight")
                                    (when-let [c (row :concurrencyCeiling)] (string "ceiling " c))
                                    (string (row :ratePerMin) "/min")
                                    (get pacing-reasons (row :reason) (row :reason))]))
      (def shown (width/truncate label label-width))
      (array/push out (width/truncate-line @[[row-indent nil] [shown :text]
                                             [(string/repeat " " (+ 2 (- label-width (width/str-width shown)))) nil]
                                             [(string/join detail separator) :muted]]
                                           w))))
  out)

(defn- totals-tokens [t] (+ (t :inputTokens) (t :outputTokens) (t :cacheReadTokens) (t :cacheWriteTokens)))

(defn- spend-table
  # Rows of [label totals note] in the spend columns: the label, the cost,
  # the tokens, the calls and the note, each column as wide as its widest.
  [w rows]
  (def calls |(string $ " call" (if (= $ 1) "" "s")))
  (def label-width (min 40 (max 0 ;(map |(width/str-width ($ 0)) rows))))
  (def cost-width (max 0 ;(map |(length (money (get-in $ [1 :cost]))) rows)))
  (def token-width (max 0 ;(map |(length (tokens (totals-tokens ($ 1)))) rows)))
  (seq [[label t extra] :in rows]
    (width/truncate-line
      @[[row-indent nil] [(pad (width/clean label) label-width) :dim] ["  " nil]
        [(string (string/repeat " " (- cost-width (length (money (t :cost))))) (money (t :cost))) (if (zero? (t :requests)) :dim :text)]
        [(string "  " (string/repeat " " (- token-width (length (tokens (totals-tokens t))))) (tokens (totals-tokens t)) " tokens") :dim]
        [(string "  " (calls (t :requests))) :dim]
        ;(if (empty? extra) [] [[(string "  " extra) :dim]])]
      w)))

(def- mode-names {"pay_as_you_go" "billed" "plan" "plan, not billed" "flat_rate" "flat rate" "free" "free" "unknown" "unpriced"})

(screens/register "usage"
  (fn [app _]
    (def fetch (fn [refresh] (screens/call app "usage" (if refresh {:refresh true} {}) {:screen "usage"})))
    (fetch false)
    @{:loading true :data nil :error nil :checked nil :scroll 0 :details false :overview-scroll 0 :refreshes 0
      # The run's adoption event (`tui usage page closed`): counts and enums only.
      :on-close
      (fn usage-close [self app]
        (def d (self :data))
        (def cards (get-in d [:quotas :providers] []))
        (def failed (count |(= "failed" (get-in $ [:state :kind])) cards))
        (def split (get-in d [:spend :last30Days :billing] {}))
        (defn calls [& ks] (sum (map |(get-in split [$ :calls] 0) ks)))
        (screens/effect app :track "tui usage page closed"
                        {:provider_count (length cards)
                         :quotas (cond (nil? d) (if (self :error) "failed" "loading") (empty? cards) "empty"
                                       (= failed (length cards)) "failed" (pos? failed) "partial" "loaded")
                         :spend (cond (nil? d) (if (self :error) "failed" "loading")
                                      (zero? (get-in d [:spend :allTime :requests] 0)) "empty" "loaded")
                         :details_opened (truthy? (self :details-opened)) :refresh_count (self :refreshes)
                         :reset_chip_shown_count 0
                         :billed_call_count (calls :payAsYouGo :unclassified) :plan_call_count (calls :plan :flatRate)
                         :free_call_count (calls :free :unknown)}))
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
            (if (self :details)
              # The spend per model (the last 30 days, with its all-time
              # cost and its latest call's billing), then per day, newest first.
              (let [history (d :spend)
                    out @[;(quota-rows (d :quotas) w now true) @[]
                          @[[chrome-indent nil] ["Spend by model · last 30 days" :accent-bold]]]]
                (each row (width/wrap-line [[(string "Estimates: cached-token pricing varies; long-context and service tiers are not "
                                                     "modelled; plan percentages lag up to 5 minutes.") :dim]]
                                           (max 1 (- w (length row-indent))))
                  (array/push out @[[row-indent nil] ;row]))
                (array/concat out (spend-table w (seq [m :in (get history :models [])]
                                                   [(string (m :provider) "/" (m :model)) (m :last30Days)
                                                    (string/join (filter identity [(string "all time " (money (get-in m [:allTime :cost])))
                                                                                   (mode-names (m :mode))])
                                                                 separator)])))
                (array/push out @[] @[[chrome-indent nil] ["Daily spend · last 30 days" :accent-bold]])
                (array/concat out (spend-table w (seq [dd :in (reverse (get history :daily []))] [(dd :date) (dd :totals) ""]))))
              (let [history (d :spend)]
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
                @[;(quota-rows (d :quotas) w now false) @[] ;out]))
            @[(note w (if (self :error) :error :dim)
                    (if (self :error) (string "Usage unavailable (" (self :error) ").") "Loading provider quotas…"))]))
        (def room (max 1 (- h 3)))
        (put self :scroll (max 0 (min (self :scroll) (- (length body) room))))
        @[@[["Usage" :accent-bold] ;(if (self :details) [["  details" :accent]] []) [(string "  " (status 0)) (status 1)]]
          ;(array/slice body (self :scroll) (min (length body) (+ (self :scroll) room)))
          @[[(string "↑↓ scroll · r refresh · Tab " (if (self :details) "overview" "details") " · Esc close") :dim]]])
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
          (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)) :close
          (kb/bound? km "app.usage.refresh" k) (do (put self :loading true) (update self :refreshes inc) (fetch true))
          # The overview keeps its scroll while the details view is open.
          (kb/bound? km "app.usage.overview" k)
          (if (self :details)
            (do (put self :details false) (put self :scroll (self :overview-scroll)))
            (do (put self :details true) (put self :overview-scroll (self :scroll)) (put self :scroll 0)
              (put self :details-opened true)))
          (kb/bound? km "tui.select.up" k) (put self :scroll (max 0 (dec (self :scroll))))
          (kb/bound? km "tui.select.down" k) (put self :scroll (inc (self :scroll)))
          nil))}))
