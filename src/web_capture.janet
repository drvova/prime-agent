# `(web-read url :save path)`: one page loaded in a local headless Chrome or
# Chromium and saved as a PNG screenshot or a PDF (pa-core's
# web_crawl/capture.rs and marks.rs), driven over its DevTools protocol by
# ./web_browser: the page sees the user's `web.crawl` identity and starts
# with the session jar's cookies for its URL, and the cookies it then holds
# go back into the jar.
#
# A screenshot is the viewport, or with :full-page the whole page; with
# :marks it also carries a set-of-marks overlay: the page's visible
# interactive elements, read from its DOM just before the screenshot
# (`collect`), each outlined and numbered on the decoded screenshot
# (`overlay`, pure Janet, so the page is never changed), and their legend
# in the reply, so a model names an element ("mark 7") instead of guessing
# pixel coordinates. A PDF
# is the page printed, :landscape and :background (its colours and images)
# as asked. A relative `path` is under the session's working directory;
# the file is written only once the browser handed all of it over.

(import ./web_browser :as browser)
(import ./std/http :as http)
(import ./std/png :as png)

(def default-timeout "A capture's deadline in seconds unless asked otherwise." 30)
(def max-timeout "The longest deadline a capture may ask for, in seconds." 120)
(def max-wait "The longest wait after the page loaded, in seconds." 60)
(def max-viewport "The largest viewport side, in CSS pixels." 8192)
(def max-marks "The most elements one screenshot marks." 150)

(def collect
  ```The page function that lists the marks (pa-core's marks.rs COLLECT, as
  is): `(fullPage, limit) => [{tag, role, name, href, selector, left, top,
  width, height}]`, boxes in screenshot pixels. `role` is the ARIA role,
  else an input's type; `name` its accessible name or text, cut at 80
  characters (never an input's typed value, only a button's label);
  `selector` a CSS path that finds it again.```
  ``(fullPage, limit) => {
  const wanted = 'a[href],button,input:not([type=hidden]),select,textarea,summary,[role=button],[role=link],[role=checkbox],[role=radio],[role=switch],[role=tab],[role=menuitem],[role=option],[onclick],[contenteditable=""],[contenteditable=true]';
  const ratio = window.devicePixelRatio || 1;
  const offsetX = fullPage ? window.scrollX : 0;
  const offsetY = fullPage ? window.scrollY : 0;
  const viewWidth = window.innerWidth;
  const viewHeight = window.innerHeight;
  const areaWidth = fullPage ? document.documentElement.scrollWidth : viewWidth;
  const areaHeight = fullPage ? document.documentElement.scrollHeight : viewHeight;
  const unique = (node) => node.id && document.querySelectorAll('#' + CSS.escape(node.id)).length === 1;
  const path = (element) => {
    const parts = [];
    for (let node = element; node && node.nodeType === 1 && node !== document.documentElement; node = node.parentElement) {
      if (unique(node)) {
        parts.unshift('#' + CSS.escape(node.id));
        break;
      }
      let index = 1;
      for (let sibling = node.previousElementSibling; sibling; sibling = sibling.previousElementSibling) {
        if (sibling.tagName === node.tagName) index++;
      }
      parts.unshift(node.tagName.toLowerCase() + ':nth-of-type(' + index + ')');
    }
    return parts.join(' > ');
  };
  const marked = [];
  const marks = [];
  for (const element of document.querySelectorAll(wanted)) {
    if (marks.length >= limit) break;
    if (marked.some((outer) => outer.contains(element))) continue;
    const rect = element.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) continue;
    if (!element.checkVisibility({ opacityProperty: true, visibilityProperty: true })) continue;
    const left = rect.left + offsetX;
    const top = rect.top + offsetY;
    if (left + rect.width <= 0 || top + rect.height <= 0 || left >= areaWidth || top >= areaHeight) continue;
    const centerX = rect.left + rect.width / 2;
    const centerY = rect.top + rect.height / 2;
    if (centerX >= 0 && centerY >= 0 && centerX < viewWidth && centerY < viewHeight) {
      const hit = document.elementFromPoint(centerX, centerY);
      if (hit && !element.contains(hit) && !hit.contains(element)) continue;
    }
    const tag = element.tagName.toLowerCase();
    const labelledBy = (element.getAttribute('aria-labelledby') || '').split(/\s+/)
      .map((id) => (id && document.getElementById(id)?.innerText) || '').join(' ').trim();
    const button = tag === 'input' && ['button', 'submit', 'reset'].includes(element.type);
    const name = (element.getAttribute('aria-label') || labelledBy || element.labels?.[0]?.innerText
      || element.getAttribute('alt') || element.getAttribute('title') || element.getAttribute('placeholder')
      || (button ? element.value : '') || element.innerText || element.querySelector('img[alt]')?.alt || '')
      .replace(/\s+/g, ' ').trim();
    marked.push(element);
    marks.push({
      tag,
      role: element.getAttribute('role') || (tag === 'input' ? element.type : null),
      name: Array.from(name).slice(0, 80).join(''),
      href: typeof element.href === 'string' && element.href ? element.href : null,
      selector: path(element),
      left: left * ratio,
      top: top * ratio,
      width: rect.width * ratio,
      height: rect.height * ratio,
    });
  }
  return marks;
}``)

(def- colours "The colours marks take in turn: distinct on light and dark pages."
  [[230 25 75] [0 110 200] [200 100 0] [30 140 60] [145 30 180]])
(def- ink "A label's digits." [255 255 255])
(def- digits "A 3x5 bitmap of each digit, one row per entry, the high bit leftmost."
  [[2r111 2r101 2r101 2r101 2r111] [2r010 2r110 2r010 2r010 2r111] [2r111 2r001 2r111 2r100 2r111]
   [2r111 2r001 2r111 2r001 2r111] [2r101 2r101 2r111 2r001 2r001] [2r111 2r100 2r111 2r001 2r111]
   [2r111 2r100 2r111 2r101 2r111] [2r111 2r001 2r001 2r001 2r001] [2r111 2r101 2r111 2r101 2r111]
   [2r111 2r101 2r111 2r001 2r111]])
(def- scale "Screen pixels per bitmap pixel." 2)
(def- edge "A box's outline and a label's margin around its digits, in pixels." 2)

(defn overlay
  ```The screenshot `png` with each of `marks` (as `collect` lists them)
  drawn on it as an outlined box and a label holding its number (its index
  plus one): the label above its box's top-left corner, else at the first
  of a few other corners where it covers no earlier label. Re-encoded as a
  PNG. The work (seconds on a long page) runs on a thread of its own, so
  the caller's thread stays free and a cancel of the caller ends the wait.```
  [png marks]
  (def done (ev/thread-chan 1))
  (ev/thread
   (fn []
     (ev/give done (protect (do
      (def {:width width :height height :pixels pixels} (png/decode png))
      (defn fill [[left top right bottom] [r g b]]
        (for y (max 0 top) (min height bottom)
          (for x (max 0 left) (min width right)
            (def o (* 4 (+ x (* y width))))
            (put pixels o r) (put pixels (+ o 1) g) (put pixels (+ o 2) b) (put pixels (+ o 3) 255))))
      (def boxes
        (seq [m :in marks]
          (def left (math/round (m :left)))
          (def top (math/round (m :top)))
          [left top (+ left (max 1 (math/round (m :width)))) (+ top (max 1 (math/round (m :height))))]))
      (eachp [i [left top right bottom]] boxes
        (def colour (colours (% i 5)))
        (fill [left top right (min bottom (+ top edge))] colour)
        (fill [left (max top (- bottom edge)) right bottom] colour)
        (fill [left top (min right (+ left edge)) bottom] colour)
        (fill [(max left (- right edge)) top right bottom] colour))
      (def placed @[])
      (eachp [i [left top right bottom]] boxes
        (def number (map |(- $ 48) (string (inc i))))
        (def label-width (+ (- (* (length number) 4 scale) scale) (* 2 edge)))
        (def label-height (+ (* 5 scale) (* 2 edge)))
        (def corners
          (seq [[x y] :in [[left (- top label-height)] [left top] [left bottom] [(- right label-width) top]]]
            (def x (max 0 (min x (- width label-width))))
            (def y (max 0 (min y (- height label-height))))
            [x y (+ x label-width) (+ y label-height)]))
        (def spot (or (find (fn [[x0 y0 x1 y1]]
                               (not (some (fn [[px0 py0 px1 py1]] (and (< x0 px1) (< px0 x1) (< y0 py1) (< py0 y1))) placed)))
                             corners)
                       (corners 0)))
        (array/push placed spot)
        (fill spot (colours (% i 5)))
        (def [x0 y0] [(+ (spot 0) edge) (+ (spot 1) edge)])
        (eachp [position digit] number
          (eachp [row bits] (digits digit)
            (for column 0 3
              (unless (zero? (band bits (brshift 2r100 column)))
                (def x (+ x0 (* scale (+ column (* position 4)))))
                (def y (+ y0 (* row scale)))
                (fill [x y (+ x scale) (+ y scale)] ink))))))
      (png/encode width height pixels))))))
  (def [ok drawn] (ev/take done))
  (if ok drawn (error drawn)))

(defn- nullable [v] (if (= v :null) nil v))

(defn capture
  ```Load `url` in a fresh headless browser and save it at `path` as `kind`
  ("png" or "pdf"). Options: :full-page and :marks (png), :landscape and
  :background (pdf), :viewport [width height], :wait (seconds of page time
  after the load), :init-script (JavaScript run in the document before the
  page's own scripts), :timeout (seconds), :identity (web_identity's),
  :jar (the session's cookie jar, nil for none kept) and :journal (the
  session's orphan journal). Returns [reply started-with-session-cookies],
  the reply {:url :final-url :title :path :bytes} and a marked screenshot's
  :marks [{:mark :tag :role :name :href :selector :x :y}], x and y its box's
  centre in screenshot pixels.```
  [scope url path kind &named full-page marks landscape background viewport wait init-script timeout
   identity jar journal]
  (def target (if (string/has-prefix? "/" path) path (string (scope :cwd) "/" path)))
  (def [[shot listed title final-url] session-cookies]
    (browser/with-page scope {:url url :identity identity :jar jar :viewport viewport
                              :init-script init-script :timeout (or timeout default-timeout)
                              :journal journal :doing "capturing"}
      (fn [page]
        (when wait (ev/sleep wait))
        (def listed (when marks (browser/evaluate page (string "(" collect ")(" (if full-page "true" "false") ", " max-marks ")"))))
        (def data
          (if (= kind "pdf")
            ((browser/call page "Page.printToPDF" {:landscape (truthy? landscape) :printBackground (truthy? background)}) :data)
            (let [size (when full-page (get (browser/call page "Page.getLayoutMetrics") :cssContentSize))]
              ((browser/call page "Page.captureScreenshot"
                             (if size
                               {:format "png" :captureBeyondViewport true
                                :clip {:x 0 :y 0 :width (size :width) :height (size :height) :scale 1}}
                               {:format "png"}))
                :data))))
        [(http/base64-decode data) listed
         (browser/evaluate page "document.title") (browser/evaluate page "location.href")])))
  (def bytes (if listed (overlay shot listed) shot))
  (def parent (string/slice target 0 (last (string/find-all "/" target))))
  (unless (empty? parent)
    (var at "")
    (each part (string/split "/" (string/slice parent 1))
      (set at (string at "/" part))
      (unless (os/stat at) (os/mkdir at))))
  (spit target bytes)
  (def reply @{:url url :final-url (or final-url url) :title title :path target :bytes (length bytes)})
  (when listed
    (put reply :marks
         (tuple/slice
           (seq [[i m] :pairs listed]
             {:mark (inc i) :tag (m :tag) :role (nullable (m :role)) :name (m :name) :href (nullable (m :href))
              :selector (m :selector) :x (math/round (+ (m :left) (/ (m :width) 2)))
              :y (math/round (+ (m :top) (/ (m :height) 2)))}))))
  [(table/to-struct reply) session-cookies])
