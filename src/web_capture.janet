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
# (`collect`), each outlined and numbered on the page, and their legend in
# the reply, so a model names an element ("mark 7") instead of guessing
# pixel coordinates. The overlay is drawn by the page itself, above
# everything and taking no events, so the PNG is the browser's own. A PDF
# is the page printed, :landscape and :background (its colours and images)
# as asked. A relative `path` is under the session's working directory;
# the file is written only once the browser handed all of it over.

(import ./web_browser :as browser)
(import ./std/http :as http)
(import ./std/json :as json)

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

(def- draw
  ```The page function that draws the marks: each box outlined in its colour
  (five in turn, distinct on light and dark pages), its number on a label
  above its top-left corner, else at the first of a few other corners where
  it covers no earlier label.```
  ``(marks, fullPage) => {
  const colours = ['rgb(230,25,75)', 'rgb(0,110,200)', 'rgb(200,100,0)', 'rgb(30,140,60)', 'rgb(145,30,180)'];
  const ratio = window.devicePixelRatio || 1;
  const layer = document.createElement('div');
  layer.style.cssText = 'position:' + (fullPage ? 'absolute' : 'fixed') + ';left:0;top:0;width:0;height:0;overflow:visible;z-index:2147483647;pointer-events:none;margin:0;padding:0;border:0';
  document.documentElement.appendChild(layer);
  const placed = [];
  const areaWidth = fullPage ? document.documentElement.scrollWidth : window.innerWidth;
  const areaHeight = fullPage ? document.documentElement.scrollHeight : window.innerHeight;
  marks.forEach((mark, index) => {
    const colour = colours[index % colours.length];
    const left = mark.left / ratio, top = mark.top / ratio;
    const width = Math.max(1, mark.width / ratio), height = Math.max(1, mark.height / ratio);
    const box = document.createElement('div');
    box.style.cssText = 'position:absolute;box-sizing:border-box;border:2px solid ' + colour + ';left:' + left + 'px;top:' + top + 'px;width:' + width + 'px;height:' + height + 'px';
    layer.appendChild(box);
    const label = document.createElement('div');
    label.textContent = String(index + 1);
    label.style.cssText = 'position:absolute;background:' + colour + ';color:#fff;font:bold 10px/1 monospace;padding:2px;white-space:nowrap';
    layer.appendChild(label);
    const w = label.offsetWidth, h = label.offsetHeight;
    const at = ([x, y]) => {
      x = Math.max(0, Math.min(x, areaWidth - w));
      y = Math.max(0, Math.min(y, areaHeight - h));
      return [x, y, x + w, y + h];
    };
    const corners = [[left, top - h], [left, top], [left, top + height], [left + width - w, top]].map(at);
    const free = corners.find(([x0, y0, x1, y1]) => !placed.some(([a0, b0, a1, b1]) => x0 < a1 && a0 < x1 && y0 < b1 && b0 < y1));
    const spot = free || corners[0];
    placed.push(spot);
    label.style.left = spot[0] + 'px';
    label.style.top = spot[1] + 'px';
  });
  return marks.length;
}``)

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
  (def [[bytes listed title final-url] session-cookies]
    (browser/with-page scope {:url url :identity identity :jar jar :viewport viewport
                              :init-script init-script :timeout (or timeout default-timeout)
                              :journal journal :doing "capturing"}
      (fn [page]
        (when wait (ev/sleep wait))
        (def listed (when marks (browser/evaluate page (string "(" collect ")(" (if full-page "true" "false") ", " max-marks ")"))))
        (when listed (browser/evaluate page (string "(" draw ")(" (json/encode listed) ", " (if full-page "true" "false") ")")))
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
