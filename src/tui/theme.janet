# The TUI's colors (pa-tui `theme.rs`; before a theme file is read, a dark palette in the
# 16-color ANSI set every terminal shows): a role name to the SGR parameters
# a cell is painted with. Everything that paints names a role, never a code.

(def roles
  "Role -> SGR parameters."
  @{:text nil
    :dim "2"
    :muted "90"
    :accent "36"
    :accent-bold "1;36"
    :prompt "1;36"
    :brand "1"
    :success "32"
    :warning "33"
    :error "31"
    :error-bold "1;31"
    :notice "1;35"
    :border "90"
    :selected "7"
    :user "1"
    :user-edge "36"
    :call-title "2;33"
    :code "33"
    :result-ok "2;32"
    :result-error "2;31"
    :diff-added "32"
    :diff-removed "31"
    :diff-context "90"
    :diff-added-bg "48;5;22"
    :diff-removed-bg "48;5;52"
    :tool-panel-bg nil
    :md-heading "1;36"
    :md-heading-1 "1;4;36"
    :md-heading-4 "1;3;36"
    :md-heading-5 "3;36"
    :md-bold "1"
    :md-italic "3"
    :md-bold-italic "1;3"
    :md-strike "9"
    :md-code "36"
    :md-code-block "37"
    :md-code-border "90"
    :md-link "4;34"
    :md-link-url "2"
    :md-quote "3;90"
    :md-quote-border "90"
    :md-hr "90"
    :md-bullet "36"
    :syntax-keyword "35"
    :syntax-string "32"
    :syntax-comment "2;3"
    :syntax-number "33"
    :syntax-builtin "36"
    :syntax-punct "90"
    :thinking-off "90"
    :thinking-low "2;36"
    :thinking-medium "36"
    :thinking-high "1;36"
    :thinking-xhigh "1;35"})

(def terminal
  "What the terminal shows: :color-mode, :truecolor or :256 (`color-mode`), set by `use!`."
  @{:color-mode :truecolor})

(defn style
  ```The SGR parameters of role `r` (nil paints in the terminal's defaults); a
  tuple of roles is their parameters together (a foreground over a
  background: `[:syntax-keyword :diff-added-bg]`).```
  [r]
  (cond
    (keyword? r) (get roles r)
    (tuple? r) (let [parts (filter |(and $ (not (empty? $))) (map style r))]
                 (unless (empty? parts) (string/join parts ";")))
    r))

# ------------------------------------------------------------------
# Theme files (pa-tui `theme.rs`): the `theme` setting names one, a built-in
# (prime, the default; dark; light: the product's theme files, under
# src/export-html/themes/) or a file of the agent dir's themes/
# (<name>.json, as packages install them). A file has {name vars colors}:
# a color is a hex ("#rgb" or "#rrggbb"), a var's name, a 256-color index,
# or "" (the terminal's default). Each role takes its slot's color over its
# own attributes; a slot the file leaves out or that does not parse keeps
# the role as it was. Colors go out as 24-bit SGR, or quantized to the
# 256-color cube on a terminal that shows no more (`color-mode`).

(import ../std/json :as json)

(def- themes-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string (string/slice abs 0 (- (length abs) (length "/tui/theme.janet"))) "/export-html/themes")))

(def builtins "The bundled theme names, the default first." ["prime" "dark" "light"])

(def- slots
  ```Role -> [its attributes, its theme slot]; a slot ending in Bg is a
  background.```
  {:text [nil "text"] :dim [nil "dim"] :muted [nil "muted"] :accent [nil "accent"]
   :accent-bold ["1" "accent"] :prompt ["1" "accent"] :success [nil "success"] :warning [nil "warning"]
   :error [nil "error"] :error-bold ["1" "error"] :notice ["1" "customMessageLabel"] :border [nil "border"]
   :selected [nil "selectedBg"] :user ["1" "userMessageText"] :user-edge [nil "accent"]
   :call-title [nil "toolTitle"] :code [nil "mdCode"] :result-ok [nil "toolOutput"] :result-error [nil "error"]
   :diff-added [nil "toolDiffAdded"] :diff-removed [nil "toolDiffRemoved"] :diff-context [nil "toolDiffContext"]
   :diff-added-bg [nil "toolDiffAddedBg"] :diff-removed-bg [nil "toolDiffRemovedBg"] :tool-panel-bg [nil "toolPanelBg"]
   :md-heading ["1" "mdHeading"] :md-heading-1 ["1;4" "mdHeading"] :md-heading-4 ["1;3" "mdHeading"]
   :md-heading-5 ["3" "mdHeading"] :md-code [nil "mdCode"] :md-code-block [nil "mdCodeBlock"]
   :md-code-border [nil "mdCodeBlockBorder"] :md-link ["4" "mdLink"] :md-link-url [nil "mdLinkUrl"]
   :md-quote ["3" "mdQuote"] :md-quote-border [nil "mdQuoteBorder"] :md-hr [nil "mdHr"]
   :md-bullet [nil "mdListBullet"] :syntax-keyword [nil "syntaxKeyword"] :syntax-string [nil "syntaxString"]
   :syntax-comment ["3" "syntaxComment"] :syntax-number [nil "syntaxNumber"] :syntax-builtin [nil "syntaxFunction"]
   :syntax-punct [nil "syntaxPunctuation"] :thinking-off [nil "thinkingOff"] :thinking-low [nil "thinkingLow"]
   :thinking-medium [nil "thinkingMedium"] :thinking-high ["1" "thinkingHigh"] :thinking-xhigh ["1" "thinkingXhigh"]
   :bash [nil "bashMode"] :bash-excluded ["2" "bashMode"]})

(defn color-mode
  ```:truecolor unless the terminal in environment `env` is truly limited
  (TERM dumb, linux or unset, Apple's Terminal, genuine GNU screen outside
  tmux): then :256.```
  [env]
  (def term (get env "TERM" ""))
  (cond
    (index-of (get env "COLORTERM") ["truecolor" "24bit"]) :truecolor
    (get env "WT_SESSION") :truecolor
    (index-of term ["dumb" "" "linux"]) :256
    (= (get env "TERM_PROGRAM") "Apple_Terminal") :256
    (and (not (get env "TMUX")) (not (string/has-prefix? "tmux" term))
         (or (= term "screen") (string/has-prefix? "screen-" term) (string/has-prefix? "screen." term))) :256
    :truecolor))

(defn rgb->256
  "The xterm 256-color slot nearest RGB `r` `g` `b`; the gray ramp wins only for near-neutral colors."
  [r g b]
  (def cube [0 95 135 175 215 255])
  (def grays (seq [i :range [0 24]] (+ 8 (* i 10))))
  (defn closest [v values]
    (var best 0)
    (eachp [i c] values (when (< (math/abs (- v c)) (math/abs (- v (values best)))) (set best i)))
    best)
  (defn distance [[x y z]]
    (+ (* (- r x) (- r x) 0.299) (* (- g y) (- g y) 0.587) (* (- b z) (- b z) 0.114)))
  (def [ri gi bi] [(closest r cube) (closest g cube) (closest b cube)])
  (def cube-dist (distance [(cube ri) (cube gi) (cube bi)]))
  (def gray-slot (closest (+ (* 0.299 r) (* 0.587 g) (* 0.114 b)) grays))
  (def gv (grays gray-slot))
  (if (and (< (- (max r g b) (min r g b)) 10) (< (distance [gv gv gv]) cube-dist))
    (+ 232 gray-slot)
    (+ 16 (* 36 ri) (* 6 gi) bi)))

(defn- color-sgr
  ```A theme color as SGR parameters (`base` 38 for a foreground, 48 for a
  background) in color mode `mode`: "" for the terminal's default, nil for
  one that does not parse.```
  [value vars base mode]
  (cond
    (and (number? value) (int? value) (<= 0 value 255)) (string base ";5;" value)
    (not (string? value)) nil
    (let [v (if (or (empty? value) (string/has-prefix? "#" value)) value (get vars value value))]
      (def hex (when (string/has-prefix? "#" v) (string/slice v 1)))
      (def digits (when (and hex (peg/match ~(* (some (range "09" "af" "AF")) -1) hex))
                    (case (length hex)
                      3 (map |(* 17 (scan-number (string/from-bytes $) 16)) hex)
                      6 (map |(scan-number (string/slice hex $ (+ $ 2)) 16) [0 2 4]))))
      (cond
        (empty? v) ""
        (nil? digits) nil
        (= mode :256) (string base ";5;" (rgb->256 ;digits))
        (string base ";2;" (string/join (map string digits) ";"))))))

(defn- stem [path] (string/slice (last (string/split "/" path)) 0 (if (string/has-suffix? ".json" path) -6 -1)))

(defn available
  ```The theme names the setting can take: the built-ins, then the agent
  dir's themes/*.json and the --theme files (`paths`), sorted; `no-discovery`
  (--no-themes) leaves the agent dir's out.```
  [agent-dir &named paths no-discovery]
  (def dir (when (and agent-dir (not no-discovery)) (string agent-dir "/themes")))
  (def own (if (and dir (= :directory (os/stat dir :mode)))
             (sort (seq [f :in (os/dir dir) :when (string/has-suffix? ".json" f)
                         :let [n (string/slice f 0 -6)] :unless (index-of n builtins)] n))
             @[]))
  [;builtins ;(sort (distinct [;own ;(filter |(not (index-of $ builtins)) (map stem (or paths [])))]))])

(defn load
  ```The roles of theme `name` (nil: prime) for a terminal with environment
  `env`: [[role sgr-or-nil] ...], only the roles the file colors (nil:
  the terminal's default). An unknown name, an
  unreadable or invalid file falls back to prime, as pa-tui's loader does;
  returns [roles name-used]. A --theme file (`paths`) answers its name;
  `no-discovery` (--no-themes) does not look in the agent dir's themes/.```
  [name agent-dir env &named paths no-discovery]
  (def given (when name (find |(= (stem $) name) (or paths []))))
  (def path (cond
              (nil? name) nil
              (index-of name builtins) (string themes-dir "/" name ".json")
              given given
              (and agent-dir (not no-discovery) (not (string/find "/" name))) (string agent-dir "/themes/" name ".json")))
  (def file (when (and path (os/stat path))
             (def [ok d] (protect (json/decode (slurp path) :string)))
             (when (and ok (dictionary? d) (dictionary? (get d "colors"))) d)))
  (if (nil? file)
    (if (= name "prime") (error "the bundled prime theme is missing") (load "prime" agent-dir env))
    (let [mode (color-mode env)
          vars (let [v (get file "vars")] (if (dictionary? v) v {}))
          colors (file "colors")
          out @[]]
      (eachp [role [attrs slot]] slots
        (def sgr (color-sgr (get colors slot) vars (if (string/has-suffix? "Bg" slot) 48 38) mode))
        (unless (nil? sgr)
          (def parts (filter |(and $ (not (empty? $))) [attrs sgr]))
          (array/push out [role (if (empty? parts) nil (string/join parts ";"))])))
      [out (if (index-of name builtins) name (or name "prime"))])))

(defn use!
  ```Paint with `themed` (a `load` answer's roles) from now on, on a terminal
  of color mode `mode` (`color-mode`; nil keeps the one set before).```
  [themed &opt mode]
  (when mode (put terminal :color-mode mode))
  (each [role sgr] themed (put roles role sgr)))
