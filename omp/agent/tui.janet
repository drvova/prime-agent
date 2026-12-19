# Full-screen terminal projection of the daemon protocol (`omp tui`).
# Behaviour is pure functions over one state table, so it is testable without a terminal:
#   (tui-keys pending bytes) -> [keys rest]   terminal input decoded to keys
#   (tui-key state key) -> action?            editing, history, picker; I/O is left to the loop
#   (tui-message state message)               applies one daemon protocol message
#                                             (agent/daemon.janet event-message)
#   (tui-history state message)               the earlier transcript (daemon "history")
#   (tui-answer state text) -> request?       the typed answer to the open question
#   (tui-render state) -> {:lines [[style text]...] :cursor [row col]}
#   (tui-frame render) -> bytes for the terminal
#   (tui-completions state) -> rows             the slash menu (the daemon's command registry
#                                             and the session's file commands and skills)
#   (tui-theme name dir) (tui-theme-styles theme depth) (tui-set-styles styles)  OMP themes
# Commands are the daemon's (agent/daemon.janet registry): their pickers, state and actions
# arrive as "command" and "state" messages; picks go back as quiet prompts.
# The terminal itself is native (native/terminal, -size, -read). Model output never
# reaches the terminal raw: tui-sanitize escapes every control character first.

(def- default-styles
  {:user "\e[1m" :thinking "\e[2;3m" :tool "\e[36m" :failed "\e[31m" :question "\e[1;33m"
   :info "\e[2m" :error "\e[31m" :status "\e[7m" :selected "\e[7m"
   :heading "\e[1m" :heading1 "\e[1;4m" :bold "\e[1m" :italic "\e[3m" :code "\e[32m"
   :code-block "\e[32m" :fence "\e[2m" :tool-body "\e[2m" :menu "\e[2m"})

# The styles in use: the defaults, or an OMP theme's (tui-set-styles).
(def- styles (merge default-styles @{}))

# --- Themes: OMP's theme JSON (packages/tui/src/theme, docs/theme.md) ---
#
# A theme's color tokens (hex "#rrggbb", a 256-color index, a vars reference, or "" for the
# terminal default) become this client's styles: SGR prefixes computed once, so a frame is
# still one buffer written once. Built in: OMP's "dark" and "light" (oh-my-pi
# packages/tui/src/theme/data, MIT, Copyright (c) 2025 Mario Zechner, 2025-2026 Can Bölük,
# 2026 Stencil Labs, Inc.; name, vars and colors kept). Others are read from the agent
# dir's themes/<name>.json. The slot (settings theme.dark / theme.light) follows the
# terminal's background as COLORFGBG reports it, else dark, as OMP's auto mode does.

(def- bundled-themes
  {"dark"
   `{"name":"dark","vars":{"cyan":"#4ca1ff","blue":"#30a6d3","green":"#89d281","red":"#ff5c61","yellow":"#e1d22a","gray":"#a2a8b4","dimGray":"#8f97a5","darkGray":"#3d424a","accent":"#febc38","selectedBg":"#292d36","userMsgBg":"#221d1a","toolPendingBg":"#1d2129","toolSuccessBg":"#161a1f","toolErrorBg":"#291d1d","customMsgBg":"#2a2530"},"colors":{"accent":"accent","border":"blue","borderAccent":"cyan","borderMuted":"darkGray","success":"green","error":"red","warning":"yellow","muted":"gray","dim":"dimGray","text":"","thinkingText":"gray","selectedBg":"selectedBg","userMessageBg":"userMsgBg","userMessageText":"","customMessageBg":"customMsgBg","customMessageText":"","customMessageLabel":"#b281d6","toolPendingBg":"toolPendingBg","toolSuccessBg":"toolSuccessBg","toolErrorBg":"toolErrorBg","toolTitle":"","toolOutput":"gray","mdHeading":"#febc38","mdLink":"cyan","mdLinkUrl":"dimGray","mdCode":"#e0b7ff","mdCodeBlock":"#98dbff","mdCodeBlockBorder":"gray","mdQuote":"gray","mdQuoteBorder":"darkGray","mdHr":"darkGray","mdListBullet":"accent","toolDiffAdded":"green","toolDiffRemoved":"red","toolDiffContext":"gray","link":"cyan","syntaxComment":"#71a05c","syntaxKeyword":"#569CD6","syntaxFunction":"#e1dc8d","syntaxVariable":"#98dbff","syntaxString":"#e5946f","syntaxNumber":"#a7d48e","syntaxType":"#4EC9B0","syntaxOperator":"#D4D4D4","syntaxPunctuation":"#D4D4D4","thinkingOff":"dimGray","thinkingMinimal":"#98a0ae","thinkingLow":"blue","thinkingMedium":"cyan","thinkingHigh":"#b281d6","thinkingXhigh":"#e0b7ff","bashMode":"cyan","statusLineBg":"#121212","statusLineSep":244,"statusLineModel":"#d787af","statusLinePath":"#00afaf","statusLineGitClean":"#5faf5f","statusLineGitDirty":"#d7af5f","statusLineContext":"#9896da","statusLineSpend":"#49b8b8","statusLineStaged":70,"statusLineDirty":178,"statusLineUntracked":39,"statusLineOutput":205,"statusLineCost":205,"statusLineSubagents":"accent","pythonMode":"yellow","btwMode":"accent"}}`
   "light"
   `{"name":"light","vars":{"teal":"#436868","blue":"#49719a","green":"#497549","red":"#a24e4e","yellow":"#8e6716","mediumGray":"#676767","dimGray":"#6d6d6d","lightGray":"#b0b0b0","selectedBg":"#f0f0ff","userMsgBg":"#f1f1f1","toolPendingBg":"#f0f0f8","toolSuccessBg":"#ebf3eb","toolErrorBg":"#f7efef","customMsgBg":"#f5effe"},"colors":{"accent":"teal","border":"blue","borderAccent":"teal","borderMuted":"lightGray","success":"green","error":"red","warning":"yellow","muted":"mediumGray","dim":"dimGray","text":"","thinkingText":"mediumGray","selectedBg":"selectedBg","userMessageBg":"userMsgBg","userMessageText":"","customMessageBg":"customMsgBg","customMessageText":"","customMessageLabel":"#7952bd","toolPendingBg":"toolPendingBg","toolSuccessBg":"toolSuccessBg","toolErrorBg":"toolErrorBg","toolTitle":"","toolOutput":"mediumGray","mdHeading":"yellow","mdLink":"blue","mdLinkUrl":"dimGray","mdCode":"teal","mdCodeBlock":"green","mdCodeBlockBorder":"mediumGray","mdQuote":"mediumGray","mdQuoteBorder":"mediumGray","mdHr":"mediumGray","mdListBullet":"green","toolDiffAdded":"green","toolDiffRemoved":"red","toolDiffContext":"mediumGray","syntaxComment":"#008000","syntaxKeyword":"#0000FF","syntaxFunction":"#795E26","syntaxVariable":"#001080","syntaxString":"#A31515","syntaxNumber":"#007e52","syntaxType":"#1b7791","syntaxOperator":"#000000","syntaxPunctuation":"#000000","thinkingOff":"dimGray","thinkingMinimal":"#6d6d6d","thinkingLow":"blue","thinkingMedium":"teal","thinkingHigh":"#875f87","thinkingXhigh":"#8b008b","bashMode":"green","statusLineBg":"userMsgBg","statusLineSep":"#808080","statusLineModel":"#815981","statusLinePath":"#005f87","statusLineGitClean":"#005f00","statusLineGitDirty":"#9c5400","statusLineContext":"#5f5f87","statusLineSpend":"#005f5f","statusLineStaged":"#007800","statusLineDirty":"#816300","statusLineUntracked":"#006f91","statusLineOutput":"#974998","statusLineCost":"#974998","statusLineSubagents":"teal","pythonMode":"yellow","btwMode":"teal"}}`})

(def- required-tokens
  [:accent :border :borderAccent :borderMuted :success :error :warning :muted :dim :text :thinkingText
   :selectedBg :userMessageBg :customMessageBg :toolPendingBg :toolSuccessBg :toolErrorBg :statusLineBg
   :userMessageText :customMessageText :customMessageLabel :toolTitle :toolOutput
   :mdHeading :mdLink :mdLinkUrl :mdCode :mdCodeBlock :mdCodeBlockBorder :mdQuote :mdQuoteBorder :mdHr :mdListBullet
   :thinkingOff :thinkingMinimal :thinkingLow :thinkingMedium :thinkingHigh :thinkingXhigh
   :statusLineSep :statusLineModel :statusLinePath :statusLineContext :statusLineCost])

# The theme named name as data (bundled, else <dir>/<name>.json), checked: its tokens
# resolved through vars to hex strings, numbers or "". Errors name what is wrong.
(defn tui-theme [name &opt dir]
  (def text (or (bundled-themes name)
                (let [path (and dir (string dir "/" name ".json"))]
                  (if (and path (os/stat path)) (slurp path) (errorf "Theme not found: %s" name)))))
  (def theme (json-decode text))
  (assert (dictionary? theme) "a theme is a JSON object")
  (def colors (theme :colors))
  (assert (dictionary? colors) "a theme needs colors")
  (def missing (filter |(nil? (colors $)) required-tokens))
  (unless (empty? missing) (errorf "theme %s is missing colors: %s" name (string/join (map string missing) ", ")))
  (def vars (or (theme :vars) {}))
  (defn resolve [v seen]
    (cond
      (number? v) v
      (not (string? v)) (errorf "theme %s: a color must be a string or a number" name)
      (or (empty? v) (string/has-prefix? "#" v)) v
      (seen v) (errorf "theme %s: circular variable %s" name v)
      (nil? (vars (keyword v))) (errorf "theme %s: unknown variable %s" name v)
      (resolve (vars (keyword v)) (merge seen {v true}))))
  {:name (or (theme :name) name) :colors (tabseq [[k v] :pairs colors] k (resolve v {}))})

(defn- hex-rgb [h]
  (when (peg/match '(* "#" (repeat 6 (+ (range "09") (range "af") (range "AF"))) -1) h)
    (map |(scan-number (string/slice h $ (+ $ 2)) 16) [1 3 5])))

# The nearest xterm-256 color: the 6x6x6 cube or the gray ramp.
(defn- rgb-256 [[r g b]]
  (def levels [0 95 135 175 215 255])
  (defn nearest [x] (var best 0) (for i 0 6 (when (< (math/abs (- x (levels i))) (math/abs (- x (levels best)))) (set best i))) best)
  (def [ri gi bi] (map nearest [r g b]))
  (def cube [(levels ri) (levels gi) (levels bi)])
  (def gray-i (max 0 (min 23 (math/round (/ (- (/ (+ r g b) 3) 8) 10)))))
  (def gray (+ 8 (* 10 gray-i)))
  (defn dist [[x y z]] (+ (* (- x r) (- x r)) (* (- y g) (- y g)) (* (- z b) (- z b))))
  (if (< (dist [gray gray gray]) (dist cube)) (+ 232 gray-i) (+ 16 (* 36 ri) (* 6 gi) bi)))

# The SGR parameters of a color for the foreground (38) or background (48); nil for "".
(defn- color-sgr [v layer depth]
  (cond
    (number? v) (string layer ";5;" v)
    (empty? v) nil
    (let [rgb (hex-rgb v)]
      (cond (nil? rgb) nil
            (= depth :truecolor) (string layer ";2;" (string/join (map string rgb) ";"))
            (string layer ";5;" (rgb-256 rgb))))))

# Styles (SGR prefixes) of a theme (tui-theme) at a color depth (:truecolor or :256).
(defn tui-theme-styles [theme &opt depth]
  (def depth (or depth :256))
  (def c (theme :colors))
  (defn style [attrs &opt fg bg]
    (def parts (filter truthy? [;attrs (when fg (color-sgr (c fg) 38 depth)) (when bg (color-sgr (c bg) 48 depth))]))
    (if (empty? parts) "" (string "\e[" (string/join parts ";") "m")))
  (def tool (if (empty? (string (c :toolTitle))) :borderAccent :toolTitle))
  (def status-bg (color-sgr (c :statusLineBg) 48 depth))
  (defn on-status [fg] (string (style [] fg :statusLineBg)))
  @{:user (style ["1"] :userMessageText) :thinking (style ["3"] :thinkingText) :tool (style [] tool)
    :failed (style [] :error) :question (style ["1"] :warning) :info (style [] :dim) :error (style [] :error)
    :status (if status-bg (style [] :text :statusLineBg) "\e[7m") :selected (style ["1"] :accent :selectedBg)
    :heading (style ["1"] :mdHeading) :heading1 (style ["1" "4"] :mdHeading) :bold "\e[1m" :italic "\e[3m"
    :code (style [] :mdCode) :code-block (style [] :mdCodeBlock) :fence (style [] :mdCodeBlockBorder)
    :tool-body (style [] :toolOutput) :menu (style [] :muted)
    :status-sep (on-status :statusLineSep) :status-model (on-status :statusLineModel)
    :status-context (on-status :statusLineContext) :status-cost (on-status :statusLineCost)
    :status-path (on-status :statusLinePath)
    :thinking-off (on-status :thinkingOff) :thinking-minimal (on-status :thinkingMinimal)
    :thinking-low (on-status :thinkingLow) :thinking-medium (on-status :thinkingMedium)
    :thinking-high (on-status :thinkingHigh) :thinking-xhigh (on-status :thinkingXhigh)
    :thinking-max (on-status (if (c :thinkingMax) :thinkingMax :thinkingXhigh))})

# Uses styles (tui-theme-styles) from now on; nil restores the defaults.
# Rendered lines are cached per entry with the styles' version, so a theme switched while
# running (/theme) restyles what is already on screen.
(var- styles-version 0)
(defn tui-set-styles [new-styles]
  (++ styles-version)
  (table/clear styles)
  (merge-into styles default-styles (or new-styles {})))

# OMP's theme settings (agent/contracts.janet settings-section): the launch reads them.
(def tui-settings
  (settings-section :tui "theme"
    [["theme.dark" :string "dark" "The theme on a dark terminal background"]
     ["theme.light" :string "light" "The theme on a light terminal background"]]))

# The theme for options {:dark name :light name :dir themes-dir} (tui-settings): [theme
# warning?]. A theme that does not load falls back to dark, with the
# reason as the warning, as OMP does.
(defn tui-pick-theme [options &named colorfgbg]
  (def bg (when-let [v (or colorfgbg (os/getenv "COLORFGBG"))] (scan-number (or (last (string/split ";" v)) ""))))
  (def light (and bg (or (= bg 7) (<= 9 bg 15))))
  (def name (or (if light (options :light) (options :dark)) (if light "light" "dark")))
  (try [(tui-theme name (options :dir)) nil]
    ([err] [(tui-theme "dark") (string "theme " name " not used: " err "; using dark")])))

# --- Text: UTF-8, sanitizing, width, wrapping ---

(defn- char-width [cp]
  (cond
    (or (<= 0x300 cp 0x36f) (<= 0x200b cp 0x200f) (<= 0xfe00 cp 0xfe0f)) 0
    (or (<= 0x1100 cp 0x115f) (<= 0x2e80 cp 0xa4cf) (<= 0xac00 cp 0xd7a3) (<= 0xf900 cp 0xfaff)
        (<= 0xfe30 cp 0xfe4f) (<= 0xff00 cp 0xff60) (<= 0xffe0 cp 0xffe6) (<= 0x1f300 cp 0x1f64f)
        (<= 0x1f900 cp 0x1f9ff) (<= 0x20000 cp 0x3fffd)) 2
    1))

# [text width byte-offset] per character of sanitized (valid UTF-8) text.
(defn- glyphs [s]
  (def out @[])
  (var i 0)
  (while (< i (length s))
    (def [cp n] (or (utf8-at s i) [0xfffd 1]))
    (array/push out [(string/slice s i (+ i n)) (char-width cp) i])
    (+= i n))
  out)

(defn tui-width [s] (sum (map |($ 1) (glyphs s))))

(defn- join-glyphs [gs from to] (string/join (map first (array/slice gs from to))))

# [from to] glyph ranges of one line's rows of at most width columns: words wrap at
# spaces (the space at a break is dropped), longer words are cut.
(defn- wrap-ranges [gs width]
  (def out @[])
  (var start 0)
  (var more true)
  (while more
    (var w 0)
    (var end start)
    (var space nil)
    (while (and (< end (length gs)) (<= (+ w ((gs end) 1)) width))
      (when (= " " ((gs end) 0)) (set space end))
      (+= w ((gs end) 1))
      (++ end))
    (if (= end (length gs))
      (do (array/push out [start end]) (set more false))
      (let [cut (cond (= " " ((gs end) 0)) end
                      (and space (> space start)) space
                      (= end start) (+ start 1)
                      end)]
        (array/push out [start cut])
        (set start (if (and (< cut (length gs)) (= " " ((gs cut) 0))) (+ cut 1) cut)))))
  out)

# Lines of at most width columns: words wrap at spaces, longer words are cut.
(defn tui-wrap [text width]
  (def out @[])
  (each line (string/split "\n" text)
    (def gs (glyphs line))
    (each [from to] (wrap-ranges gs width) (array/push out (join-glyphs gs from to))))
  out)

# The text cut to width columns, marked with an ellipsis when shortened.
(defn tui-truncate [text width]
  (if (<= (tui-width text) width)
    text
    (let [gs (glyphs text)]
      (var w 0)
      (var end 0)
      (while (<= (+ w ((gs end) 1)) (- width 1)) (+= w ((gs end) 1)) (++ end))
      (string (join-glyphs gs 0 end) "…"))))

# The keys this client reads (tui-keys, tui-key), as /hotkeys lists them.
(def tui-hotkeys
  [["Enter" "send (an empty line answers an open question)"] ["Ctrl-J" "new line"]
   ["Up / Down" "move between lines, recall earlier prompts"] ["Tab" "complete a /command"]
   ["Esc" "close the menu or picker, decline a question"] ["Shift+Tab" "cycle the thinking level"]
   ["Alt+M" "pick a model"] ["Ctrl-O" "sessions"] ["Ctrl-T" "expand or fold tool results"]
   ["PgUp / PgDn" "scroll the transcript"] ["Ctrl-A / Ctrl-E" "start / end of the line"]
   ["Ctrl-B / Ctrl-F" "left / right"] ["Ctrl-K / Ctrl-U" "delete to the end / start of the line"]
   ["Ctrl-W" "delete the word before the cursor"]
   ["Ctrl-C" "cancel a turn; clear the input; exit on an empty line"] ["Ctrl-D" "exit on an empty line"]])

# The terminal's clipboard (OSC 52) set to text.
(defn tui-osc52 [text] (string "\e]52;c;" (omp-base64 text) "\a"))

# The themes /theme offers: the bundled ones and dir's <name>.json.
(defn tui-theme-names [&opt dir]
  (def files (or (and dir (try (os/dir dir) ([_] nil))) []))
  (sorted (distinct [;(keys bundled-themes)
                     ;(seq [f :in files :when (string/has-suffix? ".json" f)] (string/slice f 0 -6))])))

# --- State ---

(defn tui-state [options]
  # options: {:session :provider :model :thinking? :omp?}; size is [columns rows]
  # :commands and :inputs are the daemon's command registry and prompt inputs (completion);
  # :thinking :levels :context-tokens :context-window :cost :title follow its "state";
  # :actions are command actions the loop carries out (exit, switch, reload).
  @{:session (options :session) :provider (options :provider) :model (options :model)
    :thinking (options :thinking) :omp (options :omp) :levels @[]
    :size [80 24] :entries @[] :transcripts @{} :input "" :cursor 0
    :history @[] :history-at nil :draft "" :scroll 0 :mode :idle :picker nil
    :commands @[] :inputs @[] :menu-index 0 :menu-off nil :actions @[] :cost 0
    :usage @{:input 0 :output 0 :cache-read 0 :cache-write 0} :last-status nil})

(defn tui-add [state kind text &opt fields]
  (def entry (merge @{:kind kind :text (buffer text)} (or fields {})))
  (array/push (state :entries) entry)
  entry)

(defn- append-delta [state kind delta]
  (def last-entry (last (state :entries)))
  (if (and last-entry (= kind (last-entry :kind)))
    (buffer/push (last-entry :text) delta)
    (tui-add state kind delta)))

(defn- tool-summary [text]
  (def lines (filter |(not (empty? (string/trim $))) (string/split "\n" (or text ""))))
  (def head (string/trim (or (first lines) "")))
  (if (> (length lines) 1) (string head "  (+" (- (length lines) 1) " lines)") head))

# A tool's full result as its expanded card shows it (bounded).
(def- max-tool-text (* 64 1024))
(defn- tool-full [text]
  (def text (or text ""))
  (if (<= (length text) max-tool-text) text (string (string/slice text 0 max-tool-text) "\n…")))

# The earlier transcript of a reopened or attached session (agent/daemon.janet "history"),
# placed before what this client shows of it.
(defn tui-history [state message]
  (def rows (or (message :entries) []))
  (unless (empty? rows)
    (def before @[])
    (each row rows
      (array/push before
        (case (row :kind)
          "user" @{:kind :user :text (buffer (row :text))}
          "tool" @{:kind :tool :name (row :name) :state (if (row :error) :failed :ok)
                   :text (buffer (tool-summary (row :text))) :full (tool-full (row :text))}
          @{:kind :text :text (buffer (row :text))})))
    (def total (or (message :total) (length rows)))
    (array/insert before 0 @{:kind :info :text (buffer (if (> total (length rows))
                                                         (string "[earlier history: the last " (length rows) " of " total " entries]")
                                                         "[earlier history]"))})
    (array/push before @{:kind :info :text (buffer "[end of earlier history]")})
    (array/insert (state :entries) 0 ;before))
  state)

# The open ask's question (agent/daemon.janet "question" with :items), shown in turn.
(defn- show-ask-item [state]
  (def q (state :question))
  (def m (q :message))
  (def item ((m :items) (q :at)))
  (tui-add state :question (string (ask-item-text m (q :at)) "\nAnswer: " (ask-item-hint item) "; Esc declines.")))

# The answer typed for the open question: nil while an ask's form has more questions (or
# the line did not fit; the error is shown), else the answer request to send.
(defn tui-answer [state text]
  (def q (state :question))
  (def m (q :message))
  (if (and (= "ask" (q :kind)) (m :items))
    (match (ask-item-line m (q :at) text)
      [:error why] (do (tui-add state :error why) nil)
      [:decline] (do (tui-add state :user "answer: (declined)") {:type "answer" :id (q :id) :answer nil})
      [:answer values note]
      (do
        (tui-add state :user (string "answer: " (string/join values ", ") (if note (string " # " note) "")))
        (array/push (q :answers) values)
        (when note (array/push (q :notes) {:item (q :at) :choice (first values) :note note}))
        (if (< (+ 1 (q :at)) (length (m :items)))
          (do (put q :at (+ 1 (q :at))) (show-ask-item state) nil)
          (ask-answer-request m (q :answers) (q :notes)))))
    (do (tui-add state :user (string "answer: " text)) {:type "answer" :id (q :id) :answer text})))

(defn tui-message [state message]
  (case (message :type)
    "text" (when (message :delta) (append-delta state :text (message :delta)))
    "thinking" (when (message :delta) (append-delta state :thinking (message :delta)))
    "tool" (tui-add state :tool "" {:name (message :name) :state :running})
    "tool-result"
    (let [entry (or (find |(and (= :tool ($ :kind)) (= :running ($ :state)) (= (message :name) ($ :name)))
                          (reverse (state :entries)))
                    (tui-add state :tool "" {:name (message :name)}))]
      (put entry :state (if (message :error) :failed :ok))
      (put entry :full (tool-full (message :text)))
      (put entry :text (buffer (tool-summary (message :text)))))
    "done"
    (do
      (when-let [u (message :usage)]
        (each key [:input :output :cache-read :cache-write]
          (put (state :usage) key (+ ((state :usage) key) (or (u key) 0)))))
      (put state :last-status (message :status))
      (if (= "aborted" (message :status))
        (tui-add state :info "[cancelled]")
        (do
          (when (message :error) (tui-add state :error (message :error)))
          (unless (= "complete" (message :status)) (tui-add state :info (string "[" (message :status) "]"))))))
    "error" (tui-add state :error (string (message :error)))
    # A question the human answers in the input line (agent/daemon.janet); its text is
    # untrusted and shown escaped like everything else.
    # The input line is cleared when a question opens or closes, so an answer is only what
    # was typed after its own question was shown (never text meant for an earlier one), and
    # keys typed after a question closed are dropped until the next opens or the turn ends.
    "question"
    (do
      (put state :question @{:id (message :id) :kind (message :kind) :send (message :send)
                             :message message :at 0 :answers @[] :notes @[]})
      (put state :input "")
      (put state :cursor 0)
      (put state :locked nil)
      (if (and (= "ask" (message :kind)) (message :items))
        (do
          (when (message :context) (tui-add state :question (message :context)))
          (show-ask-item state))
        (tui-add state :question
                 (string (message :text)
                         (if-let [choices (message :choices)] (string "\nchoices: " (string/join choices " | ")) "")
                         (if (= "confirm" (message :kind)) "\nType yes to approve." "\nType your answer.")))))
    "question-closed"
    (when (= (message :id) (get-in state [:question :id]))
      (put state :question nil)
      (put state :input "")
      (put state :cursor 0)
      (put state :locked true)
      (tui-add state :info (string "[question " (message :status) "]")))
    "answer-refused" (tui-add state :error (string "answer refused: " (message :error)))
    # The session's state after a turn or command (agent/daemon.janet session-state).
    "state"
    (when (and (= (message :session) (state :session)) (message :model))
      (each key [:provider :model :thinking :context-tokens :context-window :title]
        (put state key (message key)))
      (put state :levels (or (message :levels) @[]))
      (put state :cost (or (message :cost) 0)))
    # A command's requests (agent/daemon.janet run-command): pickers, the input line and
    # clearing are applied here; exit, switch and reload are left to the loop.
    "command"
    (each a (or (message :actions) [])
      (case (a :action)
        "picker" (let [items (or (a :items) [])]
                   (put state :picker @{:kind (a :kind) :title (a :title) :command (a :command) :items items
                                        :filter "" :index (or (find-index |($ :current) items) 0)}))
        "editor" (do (put state :input (string (a :text))) (put state :cursor (length (state :input))))
        "clear" (array/clear (state :entries))
        "hotkeys" (tui-add state :info (string "Keyboard shortcuts:"
                                               ;(seq [[k what] :in tui-hotkeys] (string/format "\n  %-16s %s" k what))))
        (array/push (state :actions) a)))
    nil)
  state)

# --- Input decoding ---

(def- escape-keys
  {"[A" :up "[B" :down "[C" :right "[D" :left "[H" :home "[F" :end "OA" :up "OB" :down
   "OC" :right "OD" :left "OH" :home "OF" :end "[1~" :home "[7~" :home "[4~" :end "[8~" :end
   "[3~" :delete "[5~" :page-up "[6~" :page-down "[Z" :shift-tab})

(def- control-keys
  {"\r" :enter "\n" :newline "\x7f" :backspace "\x08" :backspace "\x01" :home "\x05" :end
   "\x03" :ctrl-c "\x04" :ctrl-d "\x0b" :kill-end "\x15" :kill-start "\x17" :kill-word
   "\x0c" :redraw "\x0f" :sessions "\x02" :left "\x06" :right "\x10" :up "\x0e" :down
   "\x14" :toggle-tools "\t" :tab})

# Pasted text is inserted as text: line breaks kept, other controls shown escaped.
(defn- paste-text [s]
  (tui-sanitize (string/replace-all "\r" "\n" (string/replace-all "\r\n" "\n" s))))

# Length of a complete UTF-8 prefix of s (a sequence split across reads waits).
(defn- complete-prefix [s]
  (var cut (length s))
  (for back 1 (min 4 (+ 1 (length s)))
    (def i (- (length s) back))
    (when (>= i 0)
      (def b (s i))
      (when (>= b 0xc0)
        (def need (cond (< b 0xe0) 2 (< b 0xf0) 3 4))
        (when (< back need) (set cut i))
        (break))
      (when (< b 0x80) (break))))
  cut)

# Decodes terminal input into keys (keywords, or strings of text to insert); returns
# [keys rest], rest being an incomplete sequence to prepend to the next read.
(defn tui-keys [pending bytes]
  (def s (string pending bytes))
  (def keys @[])
  (var i 0)
  (var rest "")
  (while (< i (length s))
    (def b (s i))
    (cond
      (string/has-prefix? "\e[200~" (string/slice s i (min (length s) (+ i 6))))
      (if-let [end (string/find "\e[201~" s (+ i 6))]
        (do (array/push keys (paste-text (string/slice s (+ i 6) end))) (set i (+ end 6)))
        (do (set rest (string/slice s i)) (set i (length s))))
      (= b 27)
      (cond
        (= (+ i 1) (length s)) (do (array/push keys :escape) (++ i))
        (= 13 (s (+ i 1))) (do (array/push keys :newline) (+= i 2))
        (index-of (s (+ i 1)) [(chr "[") (chr "O")])
        (do
          # CSI/SS3: parameters up to a final byte in @..~
          (var j (+ i 2))
          (while (and (< j (length s)) (not (<= 0x40 (s j) 0x7e))) (++ j))
          (if (>= j (length s))
            (do (set rest (string/slice s i)) (set i (length s)))
            (do
              (when-let [key (escape-keys (string/slice s (+ i 1) (+ j 1)))] (array/push keys key))
              (set i (+ j 1)))))
        # Alt-<key>: Alt-M opens the model picker (OMP's app.model.select); others unbound.
        (do (when (= (chr "m") (s (+ i 1))) (array/push keys :alt-m)) (+= i 2)))
      (< b 32)
      (do (when-let [key (control-keys (string/from-bytes b))] (array/push keys key)) (++ i))
      (= b 0x7f) (do (array/push keys :backspace) (++ i))
      (do
        (var j i)
        (while (and (< j (length s)) (>= (s j) 32) (not= (s j) 0x7f)) (++ j))
        (def text (string/slice s i j))
        (def cut (if (= j (length s)) (complete-prefix text) (length text)))
        (unless (zero? cut) (array/push keys (tui-sanitize (string/slice text 0 cut))))
        (when (< cut (length text)) (set rest (string/slice text cut)))
        (set i j))))
  [keys rest])

# --- Editing ---

(defn- prev-boundary [s i]
  (var j (- i 1))
  (while (and (> j 0) (= 0x80 (band (s j) 0xc0))) (-- j))
  (max 0 j))

(defn- next-boundary [s i]
  (var j (+ i 1))
  (while (and (< j (length s)) (= 0x80 (band (s j) 0xc0))) (++ j))
  (min (length s) j))

(defn- line-start [s i] (if-let [nl (last (string/find-all "\n" (string/slice s 0 i)))] (+ nl 1) 0))
(defn- line-end [s i] (or (string/find "\n" s i) (length s)))

(defn- set-input [state text cursor]
  (put state :menu-index 0)
  (put state :input text)
  (put state :cursor (max 0 (min cursor (length text)))))

(defn- edit [state from to &opt insert]
  (def s (state :input))
  (set-input state (string (string/slice s 0 from) (or insert "") (string/slice s to))
             (+ from (length (or insert "")))))

(defn- glyph-column [s from to] (length (glyphs (string/slice s from to))))

# Moves to the same column on the line starting at start.
(defn- to-column [s start column]
  (def end (line-end s start))
  (var i start)
  (repeat column (when (< i end) (set i (next-boundary s i))))
  i)

(defn- recall [state step]
  (def history (state :history))
  (def at (state :history-at))
  (def target (+ (or at (length history)) step))
  (when (<= 0 target (length history))
    (when (nil? at) (put state :draft (state :input)))
    (def text (if (= target (length history)) (state :draft) (history target)))
    (put state :history-at (if (= target (length history)) nil target))
    (set-input state text (length text))))

(defn- vertical [state step]
  (def s (state :input))
  (def i (state :cursor))
  (def start (line-start s i))
  (def column (glyph-column s start i))
  (cond
    (and (< step 0) (> start 0))
    (put state :cursor (to-column s (line-start s (- start 1)) column))
    (and (> step 0) (< (line-end s i) (length s)))
    (put state :cursor (to-column s (+ 1 (line-end s i)) column))
    (recall state step)))

(def- session-peg '(* (some (+ (range "az" "09") "-")) -1))

# Slash commands: /exit and /quit, /sessions and /session NAME (switching daemon sessions)
# are this client's; /clear outside an OMP session clears the screen. Every other /name goes
# to the daemon, whose registry runs it (agent/daemon.janet) or passes it to the model.
(defn- command [state text]
  (def [name arg] (string/split " " (string/trim text) 0 2))
  (case name
    "/exit" [:exit]
    "/quit" [:exit]
    "/q" [:exit]
    "/sessions" [:sessions]
    "/session" (cond
                 (nil? arg) [:submit text]
                 # The registry's subcommands of /session (info, delete) are the daemon's.
                 (has-value? (or (get (find |(= "session" ($ :name)) (state :commands)) :subcommands) []) arg)
                 [:submit text]
                 (peg/match session-peg arg) [:switch arg]
                 (do (tui-add state :error "usage: /session NAME (lowercase letters, digits, dashes); /session alone shows its info") nil))
    "/clear" (if (state :omp) [:submit text] (do (array/clear (state :entries)) nil))
    [:submit text]))

# --- Completion menu: the daemon's commands and the session's file commands and skills ---

# Rows completing the typed /name: [{:name :args :description :takes-args}], or nil.
(defn tui-completions [state]
  (def s (state :input))
  (when (and (string/has-prefix? "/" s) (not (string/find " " s)) (not (string/find "\n" s))
             (not (state :question)) (not (state :picker)) (not= s (state :menu-off)))
    (def typed (string/slice s 1))
    (def rows @[])
    (each c (state :commands)
      (def names [(c :name) ;(or (c :aliases) [])])
      (when-let [n (find |(string/has-prefix? typed $) names)]
        (array/push rows {:name n :args (c :args) :takes-args (truthy? (c :args))
                          :description (if (= n (c :name)) (c :description) (string (c :description) " (/" (c :name) ")"))})))
    (each i (state :inputs)
      (when (string/has-prefix? typed (i :name))
        (array/push rows {:name (i :name) :takes-args true :description (or (i :description) (i :kind) "")})))
    (unless (empty? rows) rows)))

# --- Pickers: sessions (Ctrl-O) and the daemon's (/model, /resume, /tree, /effort) ---
# A picker is @{:kind :title :items [{:value :label :detail? :current?}] :index :filter
# :command}; typing filters it. A pick of a daemon picker is sent as `command value`.

(defn- picker-items [picker]
  (def needle (string/ascii-lower (or (picker :filter) "")))
  (if (empty? needle)
    (picker :items)
    (filter |(or (string/find needle (string/ascii-lower (string ($ :label))))
                 (string/find needle (string/ascii-lower (string ($ :value)))))
            (picker :items))))

(defn- picker-key [state key]
  (def picker (state :picker))
  (def items (picker-items picker))
  (def n (length items))
  (defn refilter [f] (put picker :filter f) (put picker :index 0) nil)
  (cond
    (string? key) (refilter (string (picker :filter) key))
    (case key
      :up (put picker :index (max 0 (- (picker :index) 1)))
      :down (put picker :index (max 0 (min (- n 1) (+ 1 (picker :index)))))
      :page-up (put picker :index (max 0 (- (picker :index) 10)))
      :page-down (put picker :index (max 0 (min (- n 1) (+ 10 (picker :index)))))
      :backspace (refilter (string/slice (picker :filter) 0 (max 0 (- (length (picker :filter)) 1))))
      :enter (do (put state :picker nil)
               (when (pos? n)
                 (def value ((items (min (picker :index) (- n 1))) :value))
                 (if (picker :command) [:command (string (picker :command) " " value)] [:switch value])))
      :escape (put state :picker nil)
      :ctrl-c (put state :picker nil)
      :sessions (put state :picker nil)
      nil)))

# An open ask (not a confirmation) takes an empty line (its recommended answer, or a
# decline) and Esc (declines).
(defn- asking? [state] (and (state :question) (= "ask" (get-in state [:question :kind]))))

(defn- menu-key [state rows key]
  (def n (length rows))
  (def at (min (state :menu-index) (- n 1)))
  (def row (rows at))
  (def typed (string/slice (state :input) 1))
  (defn complete [] (set-input state (string "/" (row :name) (if (row :takes-args) " " "")) 1e9))
  (case key
    :up (do (put state :menu-index (% (+ at n -1) n)) [:handled])
    :down (do (put state :menu-index (% (+ at 1) n)) [:handled])
    :tab (do (complete) [:handled])
    :escape (do (put state :menu-off (state :input)) [:handled])
    :enter (cond
             (find |(= typed ($ :name)) rows) nil
             (row :takes-args) (do (complete) [:handled])
             (do (set-input state (string "/" (row :name)) 1e9) nil))
    nil))

(defn- thinking-cycle [state]
  (def levels (state :levels))
  (unless (empty? levels)
    (def i (or (index-of (or (state :thinking) "off") levels) -1))
    [:command (string "/effort " (levels (% (+ i 1) (length levels))))]))

# Applies one key; returns an action for the loop: [:submit text] [:command text] (a
# command sent without echo) [:decline] [:exit] [:sessions] [:switch name], or nil.
(defn tui-key [state key]
  (def s (state :input))
  (def i (state :cursor))
  (def rows (when (not (state :picker)) (tui-completions state)))
  (def menu (when rows (menu-key state rows key)))
  (def action (cond
    (state :picker) (picker-key state key)
    (= menu [:handled]) nil
    (string? key) (do (edit state (state :cursor) (state :cursor) key) (put state :history-at nil) nil)
    (case key
      :newline (edit state i i "\n")
      :backspace (when (> i 0) (edit state (prev-boundary s i) i))
      :delete (when (< i (length s)) (edit state i (next-boundary s i)))
      :left (when (> i 0) (put state :cursor (prev-boundary s i)))
      :right (when (< i (length s)) (put state :cursor (next-boundary s i)))
      :home (put state :cursor (line-start s i))
      :end (put state :cursor (line-end s i))
      :up (vertical state -1)
      :down (vertical state 1)
      :kill-start (edit state (line-start s i) i)
      :kill-end (edit state i (if (= i (line-end s i)) (min (length s) (+ i 1)) (line-end s i)))
      :kill-word (do
                   (var j i)
                   (while (and (> j 0) (= 32 (s (- j 1)))) (-- j))
                   (while (and (> j 0) (not (index-of (s (- j 1)) [32 10]))) (-- j))
                   (edit state j i))
      :page-up (update state :scroll + (max 1 (- ((state :size) 1) 6)))
      :page-down (put state :scroll (max 0 (- (state :scroll) (max 1 (- ((state :size) 1) 6)))))
      :sessions [:sessions]
      :toggle-tools (do (put state :expanded (not (state :expanded))) nil)
      :shift-tab (thinking-cycle state)
      :alt-m [:command "/model"]
      :escape (when (asking? state) [:decline])
      :ctrl-c (if (empty? s) [:exit] (do (set-input state "" 0) nil))
      :ctrl-d (cond (empty? s) [:exit] (< i (length s)) (edit state i (next-boundary s i)))
      :enter (let [text (string/trim (state :input))]
               (cond
                 (and (empty? text) (asking? state)) [:submit ""]
                 (empty? text) nil
                 (do
                   (when (not= text (last (state :history))) (array/push (state :history) text))
                   (put state :history-at nil)
                   (set-input state "" 0)
                   (put state :scroll 0)
                   (if (and (string/has-prefix? "/" text) (not (state :question))) (command state text) [:submit text]))))
      nil)))
  (when (tuple? action) action))

# --- Rendering ---

# --- Markdown (model text): headings, fenced code, lists, **bold**, *italic*, `code` ---

# [plain spans]: the line without its inline markers and [from to style] byte spans.
(defn- inline-markdown [text]
  (def out @"")
  (def spans @[])
  (def n (length text))
  (var i 0)
  (while (< i n)
    (def c (text i))
    (def [marker style]
      (cond
        (= c (chr "`")) ["`" (styles :code)]
        (and (= c (chr "*")) (< (+ i 1) n) (= (text (+ i 1)) (chr "*"))) ["**" (styles :bold)]
        (= c (chr "*")) ["*" (styles :italic)]
        [nil nil]))
    (def inner (when marker (+ i (length marker))))
    (def close (when marker (string/find marker text inner)))
    (if (and close (> close inner)
             (or (= marker "`") (and (not= 32 (text inner)) (not= 32 (text (- close 1))))))
      (do
        (array/push spans [(length out) (+ (length out) (- close inner)) style])
        (buffer/push out (string/slice text inner close))
        (set i (+ close (length marker))))
      (do (buffer/push-byte out c) (++ i))))
  [(string out) spans])

# Rows of one markdown line: prefix on the first, rest (as wide) on the others.
(defn- styled-rows [text width style &opt prefix rest]
  (def prefix (or prefix ""))
  (def rest (or rest prefix))
  (def [plain spans] (inline-markdown text))
  (def gs (glyphs plain))
  (def at |(if (< $ (length gs)) ((gs $) 2) (length plain)))
  (seq [[k [from to]] :pairs (wrap-ranges gs (max 1 (- width (tui-width prefix))))]
    (def [b0 b1] [(at from) (at to)])
    (def p (if (zero? k) prefix rest))
    (def row-spans (seq [[s e st] :in spans :when (and (< s b1) (> e b0))]
                     [(+ (length p) (- (max s b0) b0)) (+ (length p) (- (min e b1) b0)) st]))
    (def row (string p (string/slice plain b0 b1)))
    (if (empty? row-spans) [style row] [style row row-spans])))

(def- heading-peg '(* (<- (between 1 6 "#")) (some " ") (<- (any 1))))
(def- list-peg '(* (<- (any " ")) (<- (+ (set "-*+") (* (between 1 3 :d) (set ".)")))) " " (<- (any 1))))

(defn- markdown-lines [text width]
  (def out @[])
  (var fenced false)
  (each line (string/split "\n" text)
    (cond
      (peg/match '(* (any " ") "```") line)
      (do (set fenced (not fenced)) (array/push out [(styles :fence) (tui-truncate line width)]))
      fenced (each row (tui-wrap line width) (array/push out [(styles :code-block) row]))
      (if-let [[level heading] (peg/match heading-peg line)]
        (array/concat out (styled-rows heading width (if (= 1 (length level)) (styles :heading1) (styles :heading))))
        (if-let [[indent marker item] (peg/match list-peg line)]
          (let [bullet (string indent (if (index-of marker ["-" "*" "+"]) "•" marker) " ")]
            (array/concat out (styled-rows item width "" bullet (string/repeat " " (tui-width bullet)))))
          (array/concat out (styled-rows line width ""))))))
  out)

(defn- entry-lines [entry width expanded]
  (def text (tui-sanitize (string (entry :text))))
  (case (entry :kind)
    :user (seq [[k line] :pairs (tui-wrap text (- width 2))]
            [(styles :user) (string (if (zero? k) "› " "  ") line)])
    :text (markdown-lines text width)
    :thinking (map |[(styles :thinking) $] (tui-wrap text width))
    :tool (let [mark (case (entry :state) :running "…" :failed "✗" "✓")
                head (string "▸ " (tui-sanitize (string (entry :name))) " " mark)]
            [[(if (= :failed (entry :state)) (styles :failed) (styles :tool))
              (tui-truncate (if (empty? text) head (string head " " (first (string/split "\n" text)))) width)]
             # Expanded (Ctrl-T): the full result under the card.
             ;(if (and expanded (entry :full) (not (empty? (entry :full))))
                (map |[(styles :tool-body) (string "  │ " $)] (tui-wrap (tui-sanitize (entry :full)) (max 1 (- width 4))))
                [])])
    :error (map |[(styles :error) $] (tui-wrap (string "error: " text) width))
    :question (map |[(styles :question) $] (tui-wrap (string "? " text) width))
    (map |[(styles :info) $] (tui-wrap text width))))

# Wrapped lines are cached per entry while its text and width are unchanged.
(defn- cached-lines [entry width expanded]
  (def expanded (and expanded (= :tool (entry :kind))))
  (def key [width (length (entry :text)) (entry :state) expanded styles-version])
  (unless (= key (entry :cache-key))
    (put entry :cache-key key)
    (put entry :lines (entry-lines entry width expanded)))
  (entry :lines))

(defn- transcript-lines [state width]
  (def out @[])
  (var previous nil)
  (each entry (state :entries)
    (when (and previous (or (= :user (entry :kind)) (and (= :text (entry :kind)) (not= :text previous))))
      (array/push out ["" ""]))
    (array/concat out (cached-lines entry width (state :expanded)))
    (set previous (entry :kind)))
  out)

# Input rows (prompt marker, hard-wrapped) and the cursor's [row column].
(defn- input-layout [state width]
  (def s (state :input))
  (def avail (max 1 (- width 2)))
  (def rows @[@""])
  (var row 0)
  (var column 0)
  (var cursor nil)
  (each [g w offset] (glyphs s)
    (when (= offset (state :cursor)) (set cursor [row column]))
    (cond
      (= g "\n") (do (++ row) (set column 0) (array/push rows @""))
      (do
        (when (> (+ column w) avail) (++ row) (set column 0) (array/push rows @""))
        (buffer/push (rows row) g)
        (+= column w))))
  (when (and (nil? cursor) (>= column avail)) (++ row) (set column 0) (array/push rows @""))
  [(map string rows) (or cursor [row column])])

(defn- short-tokens [n]
  (cond (>= n 1000000) (string/format "%.1fM" (/ n 1000000)) (>= n 1000) (string/format "%.1fK" (/ n 1000)) (string n)))

# The status line as OMP's: session, mode, model and thinking level, context use of the
# window, cost, token counts; segments colored by the theme's statusLine* tokens.
(defn- status-line [state width]
  (def u (state :usage))
  (def mode (cond (state :question) (if (asking? state) "question · Enter answers, Esc declines" "question · Enter answers")
                  (= :running (state :mode)) "running · Ctrl-C cancels"
                  (state :picker) (string (or (get-in state [:picker :kind]) "sessions"))
                  "idle"))
  (def session (or (state :title) (let [n (string (state :session))] (if (> (length n) 16) (string/slice n 0 8) n))))
  (def tokens (state :context-tokens))
  (def window (state :context-window))
  (def segments
    (filter truthy?
            [[" omp" nil] [(string " │ " session) nil] [(string " │ " mode) nil]
             (when (pos? (state :scroll)) [(string " │ ↑" (state :scroll)) nil])
             [" │ " :status-sep] [(string (state :provider) "/" (state :model)) :status-model]
             (when-let [t (state :thinking)] [(string " · " t) (keyword "thinking-" t)])
             (when (and tokens (pos? tokens))
               [(if window (string/format " │ ctx %d%% of %s" (math/round (* 100 (/ tokens window))) (short-tokens window))
                  (string " │ ctx " (short-tokens tokens))) :status-context])
             (when (pos? (or (state :cost) 0)) [(string/format " │ $%.3f" (state :cost)) :status-cost])
             [(string " │ tokens in " (u :input) " out " (u :output) " cache " (u :cache-read) "/" (u :cache-write)) nil]]))
  (def text @"")
  (def spans @[])
  (each [part style] segments
    (def part (tui-sanitize part))
    (def from (length text))
    (buffer/push text part)
    (when-let [st (and style (styles style))]
      (unless (empty? st) (array/push spans [from (length text) st]))))
  (def shown (tui-truncate (string text) width))
  (def limit (if (= shown (string text)) (length shown) (- (length shown) (length "…"))))
  (def kept (seq [[a b st] :in spans :when (< a limit)] [a (min b limit) st]))
  (def line (string shown (string/repeat " " (max 0 (- width (tui-width shown))))))
  (if (empty? kept) [(styles :status) line] [(styles :status) line kept]))

# The completion menu's rows (at most 8, the selection kept in view).
(defn- menu-lines [state width]
  (when-let [rows (and (not= :running (state :mode)) (tui-completions state))]
    (def at (min (state :menu-index) (- (length rows) 1)))
    (def first-row (max 0 (- at 7)))
    (seq [k :range [first-row (min (length rows) (+ first-row 8))] :let [r (rows k)]]
      [(if (= k at) (styles :selected) (styles :menu))
       (tui-truncate (tui-sanitize (string/format " /%-20s %s" (string (r :name) (if (r :args) (string " " (r :args)) ""))
                                                  (or (r :description) "")))
                     width)])))

(defn- picker-lines [state picker width height]
  (def items (picker-items picker))
  (def at (min (picker :index) (max 0 (- (length items) 1))))
  (def rows (max 1 (- height 1)))
  (def first-row (max 0 (- at (- rows 1))))
  [["\e[1m" (tui-truncate (tui-sanitize (string (or (picker :title) "Sessions") " — Enter selects, Esc closes"
                                                 (if (empty? (or (picker :filter) "")) ", type to filter"
                                                   (string " — filter: " (picker :filter)))))
                           width)]
   ;(seq [k :range [first-row (min (length items) (+ first-row rows))] :let [item (items k)]]
      [(if (= k at) (styles :selected) "")
       (tui-truncate (tui-sanitize (string (if (item :current) "* " "  ") (item :label)
                                           (if (and (item :detail) (not (empty? (item :detail)))) (string "  " (item :detail)) "")))
                     width)])])

(defn tui-render [state]
  (def [width height] (state :size))
  (def [input-rows [cursor-row cursor-column]] (input-layout state width))
  (def input-height (max 1 (min (length input-rows) (math/floor (/ height 3)))))
  (def first-input (max 0 (min (- (length input-rows) input-height) (- cursor-row (- input-height 1)))))
  (def body-height (max 0 (- height input-height 1)))
  (def menu (or (menu-lines state width) []))
  (def body
    (if-let [picker (state :picker)]
      (picker-lines state picker width body-height)
      (let [lines (transcript-lines state width)
            view (max 0 (- body-height (length menu)))
            scroll (min (state :scroll) (max 0 (- (length lines) view)))
            end (- (length lines) scroll)]
        (put state :scroll scroll)
        (def shown (array/slice lines (max 0 (- end view)) end))
        (while (< (length shown) view) (array/push shown ["" ""]))
        [;shown ;(array/slice menu (max 0 (- (length menu) body-height)))])))
  (def lines @[;body])
  (while (< (length lines) body-height) (array/push lines ["" ""]))
  (array/push lines (status-line state width))
  (for k first-input (+ first-input input-height)
    (array/push lines ["" (string (if (zero? k) "› " "  ") (get input-rows k ""))]))
  {:lines lines
   :cursor [(+ body-height 1 (- cursor-row first-input)) (+ 2 cursor-column)]})

(defn tui-frame [render]
  (def out @"\e[?2026h\e[?25l")
  (eachp [k [style text spans]] (render :lines)
    (buffer/push out (string/format "\e[%d;1H\e[2K" (+ k 1)) style)
    # Inline spans (markdown emphasis) are our own styles over sanitized text.
    (var at 0)
    (each [from to span-style] (or spans [])
      (buffer/push out (string/slice text at from) span-style (string/slice text from to) "\e[0m" style)
      (set at to))
    (buffer/push out (string/slice text at) (if (and (empty? style) (empty? (or spans []))) "" "\e[0m")))
  (def [row column] (render :cursor))
  (buffer/push out (string/format "\e[%d;%dH\e[?25h\e[?2026l" (+ row 1) (+ column 1)))
  out)

# --- The loop ---

# options: {:session :provider :model :thinking? :omp? (an OMP session: /clear is the daemon's)
#           :theme {:dark :light :dir}? the OMP theme slots (tui-pick-theme)
#           :request (fn [request on-message]) one daemon request, messages as they arrive
#             (a question message carries :send, which answers on the turn's connection)
#           :prompt {:cwd :provider :model :access :web} the fields of prompt requests
#           :saved-sessions (fn [] names) sessions with durable history
#           :initial text: sent as the first turn
#           :signals true: the daemon runs in this process, so during a turn Ctrl-C is a
#             signal (cells block the event loop) rather than a key}
# Keys are read while a turn runs: Ctrl-C sends a cancel request, Enter answers an open
# question, and other keys wait until the turn ends (typed ahead, as before).
# Without a terminal (tests, pipes) the same loop reads keys from stdin and draws to stdout.
(defn tui-run [options]
  (def terminal (native/terminal :raw))
  (def state (tui-state options))
  (def events (ev/chan 256))
  (def typeahead @[])
  (defn size []
    (or (native/terminal-size)
        [(or (scan-number (or (os/getenv "COLUMNS") "")) 80) (or (scan-number (or (os/getenv "LINES") "")) 24)]))
  (var drawn 0)
  (defn draw []
    (put state :size (size))
    (file/write stdout (tui-frame (tui-render state)))
    (file/flush stdout)
    (set drawn (os/clock :monotonic)))
  # A turn (or a command, which quiet sends without echoing it). Prompts carry the model the
  # status line shows (a session created by /new continues with it) and ask for pickers.
  (defn turn [text &opt quiet]
    (unless quiet (tui-add state :user text))
    (put state :mode :running)
    (when (and terminal (options :signals)) (native/terminal :signals))
    (def request (merge (options :prompt)
                        {:type "prompt" :session (state :session) :text text :interactive true
                         :provider (state :provider) :model (state :model)
                         :pin-model (and (= true (get-in options [:prompt :pin-model])) (= (state :session) (options :session)))}
                        (if (state :thinking) {:thinking (state :thinking)} {})))
    (ev/go (fn []
             (try ((options :request) request |(ev/give events [:message $]))
               ([err] (ev/give events [:message {:type "error" :error (string err)}])))
             (ev/give events [:turn-end]))))
  (defn cancel []
    (tui-add state :info "[cancelling]")
    (def session (state :session))
    (ev/go (fn [] (try ((options :request) {:type "cancel" :session session} (fn [_] nil)) ([_] nil)))))
  (defn answer [text]
    (def question (state :question))
    (when-let [request (tui-answer state text)]
      (put state :question nil)
      ((question :send) request)))
  (defn decline []
    (def question (state :question))
    (put state :question nil)
    (tui-add state :user "answer: (declined)")
    ((question :send) {:type "answer" :id (question :id) :answer nil}))
  # The session's earlier transcript (durable history, or the daemon's open session).
  (defn history [name]
    (try ((options :request) {:type "history" :session name}
           |(when (and (= "history" ($ :type)) (= name (state :session))) (tui-history state $)))
      ([_] nil)))
  (defn switch [name &opt fresh]
    (unless (= name (state :session))
      (put (state :transcripts) (state :session) (state :entries))
      (put state :session name)
      (def kept ((state :transcripts) name))
      (put state :entries (or kept @[]))
      (unless (or kept fresh) (history name))
      (put state :title nil)
      (put state :context-tokens nil)
      (put state :cost 0)
      (put state :scroll 0)
      (tui-add state :info (string "switched to session " name))))
  (defn set-styles [theme]
    (put state :theme (theme :name))
    (tui-set-styles (tui-theme-styles theme (if (index-of (os/getenv "COLORTERM") ["truecolor" "24bit"]) :truecolor :256))))
  # /theme NAME: for this run (settings theme.dark / theme.light choose the one at start).
  (defn use-theme [name]
    (try (do (set-styles (tui-theme name (get-in options [:theme :dir]))) (tui-add state :info (string "Theme: " name)))
      ([err] (tui-add state :error (string err)))))
  # Command actions (agent/daemon.janet run-command) the loop carries out.
  (var running true)
  (defn act []
    (def actions (array/slice (state :actions)))
    (array/clear (state :actions))
    (each a actions
      (case (a :action)
        "exit" (set running false)
        "switch" (when (string? (a :session)) (switch (a :session) (a :fresh)))
        "reload" (do (put state :entries @[]) (history (state :session)))
        "copy" (when terminal (file/write stdout (tui-osc52 (string (a :text)))))
        "theme" (if-let [name (a :name)]
                  (use-theme name)
                  (let [names (tui-theme-names (get-in options [:theme :dir]))]
                    (put state :picker @{:kind "themes" :title "Theme" :command "/theme" :filter ""
                                         :items (map |@{:value $ :label $ :current (= $ (state :theme))} names)
                                         :index (or (index-of (state :theme) names) 0)})))
        nil)))
  (defn sessions []
    (def names @{})
    (each name ((options :saved-sessions)) (put names name true))
    ((options :request) {:type "sessions"}
      (fn [m] (each s (or (m :sessions) []) (put names (s :name) true))))
    (put names (state :session) true)
    (def items (sort (keys names)))
    (put state :picker @{:kind "sessions" :title "Sessions" :filter ""
                         :items (map |@{:value $ :label $ :current (= $ (state :session))} items)
                         :index (or (index-of (state :session) items) 0)}))
  (var eof false)
  (defn key [k]
    (cond
      (= k :toggle-tools) (tui-key state k)
      (and (= :running (state :mode)) (= k :ctrl-c)) (cancel)
      (and (= :running (state :mode)) (not (state :question))) (unless (state :locked) (array/push typeahead k))
      (match (tui-key state k)
        [:exit] (set running false)
        [:submit text] (if (state :question) (answer text) (turn text))
        [:command text] (unless (state :question) (turn text true))
        [:decline] (when (state :question) (decline))
        [:sessions] (sessions)
        [:switch name] (switch name)
        _ nil)))
  # Keys typed during a turn, once it ends (until one starts the next turn).
  (defn drain []
    (while (and running (= :idle (state :mode)) (not (empty? typeahead)))
      (def k (first typeahead))
      (array/remove typeahead 0)
      (key k))
    (when (and eof (= :idle (state :mode)) (empty? typeahead)) (set running false)))
  (def reader
    (ev/go (fn []
             (forever
               (def input (native/terminal-read 0))
               (if (= :timeout input)
                 (native/terminal-wait)
                 (do (ev/give events [:input input]) (when (nil? input) (break))))))))
  (when-let [theme (options :theme)]
    (def [chosen warning] (tui-pick-theme theme))
    (set-styles chosen)
    (when warning (tui-add state :error warning)))
  (defer (do (try (ev/cancel reader "exit") ([_] nil)) (native/terminal :restore) (tui-set-styles nil))
    (history (state :session))
    (tui-add state :info (string "omp — session " (state :session)
                                 ". Enter sends, Ctrl-J adds a line, / lists commands (/help), Shift+Tab cycles thinking, "
                                 "Alt+M picks a model, Ctrl-O lists sessions, Ctrl-T expands tool results, Ctrl-C cancels a turn or exits."))
    (var pending "")
    (var redraw false)
    (draw)
    # The command registry and the session's file commands and skills, for completion.
    (try ((options :request) {:type "commands" :session (state :session) :cwd (get-in options [:prompt :cwd])}
           |(when (= "commands" ($ :type))
              (put state :commands (or ($ :commands) @[]))
              (put state :inputs (or ($ :inputs) @[]))))
      ([_] nil))
    # A prompt given on the command line is the first turn.
    (when-let [text (options :initial)] (turn text))
    (while running
      (match (ev/take events)
        [:input nil] (do (set eof true) (drain))
        [:input :resize] (draw)
        [:input bytes]
        (let [[keys rest] (tui-keys pending bytes)]
          (set pending rest)
          (each k keys (when running (key k)))
          (draw))
        [:message message]
        (do
          (tui-message state message)
          # In-process, Ctrl-C is a signal during a turn; while a question is open it is a
          # key again, so it cancels through the daemon (settling the question cancelled).
          (when (and terminal (options :signals) (= :running (state :mode)))
            (case (message :type)
              "question" (native/terminal :raw)
              "question-closed" (native/terminal :signals)))
          # Streamed deltas are drawn at most every 30 ms (a skipped one soon after);
          # everything else at once.
          (cond
            (or (not (index-of (message :type) ["text" "thinking"]))
                (> (- (os/clock :monotonic) drawn) 0.03))
            (draw)
            (not redraw)
            (do (set redraw true) (ev/spawn (ev/sleep 0.03) (ev/give events [:redraw])))))
        [:redraw] (do (set redraw false) (draw))
        [:turn-end]
        (do
          (put state :mode :idle)
          (put state :question nil)
          (put state :locked nil)
          (when (and terminal (options :signals)) (native/terminal :raw))
          (act)
          (draw)
          (drain)
          (draw)))))
  0)
