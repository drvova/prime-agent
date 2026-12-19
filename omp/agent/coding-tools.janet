# OMP's core coding tools (oh-my-pi, MIT: packages/coding-agent/src/tools and crates/edit):
# read, write, edit, grep, glob and bash, one implementation each. A tool here is
# {:description s :params contract-fields :run (fn [args io] text)}: the cell functions
# (tool/read ... in agent/worker-api.janet) run it inside the sandboxed eval worker with io,
# the session's natively enforced capabilities (capabilities.odin, tools.odin); the model
# tools (spec-worker-tool below) are the same functions called through a cell. The contract is
# the one declaration of each tool's arguments: it validates a call and derives the schema.
#
# io: {:lines (fn [path start count]) -> {:dir true} | {:total n :tag t :terminated b :lines [..]}
#            (count nil: the whole file, as :text)
#      :walk (fn [path globs excludes flags depth limit]) -> {:total n :now ms :entries [..] :stopped s?}
#      :search (fn [regex path globs excludes flags keep]) -> {:files [..] :capped b :stopped s?}
#      :write (fn [path text])  :bash (fn [command timeout-ms]) -> {:exit :elapsed :output} or
#      {:timed-out true :output} | {:cancelled true :output}
#      :tags @{path @{tag true}}: the snapshot tags this session has shown
#      :registers @{name lines}: hashline named registers, kept across calls
#      :syntax (fn [path text lines]) -> the "syntax" capability's reply (treesitter.odin): the
#      parse tree near lines, for hashline `N*` locators and edit previews (syntax-blocks)
#      :image (fn [path]) -> "none" | "large <mime> <size>" | "<mime> <size> <attachment>"
#      :fetch (fn [url max-bytes]) -> {:status :content-type :final-url :whole :body}
#      :spill-save (fn [text]) -> id  :spill-read (fn [id]) -> text: the session's spills
#      (agent/session.janet spill-save), read back as local://N.log; absent or refused
#      without a session file
#      :internal-read (fn [url]) -> the text of a skill:// or rule:// URL (agent/discovery.janet
#      internal-read); absent without discovered prompt inputs}
# read may return {:content [blocks]} instead of text: an image block carries base64 :data,
# or the number of an :attachment the host holds (agent/worker-tool.janet tool-envelope).
# Display follows the edit mode, (dyn :omp-edit-mode): :replace (default; plain rows, or
# N|text rows with (dyn :omp-line-numbers)) or :hashline ([path#TAG] headers, N:text rows).

(def default-read-lines 300)
(def max-read-lines 3000)
(def read-columns 768)
(def output-limit-bytes (* 50 1024))
(def output-limit-lines 3000)
(def- grep-file-limit 20)
(def- grep-multi-file-matches 10)
(def- grep-single-file-matches 50)
(def- glob-max-limit 200)
(def- fuzzy-threshold 0.95)
(def- fallback-threshold 0.8)
(def- dominant-min-confidence 0.97)
(def- dominant-delta 0.08)
(def- added-run-context 20)

(defn- edit-mode [] (dyn :omp-edit-mode :replace))
(defn- one-of? [x xs] (not (nil? (index-of x xs))))
(defn- bucket [t k] (or (t k) (let [a @[]] (put t k a) a)))
(defn- hashline? [] (= :hashline (edit-mode)))

# ---------------------------------------------------------------------------
# Text helpers

(defn format-bytes
  "OMP's formatBytes: 512B, 1.5KB, 2.0MB."
  [n]
  (if (< n 1024)
    (string n "B")
    (do
      (var value (/ n 1024))
      (var unit 0)
      (while (and (< unit 2) (>= (scan-number (string/format "%.1f" value)) 1024))
        (set value (/ value 1024))
        (++ unit))
      (string (string/format "%.1f" value) (["KB" "MB" "GB"] unit)))))

(defn- file-lines
  "Lines of text; a final newline does not start another line."
  [text]
  (def lines (string/split "\n" text))
  (when (and (not (empty? lines)) (= "" (last lines))) (array/pop lines))
  lines)

(defn- chars-before
  "Byte offset of the n-th code point of s (its length when s is shorter)."
  [s n]
  (var count 0)
  (var at 0)
  (while (and (< at (length s)) (< count n))
    (++ at)
    (while (and (< at (length s)) (= 0x80 (band (s at) 0xC0))) (++ at))
    (++ count))
  at)

(defn- char-count [s]
  (var n 0)
  (each b s (unless (= 0x80 (band b 0xC0)) (++ n)))
  n)

(defn- cut-line
  "line cut to max code points with a trailing …, or nil when it fits."
  [line max]
  (when (and (> (length line) max) (> (char-count line) max))
    (string (string/slice line 0 (chars-before line max)) "…")))

(defn- strip-cr [line] (if (string/has-suffix? "\r" line) (string/slice line 0 -2) line))

(defn- display-path [path]
  (def p (string/trim path))
  (if (and (string/has-prefix? "./" p) (> (length p) 2)) (string/slice p 2) p))

# ---------------------------------------------------------------------------
# Read selectors (read-selector.ts, line-ranges.ts, details/read.ts splitPathAndSel)

(def- range-chunk
  (peg/compile ~(* (? (set "Ll")) (<- :d+) (? (* (<- (+ ".." "-" "+")) (? (set "Ll")) (? (<- :d+)))) -1)))
(def- tail-chunk (peg/compile ~(* "-" (<- :d+) -1)))

(defn- parse-range-chunk [chunk]
  (when-let [[start-text sep end-text] (peg/match range-chunk chunk)]
    (def start (scan-number start-text))
    (def end (when end-text (scan-number end-text)))
    (when (< start 1) (error "Line selector 0 is invalid; lines are 1-indexed. Use :1."))
    (cond
      (nil? sep) {:start start :end start}
      (= sep "+") (do (when (or (nil? end) (< end 1))
                        (errorf "Invalid range %d+%d: count must be >= 1." start (or end 0)))
                    {:start start :end (+ start end -1)})
      (and end (< end start)) (errorf "Invalid range %d-%d: end must be >= start." start end)
      {:start start :end end})))

(defn merge-ranges
  "Sorted ranges with overlapping or touching ones merged; an open end absorbs the rest."
  [ranges]
  (def sorted (sort-by |($ :start) (array ;ranges)))
  (def merged @[(first sorted)])
  (each current (slice sorted 1)
    (def previous (last merged))
    (cond
      (nil? (previous :end)) (break)
      (> (current :start) (+ 1 (previous :end))) (array/push merged current)
      (or (nil? (current :end)) (> (current :end) (previous :end)))
      (put merged (dec (length merged)) {:start (previous :start) :end (current :end)})))
  merged)

(defn- parse-ranges [list]
  (def ranges (map parse-range-chunk (string/split "," list)))
  (unless (some nil? ranges) (merge-ranges ranges)))

(defn- tail-count [chunk]
  (when-let [[n] (peg/match tail-chunk chunk)]
    (def count (scan-number n))
    (when (< count 1) (error "Tail selector -0 is invalid; use :-N with N >= 1 to read the last N lines."))
    count))

(defn- parse-range-or-tail [chunk raw]
  (if-let [ranges (parse-ranges chunk)]
    {:kind :lines :ranges ranges :raw raw}
    (do
      (var count 0)
      (def listed @[])
      (each part (string/split "," chunk)
        (if-let [n (tail-count part)] (set count (max count n)) (array/push listed part)))
      (when (pos? count)
        (def ranges (if (empty? listed) [] (parse-ranges (string/join listed ","))))
        (when ranges {:kind :tail :count count :ranges ranges :raw raw})))))

(defn- list-like? [chunk]
  (truthy? (try (parse-range-or-tail chunk false) ([_] true))))

(defn parse-selector
  "A path selector (the text after the path's colon) as {:kind :none|:raw|:lines|:tail ...}."
  [sel]
  (cond
    (or (nil? sel) (empty? sel)) {:kind :none}
    (not (string/find ":" sel))
    (if (= "raw" (string/ascii-lower sel)) {:kind :raw} (or (parse-range-or-tail sel false) {:kind :none}))
    (do
      (def chunks (string/split ":" sel))
      (def parsed
        (when (= 2 (length chunks))
          (def [a b] chunks)
          (def range-chunk (cond (= "raw" (string/ascii-lower a)) b (= "raw" (string/ascii-lower b)) a))
          (when range-chunk (parse-range-or-tail range-chunk true))))
      (cond
        parsed parsed
        (all |(or (= "raw" (string/ascii-lower $)) (list-like? $)) chunks)
        (errorf "Invalid selector ':%s'. Use :N, :N-M, :N+K, :N- (open-ended), :-N (last N lines), a comma-separated list of ranges, :raw, or a range combined with raw (e.g. :raw:50-100)." sel)
        {:kind :none}))))

(defn split-read-path
  "[path selector] of a read path: `src/a.ts:50-60`, `a.ts:raw`, `a.ts:1-5:raw`, `a.ts:raw:-9`."
  [raw-path]
  (def colon (last (string/find-all ":" raw-path)))
  (if (or (nil? colon) (<= colon 0))
    [raw-path nil]
    (do
      (def candidate (string/slice raw-path (+ 1 colon)))
      (def base (string/slice raw-path 0 colon))
      (def inner-colon (last (string/find-all ":" base)))
      (def inner (when (and inner-colon (> inner-colon 0)) (string/slice base (+ 1 inner-colon))))
      (def raw? |(= "raw" (string/ascii-lower $)))
      (cond
        (and (list-like? candidate) inner (raw? inner)) [(string/slice base 0 inner-colon) (string inner ":" candidate)]
        (list-like? candidate) [base candidate]
        (and (raw? candidate) inner (list-like? inner)) [(string/slice base 0 inner-colon) (string inner ":" candidate)]
        (raw? candidate) [base candidate]
        [raw-path nil]))))

# ---------------------------------------------------------------------------
# read (read.ts, read-format.ts, workspace-tree.ts)

(defn- display-rows
  "Rows of lines numbered from first in the session's display mode."
  [lines first mode]
  (case mode
    :hashline (seq [[i line] :pairs lines] (string (+ first i) ":" line))
    :line-numbers (seq [[i line] :pairs lines] (string (+ first i) "|" line))
    lines))

(defn- read-mode [raw]
  (cond raw :raw (hashline?) :hashline (dyn :omp-line-numbers) :line-numbers :plain))

# Lines cut for display, and the first and last line the cut touched.
(defn- cut-for-display [lines first raw]
  (if raw
    [lines nil]
    (do
      (var cut nil)
      (def shown (seq [[i line] :pairs lines]
                   (def line (strip-cr line))
                   (if-let [short (cut-line line read-columns)]
                     (do (set cut [(or (get cut 0) (+ first i)) (+ first i)]) short)
                     line)))
      [shown cut])))

(defn- column-notice [base cut]
  (when cut
    (def [first last] cut)
    (string "\n\n[Some lines truncated to " read-columns " chars. Use " base ":raw:" first "-" first
            " to read line " first " whole"
            (if (> last first) (string "; cut lines run to line " last ", each read the same way") "")
            "]")))

(defn- remember-tag [io path tag]
  (when-let [tags (io :tags)]
    (unless (tags path) (put tags path @{}))
    (put (tags path) tag true)))

(defn- hashline-header [io path tag]
  (remember-tag io path tag)
  (string "[" path "#" tag "]"))

(defn- read-window
  "One window of a file (no selector, :raw, or one range): OMP's single-range read."
  [io path base offset limit raw]
  (def requested-start (if offset (- offset 1) 0))
  (def leading (if (and (not raw) offset (> offset 1)) (min requested-start 1) 0))
  (def trailing (if (and (not raw) limit) 3 0))
  (def start (- requested-start leading))
  (def count (min (+ (or limit default-read-lines) leading trailing) max-read-lines))
  (def file ((io :lines) path (+ 1 start) count))
  (def total (file :total))
  (cond
    (>= requested-start total)
    (let [notice (string "Line " (+ 1 requested-start) " is beyond end of file (" total " lines total). "
                         (if (zero? total) "The file is empty."
                           (string "Use " base ":1- to read from the start, or " base ":" total " to read the last line.")))]
      (if (and raw (zero? total)) "" notice))
    (do
      (def lines (file :lines))
      (def mode (read-mode raw))
      (def [shown cut] (cut-for-display lines (+ 1 start) raw))
      (def body
        (if raw
          (string (string/join lines "\n")
                  (if (or (< (+ start (length lines)) total) (file :terminated)) "\n" ""))
          (string/join (display-rows shown (+ 1 start) mode) "\n")))
      (string
        (if (and (= mode :hashline) (not (empty? lines))) (string (hashline-header io base (file :tag)) "\n") "")
        body
        (if (and (not raw) (< (+ start (length lines)) total))
          (string "\n\n[" (- total start (length lines)) " more lines in file. Use " base ":"
                  (+ start (length lines) 1) "- to continue]")
          "")
        (or (column-notice base cut) "")))))

(defn- range-bound [r] (string (r :start) "-" (or (r :end) "")))

(defn- read-ranges
  "Several ranges: their rows with … between them (raw: the bytes, concatenated)."
  [io path base ranges raw]
  (def mode (read-mode raw))
  (def blocks @[])
  (def notices @[])
  (var total nil)
  (var tag nil)
  (var cut nil)
  (each r ranges
    (def count (min (if (r :end) (+ 1 (- (r :end) (r :start))) default-read-lines) max-read-lines))
    (def file ((io :lines) path (r :start) count))
    (set total (file :total))
    (set tag (file :tag))
    (if (> (r :start) total)
      (array/push notices (string "[Range " (range-bound r) " is beyond end of file (" total " lines total); skipped]"))
      (let [lines (file :lines)
            [shown c] (cut-for-display lines (r :start) raw)]
        (when c (set cut [(or (get cut 0) (c 0)) (c 1)]))
        (array/push blocks
                    (if raw
                      (string (string/join lines "\n")
                              (if (or (< (+ (r :start) -1 (length lines)) total) (file :terminated)) "\n" ""))
                      (string/join (display-rows shown (r :start) mode) "\n"))))))
  (def body (string/join blocks (if raw "" "\n…\n")))
  (def text (string (if (and (= mode :hashline) (not (empty? blocks))) (string (hashline-header io base tag) "\n") "")
                    body (or (column-notice base cut) "")))
  (cond
    (empty? notices) text
    (and (empty? blocks) (pos? total)) (string/join notices "\n")
    raw text
    (empty? text) (string/join notices "\n")
    (string text "\n" (string/join notices "\n"))))

(defn format-age
  "OMP's formatAge of seconds: just now, 5m ago, 3h ago, 2d ago, 1w ago, 4mo ago, 1y ago."
  [seconds]
  (def mins (math/floor (/ seconds 60)))
  (def hours (math/floor (/ mins 60)))
  (def days (math/floor (/ hours 24)))
  (cond
    (pos? (math/floor (/ days 365))) (string (math/floor (/ days 365)) "y ago")
    (pos? (math/floor (/ days 30))) (string (math/floor (/ days 30)) "mo ago")
    (pos? (math/floor (/ days 7))) (string (math/floor (/ days 7)) "w ago")
    (pos? days) (string days "d ago")
    (pos? hours) (string hours "h ago")
    (pos? mins) (string mins "m ago")
    "just now"))

(def- directory-child-limit 12)

(defn- read-directory
  "A depth-2 listing, newest first, child directories cut to 12 entries (workspace-tree.ts)."
  [io path]
  (def listing ((io :walk) path "" "" "hd" 2 100000))
  (def prefix (let [p (display-path path)] (if (or (= p ".") (= p "")) "" (string (string/trimr p "/") "/"))))
  (def by-parent @{})
  (each e (listing :entries)
    (def rel (if (string/has-prefix? prefix (e :path)) (string/slice (e :path) (length prefix)) (e :path)))
    (def slash (last (string/find-all "/" rel)))
    (def parent (if slash (string/slice rel 0 slash) ""))
    (def node @{:name (if slash (string/slice rel (+ 1 slash)) rel) :rel rel :dir (e :dir)
                :size (e :size) :mtime (e :mtime)})
    (array/push (bucket by-parent parent) node))
  (def out @["."])
  (defn render [parent depth]
    (def all (sort (array ;(or (by-parent parent) []))
                   |(or (> ($0 :mtime) ($1 :mtime)) (and (= ($0 :mtime) ($1 :mtime)) (< ($0 :name) ($1 :name))))))
    (def limit (if (= depth 1) nil directory-child-limit))
    (def [shown dropped] (if (and limit (> (length all) limit))
                           [[;(slice all 0 (- limit 1)) (last all)] (- (length all) limit)]
                           [all 0]))
    (each [i node] (pairs shown)
      (when (and (pos? dropped) (= i (- (length shown) 1)))
        (array/push out (string (string/repeat "  " depth) "- … " dropped " more")))
      (def age (format-age (max 1 (math/floor (/ (- (listing :now) (node :mtime)) 1000)))))
      (array/push out (string (string/repeat "  " depth) "- " (node :name) (if (node :dir) "/" "")
                              (if (node :dir) "" (string " " (format-bytes (node :size)))) " " age))
      (when (and (node :dir) (< depth 2)) (render (node :rel) (+ depth 1)))))
  (render "" 1)
  (if (<= (length out) 1) "(empty directory)" (string/join out "\n")))

# ---------------------------------------------------------------------------
# read of an image file (read.ts: images go to the model as image blocks; no resizing here)

(defn- read-image
  "An image file as {:content [text image]}, nil for any other file."
  [io path]
  (when-let [image (io :image)]
    (def reply (image path))
    (unless (= reply "none")
      (def parts (string/split " " reply))
      (if (= "large" (first parts))
        (errorf "Image file too large: %s exceeds 20.0MB limit." (format-bytes (scan-number (parts 2))))
        {:content [{:type :text :text (string "Read image file [" (parts 0) "]")}
                   {:type :image :mime (parts 0) :attachment (scan-number (parts 2))}]}))))

# ---------------------------------------------------------------------------
# read of a URL (read.ts with web/fetch: reader-mode text of a page; :raw the page as sent)

(def- url-fetch-bytes (* 4 1024 1024))
(def- url-inline-image-bytes (* 300 1024))
(def- url-image-types ["image/png" "image/jpeg" "image/gif" "image/webp"])

(def- url-start (peg/compile ~(* (+ (* (+ "http" "HTTP" "Http") (? (set "sS")) ":") (* "www.")))))

(defn web-page-path?
  "Whether a read path names a web page: http(s):// (or the shell-mangled http:/) or www."
  [path]
  (truthy? (peg/match url-start path)))

(defn- split-url
  "[url selector]: a line selector is peeled only after the URL's authority (a port is no selector)."
  [path]
  (def path (if-let [[scheme rest] (peg/match ~(* (<- (* (+ "http" "HTTP" "Http") (? (set "sS")) ":")) "/" (! "/") (<- (any 1))) path)]
              (string scheme "//" rest)
              path))
  (def full (if (string/has-prefix? "www." path) (string "https://" path) path))
  (def authority-end (or (string/find "/" full (+ 3 (or (string/find "//" full) 0))) (length full)))
  (def [rest sel] (split-read-path (string/slice full authority-end)))
  [(string (string/slice full 0 authority-end) rest) sel])

(def- base64-chars "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(defn base64-encode
  "Standard padded base64 of bytes."
  [bytes]
  (def out @"")
  (def n (length bytes))
  (loop [i :range [0 n 3]]
    (def b0 (bytes i))
    (def b1 (if (< (+ i 1) n) (bytes (+ i 1)) 0))
    (def b2 (if (< (+ i 2) n) (bytes (+ i 2)) 0))
    (def v (bor (blshift b0 16) (blshift b1 8) b2))
    (buffer/push-byte out (base64-chars (band (brshift v 18) 63)) (base64-chars (band (brshift v 12) 63)))
    (buffer/push-byte out (if (< (+ i 1) n) (base64-chars (band (brshift v 6) 63)) 61))
    (buffer/push-byte out (if (< (+ i 2) n) (base64-chars (band v 63)) 61)))
  (string out))

(defn- text-like? [mime body]
  (or (string/has-prefix? "text/" mime) (string/find "json" mime) (string/find "xml" mime)
      (string/find "javascript" mime) (string/find "yaml" mime)
      (and (empty? mime) (not (string/find "\0" body)))))

(defn- url-lines-io
  "An io whose :lines serve text, for the read windows over a fetched page."
  [text]
  (def lines (string/split "\n" text))
  (def terminated (and (> (length lines) 1) (= "" (last lines))))
  (when terminated (array/pop lines))
  {:lines (fn [_ start count]
            (def from (min (length lines) (max 0 (- start 1))))
            {:total (length lines) :tag "" :terminated terminated
             :lines (slice lines from (min (length lines) (+ from (or count (length lines)))))})})

(defn- truncate-page
  "The first 300 lines (at most 50KB) of text, with a continuation notice when cut."
  [text url]
  (def lines (string/split "\n" text))
  (def shown @[])
  (var bytes 0)
  (each line lines
    (when (or (>= (length shown) default-read-lines) (> (+ bytes (length line) 1) output-limit-bytes)) (break))
    (+= bytes (+ 1 (length line)))
    (array/push shown line))
  (if (= (length shown) (length lines))
    text
    (string (string/join shown "\n") "\n\n[Showing lines 1-" (length shown) " of " (length lines)
            ". Use " url ":" (+ 1 (length shown)) "- to continue]")))

(defn read-from-url [args io]
  (def [url sel] (split-url (args :path)))
  (def parsed (parse-selector sel))
  (def raw (or (= :raw (parsed :kind)) (truthy? (parsed :raw))))
  (unless (io :fetch) (error "Reading URLs is not available here"))
  (def page ((io :fetch) url url-fetch-bytes))
  (def mime (string/ascii-lower (string/trim (first (string/split ";" (page :content-type))))))
  (def body (page :body))
  (def failed (>= (page :status) 400))
  (def notes @[])
  (when failed (array/push notes (string "HTTP " (page :status))))
  (unless (page :whole) (array/push notes (string "Response truncated at " (format-bytes url-fetch-bytes))))
  (def html (or (string/find "html" mime) (and (empty? mime) (string/find "<html" (string/ascii-lower (string/slice body 0 (min 2048 (length body))))))))
  (def [method content]
    (cond
      (and (not failed) (find |(= $ mime) url-image-types) (page :whole) (<= (length body) url-inline-image-bytes))
      ["image" nil]
      (and html (not raw))
      (let [{:title title :text text} (html->text body)]
        ["local" (string (if (and title (not (empty? title))) (string "# " title "\n\n") "") text)])
      (or html (text-like? mime body)) ["raw" body]
      ["binary" (string "[Binary content: " (if (empty? mime) "unknown" mime) ", " (format-bytes (length body)) "] " (page :final-url))]))
  (def header (string "URL: " (page :final-url) "\nContent-Type: " (if (empty? mime) "unknown" mime)
                      "\nMethod: " (if failed "failed" method) "\n"
                      (if (empty? notes) "" (string "Notes: " (string/join notes "; ") "\n"))
                      "---\n\n"))
  (if (= method "image")
    {:content [{:type :text :text (string header "Fetched image content (" mime ").")}
               {:type :image :mime mime :data (base64-encode body)}]}
    (let [text (if (and raw (not failed) (not (empty? content))) content (string header content))
          ranges (case (parsed :kind)
                   :lines (parsed :ranges)
                   :tail (let [total (length (string/split "\n" (string/trimr text "\n")))
                               start (max 1 (+ 1 (- total (parsed :count))))]
                           (merge-ranges [;(parsed :ranges) {:start start :end (max start total)}]))
                   nil)]
      (with-dyns [:omp-edit-mode :replace :omp-line-numbers nil]
        (cond
          (nil? ranges) (truncate-page text url)
          (= 1 (length ranges))
          (let [r (first ranges)]
            (read-window (url-lines-io text) url url (r :start) (when (r :end) (+ 1 (- (r :end) (r :start)))) false))
          (read-ranges (url-lines-io text) url url ranges false))))))

(defn- read-from-file [args io]
  (def [raw-path sel] (split-read-path (args :path)))
  (def path (display-path raw-path))
  (def parsed (parse-selector sel))
  (def probe ((io :lines) path 1 0))
  (if (probe :dir)
    (read-directory io path)
    (let [raw (or (= :raw (parsed :kind)) (truthy? (parsed :raw)))
          ranges (case (parsed :kind)
                   :lines (parsed :ranges)
                   :tail (let [start (max 1 (+ 1 (- (probe :total) (parsed :count))))]
                           (merge-ranges [;(parsed :ranges) {:start start :end (max start (probe :total))}]))
                   nil)]
      (def image (when (and (nil? ranges) (not raw)) (read-image io path)))
      (cond
        image image
        (nil? ranges) (read-window io path path nil nil raw)
        (= 1 (length ranges))
        (let [r (first ranges)] (read-window io path path (r :start) (when (r :end) (+ 1 (- (r :end) (r :start)))) raw))
        (read-ranges io path path ranges raw)))))

# ---------------------------------------------------------------------------
# read of a spill (spill-url.ts: spill N is local://N.log, then an optional selector)

(defn spill-url "The local:// URL of spill id." [id] (string "local://" id ".log"))

# An id as OMP spells it (no leading zeros), at most 9 digits.
(def- spill-path (peg/compile ~(* "local://" (<- (+ "0" (* (range "19") (between 0 8 :d)))) ".log" (+ -1 ":"))))

(defn- local-url? [path] (string/has-prefix? "local://" (string/ascii-lower path)))

# The read of path (with its selector) over text the host serves through the io's op:
# absent says why when the session has no such op. Not a file of the working tree:
# plain rows, no snapshot tags.
(defn- read-hosted [path op absent arg io]
  (def text (try ((or (io op) (error "unknown capability request")) arg)
              ([err] (error (if (= err "unknown capability request") absent err)))))
  (with-dyns [:omp-edit-mode :replace]
    (read-from-file {:path path} (url-lines-io text))))

(defn- read-spill [path io]
  (def [id] (or (peg/match spill-path (string/ascii-lower path))
                (errorf "Only saved outputs can be read through local:// here (local://N.log, with an optional selector): %s" path)))
  (read-hosted path :spill-read "No session - local:// unavailable" id io))

# read of a skill:// or rule:// URL (internal-urls skill-protocol.ts, rule-protocol.ts):
# the host resolves the session's skill or rule (agent/discovery.janet internal-read).
(def- internal-scheme (peg/compile ~(* (<- (+ "skill" "rule")) "://")))

(defn- read-internal [path io]
  (def [given] (split-read-path path))
  (def [scheme] (peg/match internal-scheme (string/ascii-lower given)))
  (def url (string scheme (string/slice given (length scheme))))
  (read-hosted path :internal-read (string "No skills or rules in this session - cannot read " url) url io))

(defn run-read [args io]
  (def path (string/trim (args :path)))
  (cond
    (web-page-path? (args :path)) (read-from-url args io)
    (local-url? path) (read-spill path io)
    (peg/match internal-scheme (string/ascii-lower path)) (read-internal path io)
    (read-from-file args io)))

# ---------------------------------------------------------------------------
# write (write.ts)

(defn run-write [args io]
  (def path (display-path (args :path)))
  (def content (args :content))
  (def existing (try ((io :lines) path 1 1) ([_] nil)))
  (def first-line (get-in existing [:lines 0] ""))
  (def crlf (and existing (not (existing :dir)) (string/has-suffix? "\r" first-line) (pos? (existing :total))
                 (or (> (existing :total) 1) (existing :terminated))
                 (string/find "\n" content) (not (string/find "\r" content))))
  (def bom (and existing (string/has-prefix? "\xEF\xBB\xBF" first-line) (not (empty? content))
                (not (string/has-prefix? "\xEF\xBB\xBF" content))))
  (def text (string (if bom "\xEF\xBB\xBF" "") (if crlf (string/replace-all "\n" "\r\n" content) content)))
  ((io :write) path text)
  (def kept (filter identity [(when crlf "CRLF line endings") (when bom "UTF-8 BOM")]))
  (string/join
    (filter identity
            [(when (hashline?) (hashline-header io path (native/hashline-tag text)))
             (string "Successfully wrote " (length text) " bytes to " path)
             (unless (empty? kept) (string "Note: kept the replaced file's " (string/join kept " and ") "."))])
    "\n"))

# ---------------------------------------------------------------------------
# Edit support: line endings, the post-edit preview (crates/edit text.rs, diff_string.rs,
# crates/diff: jsdiff's line diff)

(defn- file-text
  "A file for editing: {:text LF text without BOM :crlf b :bom b :tag t}."
  [io path]
  (def file (try ((io :lines) path 1 nil)
              ([err] (if (= err "no such file or directory") (errorf "File not found: %s" path) (error err)))))
  (when (file :dir) (errorf "%s is a directory" path))
  (def raw (file :text))
  (def bom (string/has-prefix? "\xEF\xBB\xBF" raw))
  (def body (if bom (string/slice raw 3) raw))
  (def lf (string/find "\n" body))
  (def crlf (and lf (pos? lf) (= (chr "\r") (body (- lf 1)))))
  {:text (string/replace-all "\r\n" "\n" body) :crlf crlf :bom bom :tag (file :tag)})

(defn- file-bytes [file text]
  (string (if (file :bom) "\xEF\xBB\xBF" "") (if (file :crlf) (string/replace-all "\n" "\r\n" text) text)))

# Syntax rules of the edit tool (crates/ast block.rs) over the parse tree near the lines
# asked about (io :syntax, the "syntax" capability; treesitter.odin owns the grammars): the
# block a hashline `N*` locator names, and the boundary lines an edit preview shows.

(def- max-syntax-source (* 4 1024 1024)) # past this a preview uses the bracket scan

(defn- syntax-tree
  "The nodes of text's parse tree on the line spans [[start end] ...], in tree order (the
  root first; :parent and :children linked), or nil when path's language has no grammar."
  [io path text spans]
  (when-let [syntax (and io (io :syntax))]
    (def reply (syntax path text (string/join (map (fn [[s e]] (string s "-" e)) spans) " ")))
    (unless (= reply "none")
      (def nodes (seq [[parent named extra err kind fields sb eb sr sc er ec] :in (json-decode reply)]
                   @{:parent parent :named named :extra extra :error err :kind kind
                     :fields (string/split " " fields) :sb sb :eb eb :sr sr :sc sc :er er :ec ec :children @[]}))
      (each n nodes
        (when (>= (n :parent) 0)
          (def parent (nodes (n :parent)))
          (put n :at (length (parent :children)))
          (array/push (parent :children) n)
          (put n :parent parent)))
      (put (nodes 0) :parent nil)
      nodes)))

(defn- node-start [n] (+ 1 (n :sr)))
(defn- node-end
  "The last line holding a byte of n: an end at column 0 belongs to the line before."
  [n]
  (+ 1 (if (or (pos? (n :ec)) (zero? (n :er))) (n :er) (- (n :er) 1))))

(defn- named-siblings
  "n's named siblings after it (step 1) or before it (step -1), nearest first."
  [n step]
  (if-let [parent (n :parent)]
    (let [kids (parent :children)]
      (filter |($ :named) (if (pos? step) (slice kids (+ 1 (n :at))) (reverse (slice kids 0 (n :at))))))
    @[]))

(defn- doc-comment?
  "A comment with a doc marker: `///` (not `////`, `/// <…>` or `///<`) or `/** */` (not
  `/**/` or `/***`)."
  [n text]
  (def t (string/slice text (n :sb) (n :eb)))
  (and (n :extra) (string/find "comment" (n :kind))
       (or (and (string/has-prefix? "///" t) (not (string/has-prefix? "////" t))
                (not (string/has-prefix? "<" (string/triml (string/slice t 3) " \t\n\r\v\f"))))
           (and (string/has-prefix? "/**" t) (not (string/has-prefix? "/**/" t)) (not (string/has-prefix? "/***" t))))))

(defn- first-doc-comment? [n text]
  (var below n)
  (var first true)
  (var done false)
  (each prev (named-siblings n -1)
    (unless done
      (cond
        (or (not (prev :extra)) (< (+ 1 (node-end prev)) (node-start below))) (set done true)
        (doc-comment? prev text) (do (set first false) (set done true))
        (set below prev))))
  first)

(defn- documented-item-end
  "The end of the declaration below the comment run a doc comment opens (its own end when a
  blank line or the container's end comes first); nil when that declaration has an error."
  [n]
  (var above n)
  (var result [(node-end n)])
  (var done false)
  (each next (named-siblings n 1)
    (unless done
      (cond
        (> (node-start next) (+ 1 (node-end above))) (set done true)
        (not (next :extra)) (do (set done true) (set result (unless (next :error) [(node-end next)])))
        (set above next))))
  (first result))

(defn- outer-attribute?
  "A Rust outer attribute: `#[...]`, or a comment with an outer doc marker."
  [n]
  (or (= "attribute_item" (n :kind)) (and (n :extra) (has-value? (n :fields) "outer"))))

(defn- block-end
  "The last line of the block n opens: n's own, or the annotated item's when n is the first
  outer attribute (Rust) or the first doc comment of a run above a declaration; nil when
  that item has an error."
  [n text]
  (cond
    (not (outer-attribute? n))
    (if (and (doc-comment? n text) (first-doc-comment? n text)) (documented-item-end n) (node-end n))
    (let [before (find |(or (outer-attribute? $) (not ($ :extra))) (named-siblings n -1))]
      (and before (outer-attribute? before)))
    (node-start n)
    (do
      (var result [(node-start n)])
      (var done false)
      (each next (named-siblings n 1)
        (unless done
          (cond
            (next :error) (do (set done true) (set result nil))
            (and (not (next :extra)) (not= "attribute_item" (next :kind))) (do (set done true) (set result [(node-end next)])))))
      (first result))))

(def- statement-sequences
  (tabseq [k :in ["statement_list" "block" "body_statement" "statements" "body" "indented_block"
                  "block_mapping" "block_sequence" "import_list" "hash_literal_body"]] k true))

(defn- statement-sequence?
  "A statement-sequence container (Go statement_list, Python block, …) that n merely opens:
  climbing into it would swallow the following sibling statements."
  [parent n]
  (when (and (statement-sequences (parent :kind)) (= (parent :sb) (n :sb)))
    (def after (named-siblings n 1))
    (def next (find |(not ($ :extra)) after))
    (if (nil? next)
      (truthy? (first after))
      (and (> (next :sr) (n :er)) (= (next :sc) (n :sc))))))

(defn- block-at
  "[start end] of the outermost named node beginning on line (1-based), short of the root
  (block.rs resolve_block); nil when no block begins there."
  [nodes text lines line]
  (when (<= 1 line (length lines))
    (def row (- line 1))
    (when-let [col (find-index |(not (or (= $ (chr " ")) (= $ (chr "\t")))) (lines row))]
      # The deepest named node holding the line's first character (tree-sitter's
      # named_descendant_for_point_range), else the root.
      (def root (nodes 0))
      (var leaf root)
      (var node root)
      (while node
        (set node (find |(and (or (< ($ :sr) row) (and (= ($ :sr) row) (<= ($ :sc) col)))
                              (or (> ($ :er) row) (and (= ($ :er) row) (> ($ :ec) col))))
                        (node :children)))
        (when (and node (node :named)) (set leaf node)))
      (when (= row (leaf :sr))
        (var n leaf)
        (var climbing true)
        (while climbing
          (def parent (n :parent))
          (if (or (nil? parent) (= parent root) (not= row (parent :sr)) (statement-sequence? parent n))
            (set climbing false)
            (set n parent)))
        (unless (n :error)
          (when-let [end (block-end n text)] @[(node-start n) end]))))))

(defn syntax-blocks
  "For each of lines (1-based), [start end] of the block beginning on it, or nil; nil
  instead when path's language has no grammar (or io no :syntax)."
  [io path text lines]
  (def text-lines (string/split "\n" text))
  (def asked (distinct (filter |(<= 1 $ (length text-lines)) lines)))
  (when-let [nodes (syntax-tree io path text (map |[$ $] asked))]
    (map |(block-at nodes text text-lines $) lines)))

(defn syntax-bounds
  "The off-window boundary lines of the multi-line named nodes crossing the visible line
  spans [[start end] ...]: of each with one end line visible and the other not, that
  other (block.rs collect_boundaries), sorted; nil when path's language has no grammar,
  the text is too large or does not parse cleanly."
  [io path text spans]
  (when (<= (length text) max-syntax-source)
    (when-let [nodes (syntax-tree io path text spans)]
      (unless ((first nodes) :error)
        (defn visible? [line] (some (fn [[s e]] (<= s line e)) spans))
        (def found @{})
        (each n (slice nodes 1)
          (def start (node-start n))
          (def end (node-end n))
          (when (and (n :named) (> end start) (some (fn [[s e]] (and (<= s (+ 1 (n :er))) (>= e start))) spans))
            (def [sv ev] [(visible? start) (visible? end)])
            (cond (and sv (not ev)) (put found end true)
                  (and ev (not sv)) (put found start true))))
        (sort (keys found))))))

(defn- line-tokens
  "jsdiff's line tokens: each line with its \"\\n\"."
  [text]
  (def tokens @[])
  (var start 0)
  (while (< start (length text))
    (def nl (string/find "\n" text start))
    (def end (if nl (+ nl 1) (length text)))
    (array/push tokens (string/slice text start end))
    (set start end))
  tokens)

(def- max-diff-steps 250000)

(defn diff-runs
  "jsdiff's Myers diff (crates/diff myers_diff_within): [{:count :added :removed}] runs in
  order, with jsdiff's tie-breaking and run coalescing; nil past steps diagonal steps."
  [old new &opt steps]
  (var steps (or steps math/inf))
  (def old-len (length old))
  (def new-len (length new))
  # A path is [old-pos last-component]; a component is [count prev kind].
  (defn extract [path diagonal]
    (var old-pos (path 0))
    (var new-pos (- old-pos diagonal))
    (var common 0)
    (while (and (< (+ new-pos 1) new-len) (< (+ old-pos 1) old-len) (= (old (+ old-pos 1)) (new (+ new-pos 1))))
      (++ new-pos) (++ old-pos) (++ common))
    [[old-pos (if (pos? common) [common (path 1) :same] (path 1))] new-pos])
  (defn add [path kind inc]
    (def last-c (path 1))
    [(+ (path 0) inc) (if (and last-c (= kind (last-c 2))) [(+ 1 (last-c 0)) (last-c 1) kind] [1 last-c kind])])
  (defn runs [component]
    (def out @[])
    (var c component)
    (while c
      (array/push out {:count (c 0) :added (= :added (c 2)) :removed (= :removed (c 2))})
      (set c (c 1)))
    (reverse out))
  (def [seed seed-new] (extract [-1 nil] 0))
  (if (and (>= (+ (seed 0) 1) old-len) (>= (+ seed-new 1) new-len))
    (runs (seed 1))
    (do
      (def best @{0 seed})
      (var min-diagonal math/-inf)
      (var max-diagonal math/inf)
      (var result nil)
      (var edit-length 1)
      (while (and (nil? result) (<= edit-length (+ old-len new-len)))
        (var diagonal (max min-diagonal (- edit-length)))
        (while (and (nil? result) (<= diagonal (min max-diagonal edit-length)))
          (when (neg? (-- steps)) (set edit-length math/inf) (break))
          (def remove-path (best (- diagonal 1)))
          (put best (- diagonal 1) nil)
          (def add-path (best (+ diagonal 1)))
          (def can-add (and add-path (<= 0 (- (add-path 0) diagonal)) (< (- (add-path 0) diagonal) new-len)))
          (def can-remove (and remove-path (< (+ (remove-path 0) 1) old-len)))
          (if (not (or can-add can-remove))
            (put best diagonal nil)
            (let [base (if (or (not can-remove) (and can-add (< (remove-path 0) (add-path 0))))
                         (add add-path :added 0)
                         (add remove-path :removed 1))
                  [path new-pos] (extract base diagonal)]
              (if (and (>= (+ (path 0) 1) old-len) (>= (+ new-pos 1) new-len))
                (set result (runs (path 1)))
                (do
                  (when (>= (+ (path 0) 1) old-len) (set max-diagonal (min max-diagonal (- diagonal 1))))
                  (when (>= (+ new-pos 1) new-len) (set min-diagonal (max min-diagonal (+ diagonal 1))))
                  (put best diagonal path)))))
          (+= diagonal 2))
        (++ edit-length))
      result)))

# Numbered diff rows: [:add n text] (new numbering), [:del n text] and [:ctx n text] (old
# numbering), and :gap.
(defn- source-line [row] (when (and (tuple? row) (not= :add (row 0))) (row 1)))
(defn- change-row? [row] (and (tuple? row) (not= :ctx (row 0))))

(defn- lexical-bracket-context
  "Matching brackets of visible lines that lie outside the window (diff_string.rs
  lexical_bracket_context): [[line text]]."
  [lines visible]
  (def context @{})
  (def stack @[])
  (var mode :code)
  (var escaped false)
  (eachp [index line] lines
    (def n (+ index 1))
    (def shown (visible n))
    (var j 0)
    (var done false)
    (while (and (not done) (< j (length line)))
      (def c (line j)) # openers ( [ { are 40 91 123
      (def next (get line (+ j 1)))
      (++ j)
      (cond
        (= mode :block) (when (and (= c (chr "*")) (= next (chr "/"))) (set mode :code) (++ j))
        (one-of? mode [:single :double :template])
        (cond
          escaped (set escaped false)
          (= c (chr "\\")) (set escaped true)
          (or (and (= mode :single) (= c (chr "'"))) (and (= mode :double) (= c (chr `"`)))
              (and (= mode :template) (= c (chr "`"))))
          (set mode :code))
        (and (= c (chr "/")) (= next (chr "/"))) (set done true)
        (and (= c (chr "/")) (= next (chr "*"))) (do (set mode :block) (++ j))
        (and (= c (chr "#")) (all |(or (= $ 32) (= $ 9)) (string/slice line 0 (- j 1)))) (set done true)
        (= c (chr "'")) (do (set mode :single) (set escaped false))
        (= c (chr `"`)) (do (set mode :double) (set escaped false))
        (= c (chr "`")) (do (set mode :template) (set escaped false))
        (index-of c [40 91 123]) (array/push stack {:opener c :line n :text line :shown shown})
        (when-let [opener ({(chr ")") (chr "(") (chr "]") (chr "[") (chr "}") (chr "{")} c)]
          (var at nil)
          (loop [k :down-to [(- (length stack) 1) 0] :while (nil? at)]
            (when (= opener ((stack k) :opener)) (set at k)))
          (when at
            (def matched (stack at))
            (array/remove stack at (- (length stack) at))
            (when (and shown (not (matched :shown))) (put context (matched :line) (matched :text)))
            (when (and (matched :shown) (not shown)) (put context n line))))))
    (when (one-of? mode [:single :double]) (set mode :code) (set escaped false)))
  (each n (keys visible) (put context n nil))
  (map |[$ (context $)] (sort (keys context))))

(defn- block-context-lines
  "Off-window boundary lines of the blocks that cross the visible window (diff_string.rs
  find_block_context_lines): tree-sitter boundaries when the file's grammar parses it,
  else the lexical bracket scan."
  [io path lines visible-list]
  (def visible (tabseq [n :in visible-list] n true))
  (if (or (empty? visible) (and (not (empty? lines)) (>= (length visible) (length lines))))
    []
    (let [spans @[]]
      (each n (sort (keys visible))
        (if (and (not (empty? spans)) (<= n (+ 1 ((last spans) 1))))
          (put (last spans) 1 n)
          (array/push spans @[n n])))
      (if-let [found (and path (syntax-bounds io path (string/join lines "\n") spans))]
        (seq [n :in found :unless (visible n)] [n (get lines (- n 1) "")])
        (lexical-bracket-context lines visible)))))

(defn- insert-context-rows [rows context]
  (each [n text] context
    (def row [:ctx n text])
    (unless (find |(deep= $ row) rows)
      (var at (length rows))
      (var previous nil)
      (var next nil)
      (loop [[i candidate] :pairs rows :while (nil? next)]
        (when-let [line (source-line candidate)]
          (if (< line n) (set previous line) (do (set next line) (set at i)))))
      (def chunk @[])
      (when (and previous (> n (+ previous 1))) (array/push chunk :gap))
      (array/push chunk row)
      (when (and next (> next (+ n 1))) (array/push chunk :gap))
      # Not between a change's rows.
      (var start at)
      (while (and (> start 0) (change-row? (rows (- start 1)))) (-- start))
      (var end at)
      (while (and (< end (length rows)) (change-row? (rows end))) (++ end))
      (array/insert rows (if (and (> at start) (< at end)) end at) ;chunk))))

(defn- normalize-gaps
  "Gap rows stay only between rows whose source lines are not adjacent, never doubled."
  [rows]
  (def out @[])
  (eachp [i row] rows
    (cond
      (not= row :gap) (array/push out row)
      (or (empty? out) (= :gap (last out))) nil
      (let [before (some source-line (reverse out))
            after (some source-line (slice rows (+ i 1)))]
        (when (and before after (> after (+ before 1))) (array/push out :gap)))))
  out)

(defn- numbered-diff
  "OMP's numbered diff rows (diff_string.rs LineDiff::numbered) with 2 context lines and
  enclosing-block boundary rows."
  [io path old-text new-text]
  (def context-lines 2)
  (def old-tokens (line-tokens old-text))
  (def new-tokens (line-tokens new-text))
  (defn strip [token] (if (string/has-suffix? "\n" token) (string/slice token 0 -2) token))
  (def old-rows (map strip old-tokens))
  (def new-rows (map strip new-tokens))
  # A diff past the step budget (a wholesale rewrite of a long file) is shown as the
  # common head and tail around one removed and one added run.
  (def runs
    (or (diff-runs old-tokens new-tokens max-diff-steps)
        (let [n (length old-tokens) m (length new-tokens)
              head (do (var p 0) (while (and (< p n) (< p m) (= (old-tokens p) (new-tokens p))) (++ p)) p)
              tail (do (var q 0) (while (and (< q (- n head)) (< q (- m head)) (= (old-tokens (- n q 1)) (new-tokens (- m q 1)))) (++ q)) q)]
          (filter |(pos? ($ :count))
                  [{:count head} {:count (- n head tail) :removed true} {:count (- m head tail) :added true} {:count tail}]))))
  (def rows @[])
  (var old-line 1)
  (var new-line 1)
  (var old-pos 0)
  (var new-pos 0)
  (var last-change false)
  (eachp [index run] runs
    (def count (run :count))
    (def raw (if (run :removed)
               (do (+= old-pos count) (slice old-rows (- old-pos count) old-pos))
               (do (+= new-pos count) (unless (run :added) (+= old-pos count)) (slice new-rows (- new-pos count) new-pos))))
    (if (or (run :added) (run :removed))
      (do
        (each line raw
          (if (run :added)
            (do (array/push rows [:add new-line line]) (++ new-line))
            (do (array/push rows [:del old-line line]) (++ old-line))))
        (set last-change true))
      (let [next (get runs (+ index 1))
            next-change (and next (or (next :added) (next :removed)))
            n (length raw)]
        (if (or last-change next-change)
          (let [[leading middle trailing shown]
                (cond
                  (and last-change next-change)
                  (if (> n (* 2 context-lines))
                    [0 (- n (* 2 context-lines)) 0 [;(slice raw 0 context-lines) ;(slice raw (- n context-lines))]]
                    [0 0 0 raw])
                  next-change (let [skip (max 0 (- n context-lines))] [skip 0 0 (slice raw skip)])
                  [0 0 (max 0 (- n context-lines)) (slice raw 0 (min n context-lines))])
                first-chunk (if (pos? middle) context-lines (length shown))]
            (+= old-line leading)
            (+= new-line leading)
            (each line (slice shown 0 first-chunk)
              (array/push rows [:ctx old-line line]) (++ old-line) (++ new-line))
            (when (pos? middle)
              (+= old-line middle)
              (+= new-line middle)
              (each line (slice shown first-chunk)
                (array/push rows [:ctx old-line line]) (++ old-line) (++ new-line)))
            (+= old-line trailing)
            (+= new-line trailing))
          (do (+= old-line n) (+= new-line n)))
        (set last-change false))))
  # Boundary rows of the blocks the visible rows cross, from the old and the new text.
  (def old-visible @[])
  (def new-visible @[])
  (def changes @[])
  (var offset 0)
  (each [kind n] rows
    (case kind
      :del (do (array/push old-visible n) (array/push changes [(+ n offset) -1]) (-- offset))
      :add (do (array/push new-visible n) (array/push changes [n 1]) (++ offset))
      :ctx (do (array/push old-visible n) (when (>= (+ n offset) 0) (array/push new-visible (+ n offset))))))
  (defn to-old [n] (- n (sum (seq [[at delta] :in changes :when (<= at n)] delta))))
  (def context @{})
  (each [n text] (block-context-lines io path (string/split "\n" old-text) old-visible) (put context n text))
  (each [n text] (block-context-lines io path (string/split "\n" new-text) new-visible)
    (def old-n (to-old n))
    (when (and (>= old-n 0) (nil? (context old-n))) (put context old-n text)))
  (insert-context-rows rows (map |[$ (context $)] (sort (keys context))))
  (normalize-gaps rows))

(defn edit-preview
  "OMP's compact post-edit preview (diff_string.rs build_compact_diff_preview): the numbered
  diff's context and added rows as `N:text` in the new file's numbering, long added runs
  collapsed, … where rows are skipped. path selects the grammar for block context rows;
  io's :syntax answers (none: the lexical bracket scan)."
  [old-text new-text &opt path io]
  (def out @[])
  (defn emit [line]
    (unless (and (= line "…") (or (empty? out) (= "…" (last out)))) (array/push out line)))
  (def run @[])
  (defn flush []
    (if (<= (length run) (+ 1 (* 2 added-run-context)))
      (each line run (emit line))
      (do (each line (slice run 0 added-run-context) (emit line))
        (emit "…")
        (each line (slice run (- (length run) added-run-context)) (emit line))))
    (array/clear run))
  (var added 0)
  (var removed 0)
  (each row (numbered-diff io path old-text new-text)
    (match row
      [:add n text] (do (++ added) (array/push run (string n ":" text)))
      [:del] (do (flush) (++ removed))
      [:ctx n text] (do (flush) (emit (string (+ n added (- removed)) ":" text)))
      _ (do (flush) (emit "…"))))
  (flush)
  (while (= "…" (last out)) (array/pop out))
  (string/join out "\n"))

# ---------------------------------------------------------------------------
# edit, replace mode (crates/edit fuzzy.rs, text.rs, modes/replace.rs)

(def- js-space " \t\n\v\f\r")
(defn- js-trim [s] (string/trim s js-space))

(defn- leading-ws [line]
  (var n 0)
  (while (and (< n (length line)) (or (= (line n) 32) (= (line n) 9))) (++ n))
  n)

(defn- non-empty? [line] (not (empty? (js-trim line))))

(def- fuzzy-folds
  (peg/compile
    ~(% (any (+ (/ (+ "\"" "„" "‟" "«" "»") "\"")
               (/ (+ "'" "‚" "‛" "`" "´") "'")
               (/ (+ "‐" "‑" "‒" "–" "—" "−") "-")
               (/ (some (set " \t")) " ")
               (<- 1))))))

(defn normalize-for-fuzzy
  "A line for fuzzy comparison: trimmed, quotes and dashes folded, blank runs collapsed."
  [line]
  (def trimmed (js-trim line))
  (if (empty? trimmed) "" (first (peg/match fuzzy-folds trimmed))))

(defn- relative-depths [indents nonempty]
  (def present (seq [[i n] :pairs indents :when (nonempty i)] n))
  (def low (if (empty? present) 0 (min ;present)))
  (def steps (filter pos? (map |(- $ low) present)))
  (def unit (if (empty? steps) 1 (min ;steps)))
  (seq [[i n] :pairs indents] (if (nonempty i) (math/round (/ (- n low) unit)) 0)))

(defn- normalized-window [texts indents nonempty depth]
  (def depths (when depth (relative-depths indents nonempty)))
  (seq [[i text] :pairs texts] (string (if depths (depths i) "") "|" text)))

(defn- overlaps? [start end excluded]
  (some |(and (< start ($ 1)) (> end ($ 0))) excluded))

(defn- best-fuzzy-core [lines target offsets threshold depth excluded]
  (def n (length (target :texts)))
  (def want (normalized-window (target :texts) (target :indents) (target :nonempty) depth))
  (var best nil)
  (var best-score -1)
  (var second -1)
  (var above 0)
  (for start 0 (+ 1 (- (length (lines :raw)) n))
    (def start-index (offsets start))
    (def end-line (+ start n -1))
    (def end-index (max (+ (offsets end-line) (length ((lines :raw) end-line))) (+ start-index 1)))
    (unless (overlaps? start-index end-index excluded)
      (def window (normalized-window (slice (lines :texts) start (+ start n)) (slice (lines :indents) start (+ start n))
                                     (slice (lines :nonempty) start (+ start n)) depth))
      (var sum 0)
      (for i 0 n (+= sum (native/similarity (want i) (window i))))
      (def score (/ sum n))
      (when (>= score threshold) (++ above))
      (cond
        (> score best-score)
        (do (set second best-score) (set best-score score)
          (set best {:text (string/join (slice (lines :raw) start (+ start n)) "\n") :index start-index
                     :line (+ 1 start) :confidence score}))
        (> score second) (set second score))))
  {:best best :above above :second second})

(defn- line-profile [lines]
  {:raw lines :texts (map normalize-for-fuzzy lines) :indents (map leading-ws lines)
   :nonempty (map non-empty? lines)})

(defn- best-fuzzy [content target threshold excluded]
  (def content-lines (string/split "\n" content))
  (def target-lines (string/split "\n" target))
  (if (or (empty? target) (> (length target-lines) (length content-lines)))
    {:above 0 :second 0}
    (do
      (def offsets @[])
      (var at 0)
      (each line content-lines (array/push offsets at) (+= at (+ 1 (length line))))
      (def lines (line-profile content-lines))
      (def wanted (line-profile target-lines))
      (def result (best-fuzzy-core lines wanted offsets threshold true excluded))
      (def best (result :best))
      (if (and best (< (best :confidence) threshold) (>= (best :confidence) fallback-threshold))
        (let [without (best-fuzzy-core lines wanted offsets threshold false excluded)]
          (if (and (without :best) (> (get-in without [:best :confidence]) (best :confidence))) without result))
        result))))

(defn- preview-window [lines center]
  (def start (max 0 (- center 5)))
  (def end (min (length lines) (+ center 6)))
  (string/join
    (seq [i :range [start end]]
      (def line (lines i))
      (string "  " (+ i 1) " | " (if (> (char-count line) 80) (string (string/slice line 0 (chars-before line 79)) "…") line)))
    "\n"))

(defn- exact-matches [content target excluded]
  (def found @[])
  (var at 0)
  (while (def index (string/find target content at))
    (unless (overlaps? index (+ index (length target)) excluded) (array/push found index))
    (set at (+ index (max 1 (length target)))))
  found)

(defn- line-at [content index] (+ 1 (length (string/find-all "\n" (string/slice content 0 index)))))

(defn- find-match [content target threshold excluded]
  (def exact (exact-matches content target excluded))
  (cond
    (> (length exact) 1)
    (let [lines (string/split "\n" content)
          recorded (take 5 exact)]
      {:occurrences (length exact)
       :previews (map |(preview-window lines (- (line-at content $) 1)) recorded)})
    (= 1 (length exact))
    {:matched {:text target :index (first exact) :line (line-at content (first exact)) :confidence 1}}
    (let [result (best-fuzzy content target threshold excluded)
          best (result :best)]
      (cond
        (nil? best) {}
        (and (>= (best :confidence) threshold) (= 1 (result :above))) {:matched best :closest best}
        (and (>= (best :confidence) threshold) (> (result :above) 1)
             (>= (best :confidence) dominant-min-confidence)
             (>= (- (best :confidence) (result :second)) dominant-delta))
        {:matched best :closest best :fuzzy-matches (result :above)}
        {:closest best :fuzzy-matches (result :above)}))))

(defn- indent-profile [text]
  (def lines (string/split "\n" text))
  (var char nil)
  (var space-only true)
  (var tab-only true)
  (var mixed false)
  (def counts @[])
  (each line lines
    (when (non-empty? line)
      (def indent (string/slice line 0 (leading-ws line)))
      (array/push counts (length indent))
      (def has-space (string/find " " indent))
      (def has-tab (string/find "\t" indent))
      (when has-space (set tab-only false))
      (when has-tab (set space-only false))
      (when (and has-space has-tab) (set mixed true))
      (when (pos? (length indent))
        (def c (indent 0))
        (cond (nil? char) (set char c) (not= char c) (set mixed true)))))
  (def nonempty (length counts))
  (defn gcd [a b] (if (zero? b) a (gcd b (% a b))))
  (def unit (cond
              (and space-only (pos? nonempty)) (reduce |(if (zero? $1) $0 (if (zero? $0) $1 (gcd $0 $1))) 0 counts)
              (and tab-only (pos? nonempty)) 1
              0))
  {:lines lines :char char :space-only space-only :tab-only tab-only :mixed mixed :unit unit :nonempty nonempty})

(defn adjust-indentation
  "new re-indented by the uniform indentation change between old and the matched actual text."
  [old actual new]
  (def old-lines (string/split "\n" old))
  (def new-lines (string/split "\n" new))
  (if (or (= old actual)
          (and (= (length old-lines) (length new-lines))
               (all |(= (js-trim $0) (js-trim $1)) old-lines new-lines)))
    new
    (let [o (indent-profile old) a (indent-profile actual) n (indent-profile new)]
      (cond
        (or (zero? (o :nonempty)) (zero? (a :nonempty)) (zero? (n :nonempty))) new
        (or (o :mixed) (a :mixed) (n :mixed)) new
        (and (o :char) (a :char) (not= (o :char) (a :char)))
        # Tabs authored, spaces in the file: tabs become the file's unit of spaces.
        (if (and (a :space-only) (o :tab-only) (n :tab-only) (pos? (a :unit))
                 (all (fn [ol al] (or (not (non-empty? ol)) (not (non-empty? al)) (zero? (leading-ws ol))
                                      (= (leading-ws al) (* (leading-ws ol) (a :unit)))))
                      (o :lines) (a :lines)))
          (string/join (seq [line :in new-lines]
                         (def lead (string/slice line 0 (leading-ws line)))
                         (if (and (non-empty? line) (string/find "\t" lead) (not (string/find " " lead)))
                           (string (string/repeat " " (* (length lead) (a :unit))) (string/slice line (length lead)))
                           line))
                       "\n")
          new)
        (do
          (var delta nil)
          (var uniform true)
          (each [ol al] (map tuple (o :lines) (a :lines))
            (when (and (non-empty? ol) (non-empty? al))
              (def d (- (leading-ws al) (leading-ws ol)))
              (cond (nil? delta) (set delta d) (not= delta d) (set uniform false))))
          (cond
            (or (not uniform) (nil? delta) (zero? delta)) new
            (and (n :char) (a :char) (not= (n :char) (a :char))) new
            (let [c (string/from-bytes (or (a :char) (o :char) 32))]
              (string/join
                (seq [line :in new-lines]
                  (cond
                    (not (non-empty? line)) line
                    (pos? delta) (string (string/repeat c delta) line)
                    (string/slice line (min (- delta) (leading-ws line)))))
                "\n"))))))))

(defn- first-different [a b]
  (var found nil)
  (for i 0 (max (length a) (length b))
    (def x (get a i ""))
    (def y (get b i ""))
    (when (not= x y) (set found [x y]) (break)))
  (or found [(get a 0 "") (get b 0 "")]))

(defn- match-error [path search closest fuzzy-matches]
  (if (nil? closest)
    (string "Could not find a close enough match in " path ".")
    (let [[old new] (first-different (string/split "\n" search) (string/split "\n" (closest :text)))]
      (string "Could not find a close enough match in " path ".\n\nClosest match ("
              (math/round (* 100 (closest :confidence))) "% similar) at line " (closest :line) ":\n  - "
              old "\n  + " new "\n"
              (if (and fuzzy-matches (> fuzzy-matches 1))
                (string "Found " fuzzy-matches " high-confidence matches. Provide more context to make it unique.")
                (string "Closest match was below the " (math/round (* 100 fuzzy-threshold)) "% similarity threshold."))))))

(defn- occurrence-error [path outcome]
  (def n (outcome :occurrences))
  (string "Found " n " occurrences in " path (if (> n 5) (string " (showing first 5 of " n ")") "") ":\n\n"
          (string/join (outcome :previews) "\n\n") "\n\nAdd more context lines to disambiguate."))

(defn replace-text
  "content with old replaced by new (exact first, then fuzzy line windows); raises OMP's
  error text when it cannot."
  [content old new replace-all path]
  (when (empty? old) (error "old_string must not be empty."))
  (def content (string/replace-all "\r\n" "\n" content))
  (def old (string/replace-all "\r\n" "\n" old))
  (def new (string/replace-all "\r\n" "\n" new))
  (defn missed [outcome]
    (if (and (outcome :occurrences) (> (outcome :occurrences) 1))
      (error (occurrence-error path outcome))
      (error (match-error path old (outcome :closest) (outcome :fuzzy-matches)))))
  (if replace-all
    (if (string/find old content)
      (string/replace-all old new content)
      (do
        (def replacements @[])
        (forever
          (def outcome (find-match content old fuzzy-threshold (map |[($ :start) ($ :end)] replacements)))
          (def use-closest (and (outcome :closest) (>= (get-in outcome [:closest :confidence]) fuzzy-threshold)
                                (or (nil? (outcome :fuzzy-matches)) (<= (outcome :fuzzy-matches) 1))))
          (def matched (or (outcome :matched) (when use-closest (outcome :closest))))
          (def adjusted (when matched (adjust-indentation old (matched :text) new)))
          (when (or (nil? matched) (= adjusted (matched :text)))
            (when (empty? replacements) (missed outcome))
            (break))
          (array/push replacements {:start (matched :index) :end (+ (matched :index) (max 1 (length (matched :text))))
                                    :text adjusted}))
        (sort-by |($ :start) replacements)
        (def out @"")
        (var at 0)
        (each r replacements
          (buffer/push out (string/slice content at (r :start)) (r :text))
          (set at (r :end)))
        (buffer/push out (string/slice content (min at (length content))))
        (string out)))
    (let [outcome (find-match content old fuzzy-threshold [])
          matched (outcome :matched)]
      (unless (and matched (or (nil? (outcome :occurrences)) (<= (outcome :occurrences) 1))) (missed outcome))
      (def adjusted (adjust-indentation old (matched :text) new))
      (string (string/slice content 0 (matched :index)) adjusted
              (string/slice content (+ (matched :index) (length (matched :text))))))))

(defn- edit-replace [args io]
  (def path (display-path (args :path)))
  (when (empty? (args :old_string)) (error "old_string must not be empty."))
  (def file (file-text io path))
  (def after (replace-text (file :text) (args :old_string) (args :new_string) (args :replace_all) path))
  (when (= after (file :text)) (errorf "Edits to %s resulted in no changes being made." path))
  ((io :write) path (file-bytes file after))
  (string/join (filter |(not (empty? $)) [(string "[" path "]") (edit-preview (file :text) after path io)]) "\n"))

# ---------------------------------------------------------------------------
# edit, hashline mode (crates/edit modes/hashline): [PATH#TAG] sections of PUT/CUT ops on
# the tagged snapshot's line numbers. Block locators (`N*`) resolve to the syntactic block
# beginning on line N (tree-sitter, the "syntax" capability); `CUT … @name` captures lines
# into a register a bodyless `PUT … @name` pastes (anonymous: colonless `CUT`/`PUT`).
# Named registers persist in io's :registers across calls. REM and MV are refused.

(def- file-ops-unavailable "`REM` and `MV` are not available here; use bash to delete or move files.")
(def- minus-row-rejected
  "`-` rows are not valid; the range already names the lines being changed. For Markdown bullets or other literal `-` lines, prefix the literal row with `+`: `+- item`.")
(def- empty-insert
  "`PUT <N:` / `PUT >N:` promises body rows and got none. Write `+TEXT` rows, or drop the `:` to paste a register (`PUT >N` = anonymous, `PUT >N @name` = named).")
(def- cut-takes-no-body
  "`CUT` deletes (and captures) the named lines and takes no body rows. To write new content, use `PUT N.=M:` with `+TEXT` rows.")
(def- colon-on-register-put
  "`PUT … @name` pastes the register and never takes `:` — the colon promises body rows. Drop the colon (`PUT >40 @name`), or drop `@name` and write `+TEXT` body rows.")
(def- register-put-takes-no-body
  "A register `PUT` pastes captured lines and takes no `+` body rows. To write literal text, drop the `@name` and use `PUT …:` with body rows.")
(def- colonless-put-takes-no-body
  "`PUT` without `:` is clipboard-backed and takes no body rows. Add `:` after the locator to write literal content (`PUT >40:` then `+TEXT` rows).")
(def- colonless-span-put
  "Colonless `PUT` is clipboard-backed, and span targets need a named register (`PUT 5.=9 @name`); the anonymous register pastes only at gaps (`PUT >40`). To write literal content, add `:` and `+TEXT` body rows.")
(def- empty-paste
  "Nothing to paste: no unlabeled `CUT` precedes this `PUT` in this call, and the anonymous register never carries across calls. Put `CUT N.=M` / `CUT N*` above it, or use named registers (`CUT … @name` → `PUT … @name`) for cross-call moves.")
(def- empty-put-warning "Interpreted an empty `PUT` body as deletion. Use `CUT N.=M` or `CUT N*` for bodyless deletes.")
(def- cut-colon-warning "Ignored a trailing `:` on bodyless `CUT`. Prefer `CUT N.=M` / `CUT N*` without a colon.")
(def- max-range-lines 100000)
(def- block-scan-limit 64)

(def- hashline-header-peg (peg/compile ~(* "[" (<- (some (if-not (+ (* "#" (4 :h) "]" -1) (* "]" -1)) 1))) (? (* "#" (<- (4 :h)))) "]" -1)))

(defn- hashline-error [line message] (errorf "line %d: %s" line message))

# Locators (tokenizer.rs parse_put_target, parse_cut_target): a target is
# {:kind :range|:block|:before|:after|:after-block :start :end :register :colon}.

(defn- number-at [s i]
  (when (and (< i (length s)) (<= (chr "1") (s i) (chr "9")))
    (var j (+ i 1))
    (while (and (< j (length s)) (<= (chr "0") (s j) (chr "9"))) (++ j))
    [(scan-number (string/slice s i j)) j]))

(defn- skip-space [s i]
  (var j i)
  (while (and (< j (length s)) (index-of (s j) [32 9 10 11 12 13])) (++ j))
  j)

(defn- parse-range
  "[start end next separated] for `N.=M`, `N-M`, `N..M`, `N…M` or a single `N`."
  [s]
  (when-let [[start i] (number-at s (skip-space s 0))]
    (var j i)
    (var saw false)
    (var going true)
    (while (and going (< j (length s)))
      (cond
        (index-of (s j) [32 9 10 11 12 13]) (++ j)
        (index-of (s j) [45 46 61]) (do (set saw true) (++ j)) # - . =
        (= "…" (string/slice s j (min (length s) (+ j 3)))) (do (set saw true) (+= j 3))
        (set going false)))
    (if-let [[end k] (number-at s j)]
      [start end (skip-space s k) true]
      (if (and saw (or (= j (length s)) (index-of (s j) [58 64]))) # : @
        [start start j true]
        [start start j false]))))

(defn- register-and-colon [tail target]
  (var rest (string/triml tail))
  (var ok true)
  (when (string/has-prefix? "@" rest)
    (def name (or (peg/match ~(<- (some (+ :w (set "_-")))) rest 1) []))
    (def n (length (get name 0 "")))
    (if (or (zero? n) (> n 64))
      (set ok false)
      (do (put target :register (name 0)) (set rest (string/triml (string/slice rest (+ 1 n)))))))
  (when ok
    (def colon (string/has-prefix? ":" rest))
    (when colon (set rest (string/triml (string/slice rest 1))))
    (when (empty? rest) (put target :colon colon))))

(defn- star-tail [s i] (if (string/has-prefix? "*" (string/slice s i)) [true (+ i 1)] [false i]))

(defn- put-target [raw]
  (def s (string/triml raw))
  (cond
    (string/has-prefix? ">" s)
    (let [after (string/triml (string/slice s 1))]
      (if (string/has-prefix? "$" after)
        (register-and-colon (string/slice after 1) @{:kind :after :end :eof})
        (when-let [[line i] (number-at after 0)]
          (def [block next] (star-tail after i))
          (register-and-colon (string/slice after next)
                              (if block @{:kind :after-block :start line} @{:kind :after :end line})))))
    (string/has-prefix? "<" s)
    (let [after (string/triml (string/slice s 1))]
      (when-let [[line i] (number-at after 0)]
        (def [_ next] (star-tail after i))
        (register-and-colon (string/slice after next) @{:kind :before :start line})))
    (when-let [[start end next separated] (parse-range s)]
      (def [block after] (star-tail s next))
      (cond
        (and block separated) nil
        block (register-and-colon (string/slice s after) @{:kind :block :start start})
        (register-and-colon (string/slice s next) @{:kind :range :start start :end end})))))

(defn- cut-target [raw]
  (def s (string/triml raw))
  (when-let [[start end next separated] (parse-range s)]
    (def [block after] (star-tail s next))
    (cond
      (and block separated) nil
      block (register-and-colon (string/slice s after) @{:kind :block :start start :cut true})
      (register-and-colon (string/slice s next) @{:kind :range :start start :end end :cut true}))))

(defn- op-target [line]
  (def t (string/trim line))
  (defn tail [kw] (when (and (string/has-prefix? kw t)
                             (or (= (length t) 3) (index-of (t 3) [58 32 9 10 11 12 13])))
                    (string/slice t 3)))
  (if-let [rest (tail "PUT")] (put-target rest) (when-let [rest (tail "CUT")] (cut-target rest))))

(defn- invalid-range [row target]
  (def {:start a :end b :register reg :cut cut} target)
  (def suffix (if reg (string " @" reg) ""))
  (def single (cond cut (string "CUT " a suffix) reg (string "PUT " a suffix) (string "PUT " a ":")))
  (def counted (cond cut (string "CUT " a ".=" (+ a b -1) suffix) reg (string "PUT " a ".=" (+ a b -1) suffix)
                     (string "PUT " a ".=" (+ a b -1) ":")))
  (hashline-error row (string "Invalid absolute range: start " a ", end " b ". The value after `.=` is an absolute source line, not a line count or replacement length. For one line use `" single "`. For " b " lines starting at " a ", use `" counted "`.")))

(defn- finish-op
  "An op from its target and body (parser.rs flush_pending)."
  [target warnings]
  (def {:kind kind :row row :register reg :colon colon :body body :cut cut} target)
  (def base (merge target {:at kind}))
  (cond
    cut (merge base {:op :cut})
    reg (merge base {:op :paste})
    (and (empty? body) (one-of? kind [:range :block]))
    (if colon
      (do (array/push warnings empty-put-warning) (merge base {:op :put}))
      (hashline-error row colonless-span-put))
    (empty? body) (if colon (hashline-error row empty-insert) (merge base {:op :paste}))
    (merge base {:op :put})))

(defn parse-hashline
  "Sections of hashline input: [{:path :tag :ops [op]}], an op {:op :put|:cut|:paste :at
  :range|:block|:before|:after|:after-block :start :end :register :body :row}. Rows count a
  section's body lines (as OMP numbers them; same-path sections merge and count on)."
  [input]
  (def sections @[])
  (def by-path @{})
  (var section nil)
  (var pending nil)
  (var ended false)
  (def warnings @[])
  (defn flush []
    (when pending (array/push (section :ops) (finish-op pending warnings)) (set pending nil)))
  (defn bodyless [target]
    (cond (target :cut) cut-takes-no-body (target :register) register-put-takes-no-body
          (not (target :colon)) colonless-put-takes-no-body))
  (each line (string/split "\n" (string/replace-all "\r\n" "\n" input))
    (def trimmed (string/trimr line))
    (def header (and (not ended) (string/has-prefix? "[" trimmed) (peg/match hashline-header-peg trimmed)))
    (def row (if (and section (not header)) (++ (section :rows)) 0))
    (cond
      ended nil
      (= trimmed "*** End Patch") (do (flush) (set ended true))
      (= trimmed "*** Begin Patch") (when section (-- (section :rows)))
      header
      (let [[path tag] header
            path (display-path path)]
        (flush)
        (set section (or (by-path path)
                         (let [new @{:path path :tag (when tag (string/ascii-upper tag)) :ops @[] :rows 0}]
                           (put by-path path new)
                           (array/push sections new)
                           new))))
      (and (nil? section) (not (empty? trimmed)))
      (errorf `input must begin with "[PATH#HASH]" on the first non-blank line for anchored edits; got: "%s". Example: "[src/foo.ts#1A2B]" then edit ops.`
              (string/replace-all `"` `\"` (string/replace-all `\` `\\` (string/slice trimmed 0 (min 120 (length trimmed))))))
      (empty? trimmed)
      (when (and pending (not (bodyless pending)) (not (empty? (pending :body))))
        (array/push (pending :blanks) line))
      (string/has-prefix? "[" trimmed)
      (hashline-error row (string "malformed header " trimmed "; write `[PATH#TAG]` with the tag from the latest read."))
      (op-target line)
      (let [target (op-target line)]
        (flush)
        (when (and (= :range (target :kind)) (< (target :end) (target :start))) (invalid-range row target))
        (when (and (= :range (target :kind)) (> (- (target :end) (target :start) -1) max-range-lines))
          (hashline-error row (string (if (target :cut) "cut" "replace") " range spans " (- (target :end) (target :start) -1)
                                      " lines; the maximum is " max-range-lines ". Split it into smaller hunks.")))
        (when (and (target :colon) (target :cut)) (array/push warnings cut-colon-warning))
        (when (and (target :colon) (target :register)) (hashline-error row colon-on-register-put))
        (set pending (merge-into target {:row row :body @[] :blanks @[]})))
      (string/has-prefix? "+" line)
      (cond
        (nil? pending) (hashline-error row "a `+` body row needs a `PUT N.=M:`, `PUT <N:` or `PUT >N:` above it.")
        (bodyless pending) (hashline-error row (bodyless pending))
        (do (array/concat (pending :body) (pending :blanks))
          (array/clear (pending :blanks))
          (array/push (pending :body) (string/slice line 1))))
      (or (string/has-prefix? "REM" trimmed) (string/has-prefix? "MV " trimmed)) (hashline-error row file-ops-unavailable)
      (string/has-prefix? "-" line) (hashline-error row minus-row-rejected)
      (or (string/has-prefix? "PUT" trimmed) (string/has-prefix? "CUT" trimmed))
      (hashline-error row (string "unrecognized op `" trimmed "`; use `PUT N.=M:`, `PUT N*:`, `PUT <N:`, `PUT >N:`, `PUT >$:`, `CUT N.=M` or `CUT N*`."))
      (hashline-error row (string "unrecognized row `" trimmed "`; body rows start with `+`."))))
  (flush)
  (def sections (filter |(not (empty? ($ :ops))) sections))
  (when (empty? sections) (error "no `[PATH#TAG]` section: start each file's ops with its header from the latest read."))
  {:sections sections :warnings warnings})

(defn- context-rows [lines anchors]
  (def shown (sorted (distinct (mapcat |(range (max 1 (- $ 2)) (+ 1 (min (length lines) (+ $ 2))))
                                       (filter |(and (number? $) (<= 1 $ (length lines))) anchors)))))
  (def marked (tabseq [a :in anchors] a true))
  (def out @[])
  (var previous nil)
  (each n shown
    (when (and previous (> n (+ previous 1))) (array/push out "..."))
    (set previous n)
    (array/push out (string (if (marked n) "*" " ") n ":" (lines (- n 1)))))
  out)

(defn- tag-mismatch [io section file lines]
  (def path (section :path))
  (def actual (file :tag))
  (def anchors (map |(or ($ :start) ($ :end)) (section :ops)))
  (def rows (context-rows lines anchors))
  (def advice
    (if (empty? rows)
      (string "The current file hashes to #" actual ". Re-read the file with `read` and copy its [path#tag] header verbatim.")
      (string "The current file hashes to #" actual ". If the rows below are the ones you mean, resend the edit under #"
              actual "; otherwise re-read the file with `read` and copy its [path#tag] header verbatim.")))
  (def head
    (cond
      (nil? (section :tag)) (string "Edit rejected for " path ": the header needs this file's current tag, #" actual ".")
      (get-in io [:tags path (section :tag)]) (string "Edit rejected for " path ": file changed between read and edit.")
      (string "Edit rejected for " path ": hash #" (section :tag) " is not from this session.")))
  (string/join [head advice ;(if (empty? rows) [] ["" ;rows])] "\n"))

# Block locators (block.rs resolve_block_edits).

(defn- block-resolver
  "(fn [lines]) -> {line [start end] | false} for the blocks beginning on lines of text
  (path's grammar); :no-grammar true when there is none."
  [io path text]
  (def spans @{})
  (fn [lines]
    (def wanted (filter |(nil? (spans $)) (distinct lines)))
    (unless (empty? wanted)
      (def found (syntax-blocks io path text wanted))
      (unless found (put spans :no-grammar true))
      (eachp [i n] wanted (put spans n (or (get found i) false))))
    spans))

(defn- blank? [lines n] (empty? (string/trim (get lines (- n 1) ""))))

(defn- block-form [op line reg]
  (def suffix (if reg (string " @" reg) ""))
  (case op
    :replace (if reg (string "PUT " line "*" suffix) (string "PUT " line "*:"))
    :cut (string "CUT " line "*" suffix)))

(defn- block-op-forms [mode line]
  (case mode
    :replace [(string "PUT " line "*:") (string "PUT " line ":")]
    :insert-after [(string "PUT >" line "*:") (string "PUT >" line ":")]
    :cut [(string "CUT " line "*") (string "CUT " line)]
    :paste-after [(string "PUT >" line "*") (string "PUT >" line)]))

(defn- structural-closer? [line]
  (def t (string/trim line))
  (def closers (if (or (string/has-suffix? ";" t) (string/has-suffix? "," t)) (string/slice t 0 -2) t))
  (and (not (empty? closers)) (all |(index-of $ [41 93 125]) closers)))

(defn- nearby-block
  "The next multi-line block after a blank anchor, or the nearest enclosing one before it."
  [resolve text-lines anchor kind]
  (def candidates
    (if (= kind :next)
      (range (+ anchor 1) (+ 1 (min (length text-lines) (+ anchor block-scan-limit))))
      (range (- anchor 1) (- (max 1 (- anchor block-scan-limit)) 1) -1)))
  (def lines (filter |(not (blank? text-lines $)) candidates))
  (def spans (resolve lines))
  (some (fn [n]
          (when-let [[s e] (spans n)]
            (when (and (= s n) (> e n) (or (= kind :next) (>= e anchor))) [s e])))
        lines))

(defn- enclosing-note [kind form-fn span]
  (if span
    (string " The nearest enclosing multi-line block begins at line " (span 0) " and ends at line " (span 1)
            "; use `" (form-fn (span 0)) "` to target it.")
    ""))

(defn- block-unresolved [row anchor op reg text-lines resolve no-grammar]
  (def next (when (and (<= anchor (length text-lines)) (blank? text-lines anchor)) (nearby-block resolve text-lines anchor :next)))
  (def enclosing (unless next (nearby-block resolve text-lines anchor :enclosing)))
  (def fallback (case op
                  :replace (if reg (string "PUT " anchor ".=M @" reg) (string "PUT " anchor ".=M:"))
                  :cut (string "CUT " anchor ".=M" (if reg (string " @" reg) ""))))
  (def head
    (if next
      (string "Line " anchor " is blank; no syntactic block can begin there. The next multi-line block begins at line "
              (next 0) " and ends at line " (next 1) ". Retry `" (block-form op (next 0) reg) "`.")
      (string "`" (block-form op anchor reg) "` could not resolve a syntactic block beginning on line " anchor " "
              (if no-grammar "(block locators need a tree-sitter grammar, and this file type has none)"
                "(blank/closer line, or parse error)")
              ". Use `" fallback "` with explicit lines.")))
  (def context (context-rows (file-lines (string/join text-lines "\n")) [anchor]))
  (hashline-error row (string head (enclosing-note :block |(block-form op $ reg) enclosing)
                              (if (empty? context) "" (string "\n\n" (string/join context "\n"))))))

(defn- resolution-note [anchor mode [s e]]
  (def [template suffix] (case mode
                           :replace ["PUT N*:" nil] :cut ["CUT N*" nil]
                           :insert-after ["PUT >N*:" "; body lands after line "]
                           :paste-after ["PUT >N*" "; clipboard lands after line "]))
  (def count (+ 1 (- e s)))
  (string (string/replace "N" (string anchor) template) " → resolved "
          (if (= s e) (string "line " s) (string "lines " s "-" e))
          " (" count " line" (if (= count 1) "" "s") ")" (if suffix (string suffix e) "")))

(defn- resolve-blocks
  "Block ops as range and gap ops over their resolved spans; notes collect each resolution."
  [ops text resolve warnings notes]
  (def text-lines (string/split "\n" text))
  (resolve (seq [op :in ops :when (one-of? (op :at) [:block :after-block])] (op :start)))
  (seq [op :in ops]
    (def {:at at :start anchor :row row :register reg :op kind} op)
    (if-not (one-of? at [:block :after-block])
      op
      (let [mode (cond (= kind :cut) :cut (= at :block) :replace (= kind :paste) :paste-after :insert-after)
            spans (resolve [anchor])
            span (spans anchor)]
        (cond
          (and (not span) (= at :after-block))
          (let [[form plain] (block-op-forms mode anchor)]
            (array/push warnings
                        (if (structural-closer? (get text-lines (- anchor 1) ""))
                          (string "`" form "` anchors on a closing delimiter, so it was applied as plain `" plain "`. Anchor on the line that OPENS the construct.")
                          (string "`" form "` could not resolve a syntactic block on line " anchor ", so it was applied as plain `" plain "`. Verify the landing line; anchor on a line that OPENS a construct.")))
            (merge op {:at :after :end anchor}))
          (not span) (block-unresolved row anchor (if (= mode :cut) :cut :replace) reg text-lines resolve (spans :no-grammar))
          (= (span 0) (span 1))
          (let [[form plain] (block-op-forms mode anchor)]
            (hashline-error row (string "`" form "` resolved a single-line block — line " anchor
                                        " is a bare statement, not the opening line of a multi-line construct. For only this statement use `"
                                        plain "`."
                                        (enclosing-note mode |((block-op-forms mode $) 0)
                                                        (nearby-block resolve text-lines anchor :enclosing)))))
          (do
            (array/push notes (resolution-note anchor mode span))
            (if (= at :block)
              (merge op {:at :range :start (span 0) :end (span 1)})
              (merge op {:at :after :end (span 1)}))))))))

# Registers (clipboard.rs): a clipboard is @{:named @{name lines} :lines anonymous :pending [cut]}.

(defn- describe-cut [{:start s :end e :register reg}]
  (string "CUT " (if (= s e) s (string s ".=" e)) (if reg (string " @" reg) "")))

(defn- known-registers [clipboard]
  (def names (sort (keys (clipboard :named))))
  (if (empty? names) "" (string " Available registers: " (string/join (map |(string "`@" $ "`") names) ", ") ".")))

(defn- resolve-clipboard
  "Cuts captured (then deleted) and pastes filled from the registers, in order."
  [ops lines clipboard warnings]
  (def n (length lines))
  (seq [op :in ops]
    (def {:op kind :at at :start s :end e :row row :register reg} op)
    (case kind
      :cut (do
             (when (or (< s 1) (> e n))
               (hashline-error row (string "`" (describe-cut op) "` is out of range (file has " n " lines).")))
             (def captured (slice lines (- s 1) e))
             (if reg
               (put (clipboard :named) reg captured)
               (do (put clipboard :lines captured) (array/push (clipboard :pending) (describe-cut op))))
             (merge op {:op :put :body @[]}))
      :paste (let [span (= at :range)
                   body (if reg
                          (or ((clipboard :named) reg)
                              (if span
                                (hashline-error row (string "`@" reg "` is empty — no `CUT … @" reg "` precedes this op in this call and no persisted register has that name — so pasting it over a range would delete those lines and write nothing back. Capture the register first (`CUT … @" reg "`), or use `CUT` if deleting the range is what you meant." (known-registers clipboard)))
                                (do (array/push warnings (string "line " row ": `@" reg "` was empty — no `CUT … @" reg "` precedes this op in this call and no persisted register has that name — so nothing was pasted." (known-registers clipboard)))
                                  @[])))
                          (do
                            (when (> (length (clipboard :pending)) 1)
                              (hashline-error row (string (length (clipboard :pending)) " unlabeled `CUT`s are pending (" (string/join (clipboard :pending) ", ") ") — an unlabeled paste cannot tell which one you meant. Label the moves (`CUT … @name` → `PUT … @name`), or keep at most one unlabeled `CUT` before each unlabeled paste.")))
                            (unless (clipboard :lines) (hashline-error row empty-paste))
                            (array/clear (clipboard :pending))
                            (clipboard :lines)))]
               (when (and span (or (< s 1) (> e n)))
                 (hashline-error row (string "`PUT " s ".=" e (if reg (string " @" reg) "") "` is out of range (file has " n " lines).")))
               (merge op {:op :put :body (array/slice body) :paste true}))
      op)))

(defn new-clipboard [&opt named] @{:named (table/clone (or named @{})) :lines nil :pending @[]})

(defn apply-hashline
  "lines after a section's ops (all numbered against the snapshot); warnings collect notes.
  env: {:text snapshot :resolve (block-resolver …) :clipboard (new-clipboard) :notes @[]}."
  [lines ops warnings &opt env]
  (def env (or env @{}))
  (def clipboard (or (env :clipboard) (new-clipboard)))
  (def ops (if (some |(one-of? ($ :at) [:block :after-block]) ops)
             (resolve-blocks ops (or (env :text) (string/join lines "\n"))
                             (or (env :resolve) (fn [_] @{:no-grammar true})) warnings (or (env :notes) @[]))
             ops))
  (def ops (resolve-clipboard ops lines clipboard warnings))
  (def n (length lines))
  (def before @{})
  (def after @{})
  (def owner @{})
  (def replaced @{}) # first line of a range -> body
  (defn gap [table line op] (array/push (bucket table line) op))
  (each op ops
    (def {:at at :start start :end end :row row :body body} op)
    (def last-line (if (= end :eof) n end))
    (unless (or (and (= at :before) (= start 1)) (and (= at :after) (= end :eof)))
      (each line (if (= at :before) [start] (if (= at :after) [last-line] [start last-line]))
        (unless (<= 1 line n) (errorf "Line %d does not exist (file has %d lines)" line n))))
    (case at
      :range (do
               (for line start (+ end 1)
                 (when-let [other (owner line)]
                   (hashline-error row (string "anchor line " line " is already targeted by another hunk on line " other ". Issue ONE hunk per range; payload is only the final desired content, never a before/after pair.")))
                 (put owner line row))
               (put replaced start body))
      :before (do (when (and (empty? body) (not (op :paste))) (hashline-error row empty-insert)) (gap before start body))
      :after (do (when (and (empty? body) (not (op :paste))) (hashline-error row empty-insert))
               (gap after (if (= end :eof) (max n 0) end) body))))
  (def out @[])
  (each body (or (before 1) []) (array/concat out body))
  (when (zero? n) (each body (or (after 0) []) (array/concat out body)))
  (for line 1 (+ n 1)
    (when (> line 1) (each body (or (before line) []) (array/concat out body)))
    (cond
      (replaced line) (array/concat out (replaced line))
      (owner line) nil
      (array/push out (lines (- line 1))))
    (each body (or (after line) []) (array/concat out body)))
  out)

(defn- edit-hashline [args io]
  (def {:sections sections :warnings warnings} (parse-hashline (args :input)))
  (def registers (or (io :registers) @{}))
  (def clipboard (new-clipboard registers))
  (def staged
    (seq [section :in sections]
      (def path (section :path))
      (def file (file-text io path))
      (def lines (file-lines (file :text)))
      (unless (= (section :tag) (file :tag)) (error (tag-mismatch io section file lines)))
      (def notes @[])
      (def result (apply-hashline lines (section :ops) warnings
                                      {:text (file :text) :resolve (block-resolver io path (file :text))
                                       :clipboard clipboard :notes notes}))
      (def newline (or (empty? (file :text)) (string/has-suffix? "\n" (file :text))))
      (def text (if (empty? result) "" (string (string/join result "\n") (if newline "\n" ""))))
      (when (= text (file :text)) (errorf "Edits to %s resulted in no changes being made." path))
      {:path path :file file :after text :notes notes}))
  (def texts
    (seq [{:path path :file file :after text :notes notes} :in staged]
      (def bytes (file-bytes file text))
      ((io :write) path bytes)
      (string/join (filter |(not (empty? $)) [(hashline-header io path (native/hashline-tag bytes)) ;notes
                                              (edit-preview (file :text) text path io)]) "\n")))
  # Named registers outlive the call once its files are written.
  (merge-into registers (clipboard :named))
  (string (string/join texts "\n\n")
          (if (empty? warnings) "" (string "\n\nWarnings:\n" (string/join (distinct warnings) "\n")))))

(defn run-edit [args io]
  (if (args :input) (edit-hashline args io) (edit-replace args io)))

# ---------------------------------------------------------------------------
# Path lists: `;`-separated entries, `!glob` exclusions, globs split from their literal base
# (glob.ts, grep.ts, path-tree.ts)

(defn- glob-char? [s] (some |(string/find $ s) ["*" "?" "[" "{"]))

(defn expand-braces
  "`a{b,c}d` as [abd acd]; braces without a comma stay literal."
  [glob]
  (def open (string/find "{" glob))
  (def close (when open (string/find "}" glob open)))
  (def inner (when close (string/slice glob (+ open 1) close)))
  (if (and inner (string/find "," inner))
    (mapcat |(expand-braces (string (string/slice glob 0 open) $ (string/slice glob (+ close 1))))
            (string/split "," inner))
    (if close
      (map |(string (string/slice glob 0 (+ close 1)) $) (expand-braces (string/slice glob (+ close 1))))
      [glob])))

(defn path-entries
  "Entries of a `;`-separated path: {:targets [{:base dir-or-file :globs [..]}] :excludes [..]}.
  A bare glob (no /) matches at any depth; `dir/*.ts` only dir's children."
  [path]
  (def targets @[])
  (def excludes @[])
  (each entry (map string/trim (string/split ";" (or path ".")))
    (unless (empty? entry)
      (if (string/has-prefix? "!" entry)
        (let [glob (string/slice entry 1)]
          (array/concat excludes (map |(if (string/find "/" $) (string/trim $ "/") (string "**/" $)) (expand-braces glob))))
        (let [entry (display-path entry)
              parts (string/split "/" entry)
              literal (take-while |(not (glob-char? $)) parts)]
          (if (= (length literal) (length parts))
            (array/push targets {:base entry :globs []})
            (let [rest (string/join (slice parts (length literal)) "/")
                  base (if (empty? literal) "." (string/join literal "/"))
                  bare (= 1 (length parts))]
              (array/push targets {:base base
                                   :globs (map |(if bare (string "**/" $) $) (expand-braces rest))})))))))
  (when (empty? targets) (array/push targets {:base "." :globs []}))
  {:targets targets :excludes excludes})

(defn- path-tree
  "Paths (dirs ending /) as a tree of nodes {:files [[name key]] :dirs [[name node]]}."
  [entries]
  (defn node [] @{:files @[] :dirs @[] :index @{}})
  (def root (node))
  (each [path key] entries
    (def dir (string/has-suffix? "/" path))
    (def segments (string/split "/" (string/trimr path "/")))
    (var at root)
    (each segment (if dir segments (slice segments 0 -2))
      (def child (or ((at :index) segment)
                     (let [c (node)] (put (at :index) segment c) (array/push (at :dirs) [segment c]) c)))
      (set at child))
    (unless dir (array/push (at :files) [(last segments) key])))
  root)

(defn- walk-tree
  "[kind depth name key] events: a node's files, then its directories with single-child
  chains folded (a/b/c)."
  [node &opt depth out]
  (def depth (or depth 0))
  (def out (or out @[]))
  (each [name key] (node :files) (array/push out [:file depth name key]))
  (each [name child] (node :dirs)
    (var at child)
    (def parts @[name])
    (while (and (empty? (at :files)) (= 1 (length (at :dirs))))
      (def [n c] (first (at :dirs)))
      (array/push parts n)
      (set at c))
    (array/push out [:dir depth (string/join parts "/") nil])
    (walk-tree at (+ depth 1) out))
  out)

(defn- tree-events
  "[kind depth name path] events of paths as folded directory/file headers (formatGroupedFiles)."
  [paths]
  (walk-tree (path-tree (map |[$ $] paths))))

(defn glob-grouped-paths
  "OMP's formatGroupedPaths: `# dir/` headers (one # per level) with bare names below."
  [paths]
  (string/join
    (seq [[kind depth name] :in (walk-tree (path-tree (map |[$ $] paths)))]
      (if (= kind :dir) (string (string/repeat "#" (+ depth 1)) " " name "/") name))
    "\n"))

(defn grouped-files
  "OMP's formatGroupedFiles: `# dir/` headers (one # per level), each file's header with the
  suffix and rows (section path) gives: [suffix rows]."
  [paths section]
  (def out @[])
  (each [kind depth name key] (tree-events paths)
    (when (and (not (empty? out)) (or (zero? depth) (= kind :dir))) (array/push out ""))
    (def hashes (string/repeat "#" (+ depth 1)))
    (if (= kind :dir)
      (array/push out (string hashes " " name "/"))
      (let [[suffix rows] (section key)]
        (array/push out (string hashes " " name suffix))
        (array/concat out rows))))
  out)

# ---------------------------------------------------------------------------
# glob (glob.ts)

(defn run-glob [args io]
  (def requested (args :limit))
  (when (and requested (< requested 1)) (error "limit must be a positive integer"))
  (def limit (min (or requested glob-max-limit) glob-max-limit))
  (def flags (string (if (= false (args :hidden)) "" "h") (if (= false (args :gitignore)) "" "g")))
  (def {:targets targets :excludes excludes} (path-entries (args :path)))
  (def missing @[])
  (def found @{})
  (each {:base base :globs globs} targets
    # Without "**" a glob cannot match deeper than its segments.
    (def depth (if (or (empty? globs) (some |(string/find "**" $) globs)) 0
                 (max ;(map |(length (string/split "/" $)) globs))))
    (def listing (try ((io :walk) base (string/join globs "\n") (string/join excludes "\n")
                                    (string flags (if (empty? globs) "" "d")) depth limit)
                   ([err] (if (= err "no such file or directory") (do (array/push missing base) nil) (error err)))))
    (when listing
      (each e (listing :entries)
        (put found (string (e :path) (if (e :dir) "/" "")) (e :mtime)))))
  (def sorted (sort (keys found) |(or (> (found $0) (found $1)) (and (= (found $0) (found $1)) (< $0 $1)))))
  (def missing-note (unless (empty? missing) (string "Skipped missing paths: " (string/join missing ", "))))
  (if (empty? sorted)
    (string/join (filter identity ["No files found matching pattern" missing-note]) "\n")
    (let [shown (take limit sorted)
          reached (>= (length sorted) limit)
          suggestion (min (* 2 limit) glob-max-limit)]
      (string (glob-grouped-paths shown)
              (if missing-note (string "\n\n" missing-note) "")
              (cond
                (not reached) ""
                (> suggestion limit) (string "\n\n[" limit " results limit reached. Use limit=" suggestion " for more]")
                (and requested (> requested glob-max-limit))
                (string "\n\n[" limit " results limit reached (limit=" requested " clamped to the max of " glob-max-limit ")]")
                (string "\n\n[" limit " results limit reached]"))))))

# ---------------------------------------------------------------------------
# grep (grep.ts, grouped-file-output.ts, match-line-format.ts)

(defn- grep-rows [matches tagged]
  (def out @[])
  (var previous nil)
  (each [line text] matches
    (when (and previous (> line (+ previous 1))) (array/push out "..."))
    (set previous line)
    (array/push out (string "*" line (if tagged ":" "|") text)))
  out)

(defn- capped-files [paths]
  (def shown (string/join (take 5 paths) ", "))
  (def rest (- (length paths) 5))
  (if (pos? rest) (string shown " and " rest " more " (if (= rest 1) "file" "files")) shown))

(defn- truncate-head [text limit]
  (if (<= (length text) limit)
    [text nil]
    (let [lines (string/split "\n" text)
          kept @[]]
      (var size 0)
      (each line lines
        (when (> (+ size (length line) (if (empty? kept) 0 1)) limit) (break))
        (+= size (+ (length line) (if (empty? kept) 0 1)))
        (array/push kept line))
      [(string/join kept "\n") [(length kept) (length lines)]])))

(defn run-grep [args io]
  (def pattern (args :pattern))
  (def skip (max 0 (or (args :skip) 0)))
  (def flags (string (if (= false (args :case)) "i" "") (if (= false (args :gitignore)) "" "g")))
  (def {:targets targets :excludes excludes} (path-entries (args :path)))
  (def tagged (hashline?))
  (var multi (> (length targets) 1))
  (def files @[]) # {:path :count :tag :rows}
  (def seen @{})
  (def missing @[])
  (var capped false)
  (var keep grep-single-file-matches)
  (var ranges-by-path @{})
  (each {:base base :globs globs} targets
    # A file target may carry a line selector: src/a.ts:50-100.
    (def [base-path sel] (if (empty? globs) (split-read-path base) [base nil]))
    (def ranges (when sel (get (parse-selector sel) :ranges)))
    (def probe (when (empty? globs) (try ((io :lines) base-path 1 0) ([err] nil))))
    (when (or (not (empty? globs)) (and probe (probe :dir))) (set multi true))
    (when ranges (put ranges-by-path base-path ranges)))
  (set keep (if multi grep-multi-file-matches grep-single-file-matches))
  (each {:base base :globs globs} targets
    (def [base-path sel] (if (empty? globs) (split-read-path base) [base nil]))
    (def result (try ((io :search) pattern base-path (string/join globs "\n") (string/join excludes "\n") flags
                       (if (ranges-by-path base-path) 100000 keep))
                  ([err] (if (= err "no such file or directory") (do (array/push missing base-path) nil) (error err)))))
    (when result
      (when (result :capped) (set capped true))
      (each f (result :files)
        (unless (seen (f :path))
          (put seen (f :path) true)
          (def ranges (ranges-by-path base-path))
          (def rows (if ranges
                      (filter (fn [[line]] (some |(and (>= line ($ :start)) (or (nil? ($ :end)) (<= line ($ :end)))) ranges))
                              (f :rows))
                      (f :rows)))
          (unless (empty? rows)
            (array/push files (merge f {:rows rows :count (if ranges (length rows) (f :count))})))))))
  (def total (length files))
  (def total-label (string total (if capped "+" "")))
  (def window-start (if multi (min skip total) 0))
  (def window (if multi (slice files window-start (min total (+ window-start grep-file-limit))) files))
  (def missing-note (unless (empty? missing) (string "Skipped missing paths: " (string/join missing ", "))))
  (if (empty? window)
    (let [past (and multi (pos? skip) (pos? total))]
      (string/join
        (filter identity
                [(if past (string "No more results (" total-label " files total; skip=" skip " is past the end)") "No matches found")
                 (when (and (not past) (zero? total) (string/find "g" flags) multi)
                   (when-let [probe (try ((io :search) pattern (get-in targets [0 :base]) (string/join (get-in targets [0 :globs]) "\n")
                                                       (string/join excludes "\n") (string/replace "g" "" flags) 1)
                                      ([_] nil))
                              example (get-in probe [:files 0 :path])]
                     (string "Gitignored files match (e.g. " example "); pass `gitignore: false` to search them.")))
                 missing-note])
        "\n"))
    (let [sections @{}
          capped-shown @[]
          _ (each f window
              (def rows (take keep (f :rows)))
              (when (> (f :count) keep) (array/push capped-shown (f :path)))
              (put sections (f :path) {:rows (grep-rows rows tagged) :tag (when tagged (f :tag))}))
          body (if multi
                 (string/join (grouped-files (map |($ :path) window)
                                                 (fn [path]
                                                   (def s (sections path))
                                                   (when (s :tag) (remember-tag io path (s :tag)))
                                                   [(if (s :tag) (string "#" (s :tag)) "") (s :rows)]))
                              "\n")
                 (let [f (first window) s (sections (f :path))]
                   (string (if (s :tag) (string (hashline-header io (f :path) (s :tag)) "\n") "")
                           (string/join (s :rows) "\n"))))
          next-skip (+ window-start (length window))
          notes (filter identity
                        [(when (and multi (> total next-skip))
                           (string "Showing files " (+ window-start 1) "-" next-skip " of " total-label
                                   ". Use skip=" next-skip " for the next page, or narrow paths/pattern."))
                         missing-note
                         (unless (empty? capped-shown)
                           (if multi
                             (string "More than " keep " matches in " (capped-files capped-shown) "; grep keeps the first "
                                     keep " per file when searching several. Search one file alone for up to "
                                     grep-single-file-matches ".")
                             (string "More than " keep " matches; grep keeps the first " keep
                                     " in a file. Add a line range (`path:N-M`) or narrow the pattern for the rest.")))])
          suffix (string/join (map |(string "\n\n" $) notes))
          [kept cut] (truncate-head body (- output-limit-bytes (length suffix)))]
      (string kept suffix
              (if cut (string "\n\n[Showing lines 1-" (cut 0) " of " (cut 1) " (" (format-bytes output-limit-bytes) " limit)]") "")))))

# ---------------------------------------------------------------------------
# bash (bash.ts, streaming-output.ts truncateMiddle, details/bash.ts)

(defn truncate-middle
  "[text notice?]: text within output-limit-bytes and output-limit-lines, its middle elided."
  [text &opt elided-bytes elided-lines]
  # A final newline ends the last line rather than starting another.
  (def end (if (string/has-suffix? "\n" text) "\n" ""))
  (def body (string/slice text 0 (- (length text) (length end))))
  (def lines (string/split "\n" body))
  (def total-lines (+ (length lines) (or elided-lines 0)))
  (def total-bytes (+ (length text) (or elided-bytes 0)))
  (if (and (<= (length text) output-limit-bytes) (<= (length lines) output-limit-lines) (not elided-bytes))
    [text nil]
    (let [half (div output-limit-bytes 2)
          half-lines (div output-limit-lines 2)
          head @[]
          tail @[]]
      (var size 0)
      (each line lines
        (when (or (>= (length head) half-lines) (> (+ size (length line) 1) half)) (break))
        (+= size (+ 1 (length line)))
        (array/push head line))
      (var tail-size 0)
      (loop [i :down-to [(- (length lines) 1) (length head)]]
        (def line (lines i))
        (when (or (>= (length tail) half-lines) (> (+ tail-size (length line) 1) half)) (break))
        (+= tail-size (+ 1 (length line)))
        (array/insert tail 0 line))
      (cond
        (and (= (+ (length head) (length tail)) (length lines)) (not elided-bytes))
        [text nil]
        # A giant line fits no line window: keep head and tail bytes instead.
        (and (empty? head) (empty? tail))
        (let [head-text (string/slice body 0 (chars-before body (div half 4)))
              tail-text (string/slice body (- (length body) (min (length body) half)))
              bytes (max 0 (- total-bytes (length head-text) (length tail-text)))]
          [(string head-text "\n[…" bytes "B elided…]\n" tail-text end)
           (string "Showing head and tail bytes of " total-lines " line" (if (= total-lines 1) "" "s") "; "
                   (format-bytes bytes) " elided")])
        (let [elided (- total-lines (length head) (length tail))
              bytes (max 0 (- total-bytes size tail-size))
              marker (if (<= elided 1) (string "[…" bytes "B elided…]") (string "[…" elided "ln elided…]"))
              tail-start (+ 1 (- total-lines (length tail)))]
          [(string (string/join head "\n") "\n" marker "\n" (string/join tail "\n") end)
           (string "Showing lines 1-" (length head) " and " tail-start "-" total-lines " of " total-lines "; "
                   elided " middle line" (if (= elided 1) "" "s") " (" (format-bytes bytes) ") elided")])))))

(def- native-elision (peg/compile ~(* (<- (to "\n[output truncated: ")) "\n[output truncated: " (/ (<- :d+) ,scan-number)
                                      " bytes in " (/ (<- :d+) ,scan-number) " lines elided]\n" (<- (any 1)))))

(defn run-bash [args io]
  (def timeout (min 3600 (max 1 (or (args :timeout) 300))))
  (def result ((io :bash) (args :command) (* 1000 timeout)))
  (def raw (result :output))
  # The native capture keeps a head and a tail of very long output (capabilities.odin);
  # rejoined with a newline, which the elided line count then makes up for.
  (def [text elided-bytes elided-lines]
    (if-let [[head bytes lines tail] (peg/match native-elision raw)]
      [(string head "\n" tail) bytes (- lines 1)]
      [raw nil nil]))
  (def [shown truncation] (truncate-middle text elided-bytes elided-lines))
  # What was cut is saved as a spill the notice names (output-meta-format.ts
  # formatFullOutputReference); a capture the host already cut is saved as captured.
  # A session without spills (no session file) has no save; a failed save is said, in
  # OMP's words (formatArtifactErrorNotice).
  (def [spill failed]
    (if-let [save (and truncation (io :spill-save))]
      (try [(save raw) nil]
        ([err] [nil (unless (= err "unknown capability request")
                      (if (string/find "artifact open failed" (string err)) "open" "write"))]))
      [nil nil]))
  (def notice (if truncation
                (string "\n\n[" truncation
                        (cond failed (string ". Full output was not saved completely (artifact " failed " failed)")
                              (nil? spill) ""
                              elided-bytes (string ". Read " (spill-url spill) " for a head/tail sample of the output; "
                                                   (format-bytes elided-bytes) " from its middle was not saved")
                              (string ". Read " (spill-url spill) " for full output"))
                        "]")
                ""))
  (cond
    (result :cancelled) (error (string (if (empty? shown) "" (string shown "\n\n")) "[aborted]" notice))
    (result :timed-out) (error (string (if (empty? shown) "" (string shown "\n\n")) "[timed out after " timeout "s]" notice))
    (let [exit (result :exit)
          notices (filter identity [(when (>= (result :elapsed) 1000)
                                      (string/format "[took %.2fs]" (/ (result :elapsed) 1000)))])
          out (string (if (empty? shown) (if (zero? exit) "(no output, exit code 0)" "(no output)") shown)
                      (if (empty? notices) "" (string "\n\n" (string/join notices "\n")))
                      (if (zero? exit) "" (string "\n\n[exit code " exit "]"))
                      notice)]
      (if (zero? exit) out (error out)))))

# ---------------------------------------------------------------------------
# Declarations: the model tools' names, descriptions (adapted from OMP's prompts, MIT) and
# argument contracts; the cell functions use the same contracts.

(def coding-tool-specs
  {"read"
   {:run run-read
    :params [[:path :string true "File or directory path, with an optional line selector suffix (e.g. src/a.ts:50-80)"]]
    :description
    `Reads a file (or lists a directory) under the working directory.
Put line ranges in path, never a separate range/offset/limit parameter:
- {"path":"notes.txt:450-455"} reads lines 450-455; {"path":"notes.txt:-5"} reads the last 5.
- Include the selector on every ranged call; repeating a bare path does not advance through the file.
Path suffixes:
- :50 line 50; :50- from line 50 on; :50-200 inclusive; :50+150 counts lines; :-60 last 60.
- Commas join ranges (:5-16,960-973) or individual lines (:19,59).
- A single non-raw range also shows 1 line before and 3 after (:50-80 shows 49-83).
- :raw verbatim (skips the display-width limit); combine :2-4:raw or :raw:2-4 for exactly those lines.
A plain read shows the first 300 lines. Directory: listing two levels deep, child listings cap at 12 (… N more); read the child to see it.
Images (PNG, JPEG, GIF, WebP, up to 20MB) are returned as images.
A URL (https://…, www.…) is fetched and shown as reader-mode markdown under a URL/Content-Type/Method header; :raw gives the page as sent, and line selectors apply to the text (https://example.com/doc:50-120).
local://N.log, when a truncated result names one, is that saved output; line selectors apply (local://3.log:raw:1-30).`
    :hashline-description
    "\nSelected file: `[foo.ts#1A2B]` snapshot header, then `LINE:TEXT` rows. Copy `[FILENAME#TAG]` for anchored edits; NEVER invent a tag."}
   "write"
   {:run run-write
    :params [[:path :string true "File path to create or replace"]
             [:content :string true "The complete new file content"]]
    :description
    "Creates or replaces a whole file (missing directories are created). SHOULD use `edit` for existing files; `write` for required new files or whole-file replacement. NEVER create docs or emojis unless requested. A replaced file keeps its CRLF line endings and UTF-8 BOM."}
   "edit"
   {:run run-edit
    :params [[:path :string true "File to edit"]
             [:old_string :string true "Text to replace; the smallest snippet that identifies the change uniquely"]
             [:new_string :string true "Replacement text"]
             [:replace_all :boolean false "Replace every occurrence"]]
    :description
    `Single file string replacement; fuzzy whitespace matching.
- MUST use smallest old_string uniquely identifying change.
- Nonunique old_string → MUST add context or use replace_all: true for all occurrences.
- Rename a string across file → use replace_all: true.
- MUST read the file at least once in the conversation before editing.
Success: the file is modified in place and the changed rows are shown. Failure (old_string absent, or several matches without replace_all) describes the issue.`}
   "edit/hashline"
   {:run run-edit
    :params [[:input :string true "Hashline patch: [PATH#TAG] sections of PUT/CUT ops with +TEXT body rows"]]
    :description
    `Hashline patches existing files; new files: write. Each file: [PATH#TAG], TAG the required 4-hex snapshot from the latest read/grep/edit. Numbers: original LINE:TEXT, never hunk-shifted.
Ops:
- PUT N.=M: replaces inclusive N–M with the + body (N.=N for one line); PUT N*: replaces block N.
- PUT <N: / PUT >N: insert before/after N (<1 head, >$ tail). PUT >N*: inserts after block N at sibling depth; inside, use PUT >M: at the closer.
- CUT N.=M / CUT N* delete and capture, optionally as @name.
- PUT <N @name / PUT >N @name paste at the gap (omit the name for the anonymous CUT); PUT N.=M @name / PUT N* @name paste over a range/block (name REQUIRED). Register pastes have NO body; named registers persist across calls.
Rules:
- : ops only: body rows +TEXT verbatim incl. indent; lone + is a blank line. Literal "- item"/"+ item" → "+- item"/"++ item". NEVER -/bare context rows. Body length is independent of the range; delete with CUT, not an empty PUT.
- Touch displayed changed lines only; re-read first. Split nonadjacent changes; NEVER include keepers or start/end mid-expression/block. Pure addition uses a gap PUT.
- * requires a multi-line opener, NEVER a closer/last/inner statement; use a range/gap for one statement. Anchor the first decorator/attribute/doc comment to include it.
- Markdown heading blocks run through deeper headings until the next same/higher heading.
- After EVERY edit the tag and numbers change: use the edit response or a fresh read; stale tag → STOP, re-read.
- REM and MV are not available here.
Example:
[greet.py#A1B2]
PUT 1*:
+def greet(name):
+    print(name)
[PLAN.md#3C4D]
PUT >$:
+- task
Cross-file move: CUT 1* @fn in the source, then PUT <1 @fn in the destination section.`}
   "grep"
   {:run run-grep
    :params [[:pattern :string true "Regular expression"]
             [:path :string false "`;`-separated files, directories or globs (default .); `!glob` excludes"]
             [:case :boolean false "Case-sensitive (default true)"]
             [:gitignore :boolean false "Respect .gitignore (default true)"]
             [:skip :integer false "Files to skip, for the next page"]]
    :description
    `Searches file contents with a regular expression. path: ;-separated file/dir/glob; default ".". Default case-sensitive, gitignore respected; skip paginates files (20 per page; 10 matches per file when searching several, 50 in one file).
File-only selector: src/foo.ts:50-100.
Bare glob *.ts matches any depth; dir/*.ts only dir's direct children (dir/**/*.ts recurses). A !glob entry excludes matching files and folders below the searched paths (src;!**/*.test.ts).
Rows: *N|line for matches, grouped under # dir/ and ## file headers.`}
   "glob"
   {:run run-glob
    :params [[:path :string false "`;`-separated paths or globs (default the working directory); `!glob` excludes"]
             [:hidden :boolean false "Include dotfiles (default true)"]
             [:gitignore :boolean false "Respect .gitignore (default true)"]
             [:limit :integer false "Most paths to return (default and max 200)"]]
    :description
    `Finds files by glob: ;-separated paths (default the working directory). gitignore and hidden default true; ignored dotfiles need gitignore: false. A !glob entry excludes matching files and folders below the searched paths (src/**/*.ts;!**/*.test.ts). Newest first; folded # dir/ headers with bare file names; dirs end /.
{a,b} alternates; braces without a comma are literal. No backslash escapes: [*], [?], [[] match those literally. A bare glob (*.ts) matches at any depth; dir/*.ts only dir's children.`}
   "bash"
   {:run run-bash
    :params [[:command :string true "Shell command"]
             [:timeout :integer false "Seconds before the command is killed (1-3600, default 300; cells are capped at 300 natively)"]]
    :description
    `Runs a shell command (/bin/sh -c) in the working directory; each call starts fresh in that directory, stdin from /dev/null.
Run finite commands directly (default deadline 300s). Don't trunc output by habit: long output keeps its head and tail, and in a saved session the output is also kept as an artifact the result names (local://N.log, read with selectors). A failing exit status is reported as [exit code N]; runs of a second or more report [took Xs].
For background work use the eval tool's (bash cmd :background true) and job-status/job-wait.`}})

(defn coding-tool-spec
  "The declaration of tool name under edit mode (default the current one)."
  [name &opt mode]
  (if (and (= name "edit") (= :hashline (or mode (edit-mode)))) (coding-tool-specs "edit/hashline") (coding-tool-specs name)))

(defn spec-worker-tool
  "The model's tool name, declared by spec (coding-tool-spec, agent/ast.janet
  ast-tool-specs), as a worker tool (agent/worker-tool.janet) under edit mode: its cell
  function in the session, one implementation run under the session's policy."
  [name spec mode]
  {:name name :fn (string "tool/" name) :params (spec :params)
   :description (string (spec :description) (if (= mode :hashline) (or (spec :hashline-description) "") ""))
   :dyns {:omp-edit-mode mode} :blocks (= name "read")
   # A command may take its whole timeout; cells are bounded natively anyway.
   :timeout (if (= name "bash") |(+ 5 (min 3600 (max 1 (or ($ :timeout) 300)))) 120)})
