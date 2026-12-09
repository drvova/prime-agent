# The session HTML export (pa-core `export_html`, `session export <file>
# [output]`): the standalone viewer file a session export produces. The
# template under export-html/ (see its NOTICE.md) is the product's,
# verbatim; the session data rides inside as a base64 JSON blob the
# template renders client-side, and the theme's colors fill its CSS
# variables (`theme.rs`: a built-in theme under export-html/themes/, or a
# custom one at <agent dir>/themes/<name>.json).

(import ./std/json :as json)
(import ./transcript :as transcript)
(import ./attach :as attach)

(def- assets-dir
  (let [f (dyn :current-file)
        abs (if (string/has-prefix? "/" f) f (string (os/cwd) "/" f))]
    (string (string/slice abs 0 (- (length abs) (length "/export_html.janet"))) "/export-html")))

(defn- asset [name] (string (slurp (string assets-dir "/" name))))

(def builtin-themes "The bundled theme names." ["prime" "dark" "light"])

# ------------------------------------------------------------------
# Colors

(defn- ansi256-hex
  "An ANSI-256 index as a hex color: the basic 16, the 6x6x6 cube, the grayscale ramp."
  [index]
  (def basic ["#000000" "#800000" "#008000" "#808000" "#000080" "#800080" "#008080" "#c0c0c0"
              "#808080" "#ff0000" "#00ff00" "#ffff00" "#0000ff" "#ff00ff" "#00ffff" "#ffffff"])
  (cond
    (< index 16) (basic index)
    (< index 232) (let [c (- index 16)
                        channel |(if (zero? $) 0 (+ 55 (* $ 40)))]
                    (string/format "#%02x%02x%02x" (channel (div c 36)) (channel (div (% c 36) 6)) (channel (% c 6))))
    (let [g (min 255 (+ 8 (* (- index 232) 10)))] (string/format "#%02x%02x%02x" g g g))))

(defn- resolve-color
  ```A theme color value against the theme's variables: [:ansi n] for an
  ANSI-256 index, [:css s] for a CSS color ("" is the terminal default);
  anything else is a variable reference, followed with cycle detection.```
  [value vars]
  (def seen @{})
  (var v value)
  (var out nil)
  (while (nil? out)
    (cond
      (and (number? v) (int? v) (>= v 0)) (set out [:ansi v])
      (and (string? v) (or (empty? v) (string/has-prefix? "#" v))) (set out [:css v])
      (string? v) (do (when (seen v) (errorf "Circular variable reference detected: %s" v))
                    (put seen v true)
                    (set v (or (get vars v) (errorf "Variable reference not found: %s" v))))
      (errorf "Invalid color value: %s" (json/encode v))))
  out)

(defn- parse-color
  "`#RRGGBB` or `rgb(r, g, b)` as [r g b], else nil."
  [color]
  (cond
    (string/has-prefix? "#" color)
    (when (= 7 (length color))
      (def channels (map |(scan-number (string/slice color $ (+ $ 2)) 16) [1 3 5]))
      (when (all |(and $ (<= 0 $ 255)) channels) channels))
    (let [t (string/trim color)]
      (when (and (string/has-prefix? "rgb(" t) (string/has-suffix? ")" t))
        (def channels (map |(scan-number (string/trim $)) (string/split "," (string/slice t 4 -2))))
        (when (and (= 3 (length channels)) (all |(and (int? $) (<= 0 $ 255)) channels)) channels)))))

(defn- luminance [[r g b]]
  (defn linear [c] (def s (/ c 255)) (if (<= s 0.03928) (/ s 12.92) (math/pow (/ (+ s 0.055) 1.055) 2.4)))
  (+ (* 0.2126 (linear r)) (* 0.7152 (linear g)) (* 0.0722 (linear b))))

(defn- adjust-brightness [rgb factor]
  (def [r g b] (map |(max 0 (min 255 (math/round (* $ factor)))) rgb))
  (string/format "rgb(%d, %d, %d)" r g b))

(defn- derived-backgrounds
  ```The page, card and info backgrounds derived from the user-message
  background: a light base darkens the page, a dark one lightens it.```
  [base]
  (if-let [rgb (parse-color base)]
    (let [[r g b] rgb]
      (if (> (luminance rgb) 0.5)
        [(adjust-brightness rgb 0.96) base (string/format "rgb(%d, %d, %d)" (+ r 10) (+ g 5) (max 0 (- b 20)))]
        [(adjust-brightness rgb 0.7) (adjust-brightness rgb 0.85) (string/format "rgb(%d, %d, %d)" (+ r 20) (+ g 15) b)]))
    ["rgb(24, 24, 30)" "rgb(30, 30, 36)" "rgb(60, 55, 40)"]))

# ------------------------------------------------------------------
# Themes

(defn default-theme-name
  "The theme without a setting: light on a light terminal background (COLORFGBG's slot 8+), else prime."
  [env]
  (def bg (get (string/split ";" (get env "COLORFGBG" "")) 1))
  (def n (when bg (scan-number bg)))
  (if (and (int? n) (>= n 8)) "light" "prime"))

(defn- load-theme
  "Theme `name`'s document: a built-in, or <agent dir>/themes/<name>.json."
  [name agent-dir]
  (def path (if (index-of name builtin-themes)
              (string assets-dir "/themes/" name ".json")
              (string agent-dir "/themes/" name ".json")))
  (unless (os/stat path) (errorf "Theme not found: %s" name))
  (def [ok parsed] (protect (json/decode (slurp path) :string)))
  (def problem (cond (not (and ok (dictionary? parsed))) (if ok "not a JSON object" parsed)
                     (not (string? (parsed "name"))) "missing \"name\""
                     (not (dictionary? (parsed "colors"))) "missing \"colors\""))
  (when problem (errorf "Invalid theme \"%s\": %s" name problem))
  parsed)

(defn resolve-theme
  ```The export theme `name` (default by `env`'s terminal): {:vars the
  `--key: value;` block, :body-bg :container-bg :info-bg}.```
  [name agent-dir env]
  (def theme (load-theme (or name (default-theme-name env)) agent-dir))
  (def light (= (theme "name") "light"))
  (def vars (or (theme "vars") {}))
  (defn css [[kind v]]
    (cond (= kind :ansi) (ansi256-hex v)
          (not (empty? v)) v
          light "#000000"
          "#e5e5e7"))
  # The refinement colors are the implicit base the file's colors override.
  (def colors (merge (if light
                       {"refinementHeader" "#7146ab" "refinementSummary" "#8a70ad"}
                       {"refinementHeader" "#9575cd" "refinementSummary" "#b7a1d6"})
                     (tabseq [[k v] :pairs (theme "colors")] k (css (resolve-color v vars)))))
  (def [page card info] (derived-backgrounds (get colors "userMessageBg" "#343541")))
  (def export (or (theme "export") {}))
  (defn background [key fallback]
    (if-let [v (get export key)]
      (let [[kind c] (resolve-color v vars)]
        (cond (= kind :ansi) (ansi256-hex c) (empty? c) fallback c))
      fallback))
  (def body-bg (background "pageBg" page))
  (def container-bg (background "cardBg" card))
  (def info-bg (background "infoBg" info))
  {:vars (string/join [;(map |(string "--" $ ": " (colors $) ";") (sort (keys colors)))
                       (string "--exportPageBg: " body-bg ";")
                       (string "--exportCardBg: " container-bg ";")
                       (string "--exportInfoBg: " info-bg ";")]
                      "\n      ")
   :body-bg body-bg :container-bg container-bg :info-bg info-bg})

# ------------------------------------------------------------------
# The file

(defn html
  ```The export page for `data` (the template's wire contract: {:header
  :entries :leafId}, optional :systemPrompt :tools :renderedTools) in
  `theme` (resolve-theme's).```
  [data theme]
  (defn fill [text pairs]
    (var out text)
    (each [k v] pairs
      (def at (string/find k out))
      (when at (set out (string (string/slice out 0 at) v (string/slice out (+ at (length k)))))))
    out)
  (def css (fill (asset "template.css") [["{{THEME_VARS}}" (theme :vars)] ["{{BODY_BG}}" (theme :body-bg)]
                                         ["{{CONTAINER_BG}}" (theme :container-bg)] ["{{INFO_BG}}" (theme :info-bg)]]))
  (fill (asset "template.html") [["{{CSS}}" css] ["{{JS}}" (asset "template.js")]
                                 ["{{SESSION_DATA}}" (attach/base64 (json/encode data))]
                                 ["{{MARKED_JS}}" (asset "vendor/marked.min.js")]
                                 ["{{HIGHLIGHT_JS}}" (asset "vendor/highlight.min.js")]]))

(defn default-output
  "The default output name for transcript `path`: prime-agent-session-<base name>.html."
  [path]
  (def name (last (string/split "/" path)))
  (string "prime-agent-session-" (if (string/has-suffix? ".jsonl" name) (string/slice name 0 -7) name) ".html"))

(defn session-data
  "The export data of transcript `lines`: the header, every other row in file order, and the leaf."
  [lines]
  (def rows (transcript/rows lines))
  (def body (filter |(not= ($ :type) "session") rows))
  {:header (or (transcript/header rows) :null) :entries body
   :leafId (or (when-let [e (last body)] (e :id)) :null)})

(defn export
  ```Write the export of transcript `lines` (from `path`) to `output`
  (default: default-output, relative to `cwd`), replacing a file whole and
  writing through a pipe or device. Returns the output as given.```
  [lines path output agent-dir cwd env]
  (def out (or output (default-output path)))
  (def target (if (string/has-prefix? "/" out) out (string cwd "/" out)))
  (def page (html (session-data lines) (resolve-theme nil agent-dir env)))
  (if (let [m (os/stat target :mode)] (and m (not= m :file)))
    (spit target page)
    (let [tmp (string target ".tmp-" (string/join (map |(string/format "%02x" $) (os/cryptorand 4))))]
      (spit tmp page)
      (when-let [mode (os/stat target :permissions)] (os/chmod tmp mode))
      (os/rename tmp target)))
  out)
