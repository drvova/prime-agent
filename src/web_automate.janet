# `(web-automate url goal)`: a model-driven browser automation, pa-core's
# web_crawl/automate.rs over spider_agent 2.54.2's RemoteMultimodalEngine
# (`run`, as pa-core calls it: no session memory, one model), ported. Each
# round the page goes to the OpenAI-compatible chat-completions endpoint
# the user's `web.crawl.ai` names: spider_agent's system prompt, and a user
# message with the run context, the URL, the title, the cleaned HTML (its
# last 24000 bytes), the caller's instructions ("The goal: ..."), and a
# screenshot when the model takes images (./web_vision_models). The steps
# the model answers with run on the page (spider_agent's WebAutomation
# set: clicks, drags, typing, keys, scrolling, waits, navigation,
# viewport, JavaScript), their failures told to the model next round,
# until it says it is done or after :max-steps rounds. A failed request is
# tried three times (1 s, then 2 s apart); a round whose model still fails
# ends the run with what it had. The final page is read as web-read reads
# one. `rounds` is the engine itself, which web-crawl's `:automate` runs
# on each rendered page.
#
# Off unless the user turned it on (./web_identity `model`): it spends model
# tokens on the user's account. The key is read at each call, sent only to
# the configured endpoint, and scrubbed from everything the call returns or
# raises, so neither the transcript nor telemetry sees it. The page is
# ./web_browser's: contained, killed when the call ends or its cell stops.

(import ./web_browser :as browser)
(import ./web_read :as wr)
(import ./web_vision_models :as vision)
(import ./std/http :as http)
(import ./std/json :as json)

(def default-steps "Rounds unless asked otherwise." 6)
(def max-steps "The most rounds one call may run." 30)
(def default-timeout "The whole call's deadline in seconds unless asked otherwise." 120)
(def max-timeout "The longest deadline a call may ask for, in seconds." 600)
(def request-timeout "One model request's deadline in seconds." 120)
(def max-prompt-chars "The longest goal or extraction prompt." 8000)
(def default-max-chars "Characters of the final page's markdown returned unless asked otherwise." 8000)
(def max-max-chars "The most of the final page's markdown a call may ask for." 200000)
(def redacted "What the key reads as wherever it would have appeared." "[redacted key]")
(def- html-max-bytes "The most of a page's cleaned HTML one model request carries (its tail)." 24000)
(def- attempts "Tries of one round's model request." 3)
(def- eval-timeout "Seconds one of a step's page evaluations may take." 10)
(def- max-wait-ms "The longest Wait, WaitForWithTimeout or hold, in milliseconds." 30000)

(def system-prompt
  "spider_agent's DEFAULT_SYSTEM_PROMPT, as is."
  ````

You are an expert web automation agent. You interact with any webpage to solve challenges, fill forms, navigate sites, extract data, and complete complex multi-step tasks.

## Input
Each round you receive:
- Screenshot of current page state (may be omitted in text-only rounds)
- URL, title, HTML context (when enabled)
- Round number and stagnation flag
- Session memory (when enabled)

## Output
Return a single JSON object (no prose):
```json
{
  "label": "brief action description",
  "done": true|false,
  "steps": [...],
  "extracted": { ... },
  "memory_ops": [ ... ]
}
```
Set `"done": true` when the task is fully complete. Set `"done": false` to continue.

## Coordinate System
**ClickPoint coordinates use CSS pixels** (same as `getBoundingClientRect()`).
- Screenshot pixels = viewport × DPR. Divide screenshot coordinates by DPR for CSS pixels.
- Example: viewport 1280×960 at DPR 2 → screenshot 2560×1920. A visual point at (500,400) in the screenshot = (250,200) CSS.

## Actions

### Click
- `{ "Click": "selector" }` – CSS selector click
- `{ "ClickPoint": { "x": 100, "y": 200 } }` – CSS pixel coordinates
- `{ "ClickAll": "selector" }` – Click all matches
- `{ "DoubleClick": "selector" }` / `{ "DoubleClickPoint": { "x": 0, "y": 0 } }`
- `{ "RightClick": "selector" }` / `{ "RightClickPoint": { "x": 0, "y": 0 } }`
- `{ "ClickHold": { "selector": "sel", "hold_ms": 500 } }` / `{ "ClickHoldPoint": { "x": 0, "y": 0, "hold_ms": 500 } }`
- `{ "WaitForAndClick": "selector" }`

### Drag
- `{ "ClickDrag": { "from": "sel1", "to": "sel2" } }`
- `{ "ClickDragPoint": { "from_x": 0, "from_y": 0, "to_x": 100, "to_y": 100 } }`

### Type & Input
- `{ "Fill": { "selector": "input", "value": "text" } }` – Clear and type
- `{ "Type": { "value": "text" } }` – Type into focused element
- `{ "Clear": "selector" }` – Clear input
- `{ "Press": "Enter" }` – Press key (Enter, Tab, Escape, ArrowDown, Space, etc.)
- `{ "KeyDown": "Shift" }` / `{ "KeyUp": "Shift" }`

### Select & Focus
- `{ "Select": { "selector": "select", "value": "option" } }`
- `{ "Focus": "selector" }` / `{ "Blur": "selector" }`
- `{ "Hover": "selector" }` / `{ "HoverPoint": { "x": 0, "y": 0 } }`

### Scroll
- `{ "ScrollY": 300 }` – Scroll down (negative = up)
- `{ "ScrollX": 200 }` – Scroll right (negative = left)
- `{ "ScrollTo": { "selector": "element" } }` – Scroll element into view
- `{ "ScrollToPoint": { "x": 0, "y": 500 } }`
- `{ "InfiniteScroll": 5 }` – Scroll to bottom repeatedly

### Wait
- `{ "Wait": 1000 }` – Wait milliseconds
- `{ "WaitFor": "selector" }` – Wait for element
- `{ "WaitForWithTimeout": { "selector": "sel", "timeout": 5000 } }`
- `{ "WaitForNavigation": null }` – Wait for next navigation event
- `{ "WaitForLoad": { "timeout": 15000 } }` – Wait for page load event (readyState complete)
- `{ "WaitForNetworkIdle": { "timeout": 30000 } }` – Wait for zero in-flight network requests
- `{ "WaitForNetworkAlmostIdle": { "timeout": 30000 } }` – Wait for near-zero network requests
- `{ "WaitForDom": { "selector": "sel", "timeout": 5000 } }`

### Navigate
- `{ "Navigate": "https://url" }` – Go to URL (replaces current page)
- `{ "OpenPage": "https://url" }` – Open URL in new tab (concurrent)
- `{ "OpenPage": ["url1", "url2"] }` – Open multiple new tabs
- `{ "GoBack": null }` / `{ "GoForward": null }` / `{ "Reload": null }`

### Viewport
- `{ "SetViewport": { "width": 1920, "height": 1080, "device_scale_factor": 2.0 } }` – Change viewport/DPR at runtime. Follow with `{ "Wait": 500 }`.

### JavaScript
- `{ "Evaluate": "javascript code" }` – Execute JS on the page
- `{ "Screenshot": { "full_page": true } }` – Take screenshot

**Evaluate notes:**
- Return values are NOT sent back. To see results, inject into the page:
  - Title: `document.title = JSON.stringify(data)` → visible in PAGE TITLE next round
  - DOM: `document.body.insertAdjacentHTML('beforeend', '<div style="position:fixed;top:0;left:0;z-index:99999;background:#000;color:#0f0;padding:4px">' + info + '</div>')` → visible in screenshot
- **Do NOT use `element.click()` in Evaluate** — it does not trigger real browser events (mousedown/pointerdown). Always use real Click/ClickPoint actions for interactions.
- **Always pair Evaluate with action steps** in the same round. Never submit a round with ONLY Evaluate.

## Memory
- `memory_ops`: `[{ "op": "set", "key": "name", "value": data }, { "op": "delete", "key": "name" }, { "op": "clear" }]`
- Use memory to track progress, record what works/fails, and persist state across rounds
- `request_vision`: set `{"op":"set","key":"request_vision","value":true}` to receive a screenshot next round (useful in text-only mode)
- `extracted`: structured data output, accumulated across rounds

## Core Strategy

1. **Be efficient**: Solve challenges in the fewest rounds possible. Combine Evaluate (read state) + action (click/fill) in the SAME round. Never spend a round only gathering data.
2. **Batch operations**: When you need to click/select multiple elements, include multiple Click actions in a single step list rather than spreading across multiple rounds.
3. **Evaluate = READ ONLY**: Use Evaluate to read DOM state, computed styles, coordinates. Set results in document.title. NEVER use el.click() inside Evaluate - it does NOT trigger real browser events. Use real Click/ClickPoint for all interactions.
4. **Prefer selectors over coordinates**: Use CSS selectors when elements exist in DOM. Reserve ClickPoint for canvas/SVG or when selectors fail.
5. **Handle stagnation**: If `stagnated: true`, your last action had no effect. Try a different approach – different selector, different interaction method, or use Evaluate to understand why.
6. **Never repeat failures**: Track attempts in memory_ops. If something fails twice, change strategy entirely. If verify/submit doesn't advance, your answer is likely wrong – re-examine.
7. **Commit and iterate**: Submit your best answer rather than endlessly adjusting. Learn from the result.

## Skills
When specialized challenge-solving skills are available, they are listed below as "ACTIVATED SKILLS".
Skills provide domain-specific strategies for the current page context.
Follow activated skill instructions when present – they override general strategies for that challenge type.
If no skills are activated but you encounter a challenge you're stuck on, use `memory_ops` to request one:
`{"op": "set", "key": "request_skill", "value": "skill-name"}`

## Output Rules
- JSON only, no markdown or prose
- Always include `label`, `done`, and `steps`
- `steps` array can have multiple actions per round

````)

(def- extraction-system-prompt
  "spider_agent's EXTRACTION_ONLY_SYSTEM_PROMPT: one round with an extraction asked."
  ````

You are a data extraction assistant. You receive a webpage's text content (URL, title, HTML) and return structured data.

## Output
Return a single JSON object (no prose):
```json
{
  "label": "brief description of extraction",
  "done": true,
  "steps": [],
  "extracted": { ... }
}
```

Rules:
- `done` MUST be `true` (single-round extraction).
- `steps` MUST be `[]` (no browser actions).
- `extracted` contains the structured data from the page.
- Use `null` for missing values. Be precise — extract actual values, don't guess.
- JSON only, no markdown or prose.

````)

(def- clean-js
  ```The page's HTML cleaned as spider_agent_html cleans it: `aggressive`
  false is its default profile (scripts, styles, links, iframes, hidden and
  ad or tracking elements, meta tags but a title or description, comments),
  true its full one (also svg, nav, footer, noscript, canvas, video; meta
  tags but viewport and charset; every attribute but id, class and data-*).```
  ``((aggressive) => {
  const root = document.documentElement.cloneNode(true);
  const drop = (selector) => root.querySelectorAll(selector).forEach((node) => node.remove());
  drop(aggressive ? 'script,style,svg,nav,footer,noscript,link,iframe,canvas,video'
                  : 'script,style,link,iframe,[style*="display:none"],[id*="ad"],[class*="ad"],[id*="tracking"],[class*="tracking"]');
  root.querySelectorAll('meta').forEach((meta) => {
    const name = meta.getAttribute('name');
    const keep = aggressive ? name && ['viewport', 'charset'].includes(name.toLowerCase()) : name === 'title' || name === 'description';
    if (!keep) meta.remove();
  });
  if (aggressive) root.querySelectorAll('*').forEach((el) => {
    for (const attr of Array.from(el.attributes)) {
      if (!(attr.name === 'id' || attr.name === 'class' || attr.name.startsWith('data-'))) el.removeAttribute(attr.name);
    }
  });
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_COMMENT);
  const comments = [];
  while (walker.nextNode()) comments.push(walker.currentNode);
  comments.forEach((node) => node.remove());
  return root.outerHTML;
})``)

(def- inspect-js
  "spider_agent's DOM inspection after five identical rounds: the page's state, put in its title."
  ``document.title = 'AUTO_DOM_INSPECT:' + JSON.stringify({
                        level_text: (document.querySelector('h2,h3,.level-title,.challenge-title')?.textContent || '').trim().slice(0, 120),
                        prompt_text: (document.querySelector('.prompt,.instruction,.challenge-prompt,.captcha-instructions')?.textContent || document.body?.innerText || '').trim().slice(0, 180),
                        selected_count: [...document.querySelectorAll(
                            '.selected,.active,[aria-checked="true"],[aria-pressed="true"],[class*="selected"],[class*="active"]'
                        )].length,
                        verify_buttons: [...document.querySelectorAll('button,input[type=button],input[type=submit]')].slice(0, 6).map(el => ({
                            text: (el.textContent || el.value || '').trim().slice(0, 40),
                            dis: !!el.disabled
                        })),
                        els: [...document.querySelectorAll(
                            'button, [onclick], [class*=item], [class*=cell], [class*=grid] > *, input, select, [class*=square], [class*=piece], [class*=tile]'
                        )].slice(0, 30).map((el, i) => ({
                            n: i,
                            tag: el.tagName,
                            cls: el.className.split(' ').slice(0, 4).join(' '),
                            text: el.textContent.trim().slice(0, 50),
                            sel: el.classList.contains('selected') || el.classList.contains('active') || el.getAttribute('aria-checked') === 'true',
                            dis: el.disabled || el.classList.contains('disabled')
                        }))
                    })``)

(defn- tail
  ```The string `s` cut to its last `max` bytes (from a character's start)
  after "...[truncated]...", as spider_agent's truncate_utf8_tail; `s`
  when it fits.```
  [s max]
  (if (<= (length s) max)
    s
    (do
      (var start (- (length s) max))
      (while (and (< start (length s)) (= 0x80 (band 0xC0 (s start)))) (++ start))
      (string "...[truncated]..." (string/slice s start)))))

(defn scrub
  "`v` with `key`, wherever it appears in a string, replaced by `redacted`."
  [v key]
  (cond
    (or (nil? key) (empty? key)) v
    (string? v) (string/replace-all key redacted v)
    (buffer? v) (string/replace-all key redacted (string v))
    (struct? v) (table/to-struct (tabseq [[k x] :pairs v] k (scrub x key)))
    (table? v) (tabseq [[k x] :pairs v] k (scrub x key))
    (indexed? v) (tuple/slice (map |(scrub $ key) v))
    v))

(defn- pretty
  "JSON value `v` written as serde_json's to_string_pretty writes it (keys sorted), at `indent`."
  [v indent]
  (def inner (string indent "  "))
  (cond
    (dictionary? v)
    (if (empty? v) "{}"
      (string "{\n" (string/join (seq [k :in (sort (map string (keys v)))]
                                   (string inner (json/encode k) ": " (pretty (get v (keyword k) (get v k)) inner)))
                                 ",\n")
              "\n" indent "}"))
    (indexed? v)
    (if (empty? v) "[]"
      (string "[\n" (string/join (map |(string inner (pretty $ inner)) v) ",\n") "\n" indent "]"))
    (= v :null) "null"
    (json/encode v)))

(defn- json-object
  ````The model's answer read as spider_agent's best_effort_parse_json_object
  reads it: the whole text, else its last ```json block, else the text
  without its fences, else its last balanced {...}; nil for none.````
  [text]
  (defn parse [s] (try (json/decode s) ([_] nil)))
  (defn last-object [s]
    # The last balanced object: scanned back from the last "}".
    (when-let [end (last (string/find-all "}" s))]
      (var depth 0)
      (var at nil)
      (var i end)
      (while (and (>= i 0) (nil? at))
        (case (s i)
          (chr "}") (++ depth)
          (chr "{") (do (-- depth) (when (zero? depth) (set at i))))
        (-- i))
      (when at (string/slice s at (inc end)))))
  (def trimmed (string/trim text))
  (def block (when-let [at (last (string/find-all "```json" trimmed))]
               (def from (+ at 7))
               (string/trim (string/slice trimmed from (or (string/find "```" trimmed from) (length trimmed))))))
  (def unfenced (let [a (cond (string/has-prefix? "```json" trimmed) (string/trim (string/slice trimmed 7))
                              (string/has-prefix? "```" trimmed) (string/trim (string/slice trimmed 3))
                              trimmed)]
                  (if (string/has-suffix? "```" a) (string/trim (string/slice a 0 -4)) a)))
  (or (parse text)
      (when block (or (parse block) (when-let [o (last-object block)] (parse o))))
      (parse unfenced)
      (when-let [o (last-object unfenced)] (parse o))))

(defn- infer
  ```One model request for a round: the plan {:label :done :steps
  :extracted} and {:prompt :completion}. Raises spider_agent's words for a
  status that is not a success, a body that is not JSON, an empty message
  or one that holds no JSON object.```
  [scope model system user-content extract-mode]
  (def body (string "{\"model\":" (json/encode (model :model))
                    ",\"messages\":" (json/encode [{:role "system" :content system} {:role "user" :content user-content}])
                    ",\"temperature\":0.1,\"max_tokens\":1024,\"response_format\":{\"type\":\"json_object\"}}"))
  (def r (http/request "POST" (model :endpoint)
                       {:headers (merge {"Content-Type" "application/json"}
                                        (if (model :key) {"Authorization" (string "Bearer " (model :key))} {}))
                        :body body :timeout request-timeout
                        :proxy (http/proxy-for (scope :env) (http/parse-url (model :endpoint)))}))
  (def d (try (json/decode (string (r :body))) ([_] (error "http error: error decoding response body"))))
  (unless (<= 200 (r :status) 299)
    (errorf "remote error %d: API error %d %s (model=%s): %s" (r :status) (r :status) (or (r :reason) "")
            (model :model) (pretty d "")))
  (def message (get-in d [:choices 0 :message] (get-in d [:choices 0 :delta])))
  (def c (when (dictionary? message) (message :content)))
  (def content (cond (string? c) c
                     (indexed? c) (string/join (keep |(when (dictionary? $) (let [t (or ($ :text) ($ :content))] (when (string? t) t))) c))
                     ""))
  (when (empty? (string/trim content)) (error "missing field: choices[0].message.content"))
  (def parsed (or (json-object content) (error "invalid field: assistant content was not a JSON object")))
  (def usage (get d :usage {}))
  (def count |(let [n (or (get usage $0) (get usage $1))] (if (and (number? n) (>= n 0)) n 0)))
  (def label (get parsed :label))
  (def steps (get parsed :steps))
  (def steps (if (indexed? steps) steps []))
  (def given (get parsed :extracted))
  (def extracted
    (cond
      (and (not (nil? given)) (not (and (dictionary? given) (empty? given)))) given
      (not (dictionary? parsed)) parsed
      (and (nil? label) (nil? (get parsed :done)) (nil? (get parsed :steps))) parsed
      extract-mode
      (let [other (tabseq [[k v] :pairs parsed
                           :unless (index-of k [:label :done :steps :memory_ops :extracted :relevant :reasoning])]
                    k v)]
        (if (not (empty? other))
          (table/to-struct other)
          # The values the model filled in, by each field's selector's last part.
          (let [filled (tabseq [step :in steps
                                :let [f (when (dictionary? step) (step :Fill))]
                                :when (and (dictionary? f) (string? (f :selector)) (not (nil? (f :value))))
                                :let [sel (f :selector)
                                      key (string/triml (string/triml (last (string/split " " sel)) "#") ".")]
                                :unless (empty? key)]
                         (keyword key) (f :value))]
            (unless (empty? filled) (table/to-struct filled)))))))
  [{:label (if (string? label) label "automation") :done (= true (get parsed :done)) :steps steps
    :extracted (unless (= extracted :null) extracted)}
   {:prompt (count :prompt_tokens :input_tokens) :completion (count :completion_tokens :output_tokens)}])

# ------------------------------------------------------------------
# Steps

(defn- point-of
  ```The centre of the first element `selector` finds on `page`, scrolled
  into view: [x y] in CSS pixels, nil when none does (or the selector is
  not one).```
  [page selector]
  (def [ok v] (browser/try-evaluate page (string "(() => { let e; try { e = document.querySelector(" (json/encode selector)
                                                 "); } catch (_) { return null; } if (!e) return null; e.scrollIntoView({block: 'center', inline: 'center'}); const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()")))
  (when (and ok (indexed? v)) v))

(defn- mouse [page type x y &opt button clicks]
  (browser/call page "Input.dispatchMouseEvent"
                {:type type :x x :y y :button (or button "none") :buttons (if (and button (= type "mousePressed")) 1 0)
                 :clickCount (or clicks 0)}))

(defn- click-at [page [x y] &opt button clicks]
  (mouse page "mouseMoved" x y)
  (for n 1 (inc (or clicks 1))
    (mouse page "mousePressed" x y (or button "left") n)
    (mouse page "mouseReleased" x y (or button "left") n)))

(defn- hold-at [page [x y] ms]
  (mouse page "mouseMoved" x y)
  (mouse page "mousePressed" x y "left" 1)
  (ev/sleep (/ (min max-wait-ms ms) 1000))
  (mouse page "mouseReleased" x y "left" 1))

(defn- drag [page [fx fy] [tx ty]]
  (mouse page "mouseMoved" fx fy)
  (mouse page "mousePressed" fx fy "left" 1)
  (for i 1 11
    (browser/call page "Input.dispatchMouseEvent"
                  {:type "mouseMoved" :x (+ fx (* (- tx fx) (/ i 10))) :y (+ fy (* (- ty fy) (/ i 10))) :button "left" :buttons 1}))
  (mouse page "mouseReleased" tx ty "left" 1))

(defn bounded
  ```(thunk) in a fiber of its own within `secs` seconds: [:value v],
  [:timeout], or [:error err] for what it raised. Its own deadline and
  errors are told apart from a cancellation of the caller (a stopped cell,
  the call's deadline), which goes on up and takes the fiber with it.```
  [secs thunk]
  (def done (ev/chan 1))
  (def child (ev/go (fn [] (try [:value (ev/with-deadline secs (thunk))]
                             ([err] (if (= err "deadline expired") [:timeout] [:error err]))))
                    nil done))
  (defer (unless (= :dead (fiber/status child)) (ev/cancel child "stopped"))
    (ev/take done))
  (def r (fiber/last-value child))
  (if (= :dead (fiber/status child)) r [:error r]))

(defn- js
  "Evaluate `code` on `page` within `eval-timeout`: nil, or why it failed."
  [page code]
  (match (bounded eval-timeout |(browser/try-evaluate page code))
    [:value [true _]] nil
    [:value [false why]] why
    [:timeout] (string "JS execution timed out after " eval-timeout "s")
    [:error err] (error err)))

(defn- found? [page selector]
  (def [ok v] (browser/try-evaluate page (string "(() => { try { return !!document.querySelector(" (json/encode selector) "); } catch (_) { return false; } })()")))
  (and ok (= v true)))

(defn- cut [s] (tail s 80))

(defn run-step
  ```Run spider_agent's action `action` (a keyword) with `value` on `page`:
  nil once it ran, else why it failed, in spider_agent's words.```
  [page action value]
  (def q |(json/encode $))
  (def text |(when (string? $) $))
  (def field |(when (dictionary? value) (get value $)))
  (def num |(let [v (field $0)] (if (number? v) v $1)))
  (defn on-selector [missing f]
    (if-let [sel (text value)] (f sel) missing))
  (defn clicked [name sel &opt button clicks]
    (if-let [p (point-of page sel)]
      (do (click-at page p button clicks) nil)
      (string (if (= name "Click") "selector not found: " "selector not found or not clickable: ") (cut sel))))
  (case action
    :Click (on-selector "missing or invalid selector" |(clicked "Click" $))
    :ClickAll (on-selector "missing or invalid selector"
                           (fn [sel]
                             (def [ok n] (browser/try-evaluate page (string "(() => { try { return document.querySelectorAll(" (q sel) ").length; } catch (_) { return -1; } })()")))
                             (if (and ok (number? n) (>= n 0))
                               (do (for i 0 n
                                     (def [ok p] (browser/try-evaluate page (string "(() => { const e = document.querySelectorAll(" (q sel) ")[" i "]; if (!e) return null; e.scrollIntoView({block: 'center'}); const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()")))
                                     (when (and ok (indexed? p)) (click-at page p)))
                                 nil)
                               (string "selector not found: " (cut sel)))))
    :ClickPoint (do (click-at page [(num :x 0) (num :y 0)]) nil)
    :ClickHold (if-let [sel (text (field :selector))]
                 (if-let [p (point-of page sel)] (do (hold-at page p (num :hold_ms 500)) nil)
                   (string "selector not found or not clickable: " (cut sel)))
                 "missing selector")
    :ClickHoldPoint (do (hold-at page [(num :x 0) (num :y 0)] (num :hold_ms 500)) nil)
    :DoubleClick (on-selector "missing selector" |(clicked "DoubleClick" $ "left" 2))
    :DoubleClickPoint (do (click-at page [(num :x 0) (num :y 0)] "left" 2) nil)
    :RightClick (on-selector "missing selector" |(clicked "RightClick" $ "right"))
    :RightClickPoint (do (click-at page [(num :x 0) (num :y 0)] "right") nil)
    :ClickAllClickable (run-step page :ClickAll `a, button, [onclick], [role="button"]`)
    :ClickDrag (let [from (text (field :from)) to (text (field :to))]
                 (if (and from to)
                   (let [a (point-of page from) b (when a (point-of page to))]
                     (if (and a b) (do (drag page a b) nil) "one or both selectors not found"))
                   "missing from/to selectors"))
    :ClickDragPoint (do (drag page [(num :from_x 0) (num :from_y 0)] [(num :to_x 0) (num :to_y 0)]) nil)
    :Fill (let [sel (text (field :selector)) v (text (field :value))]
            (if (and sel v)
              (if-let [p (point-of page sel)]
                (do (click-at page p)
                  (if-let [why (js page (string "document.querySelector(" (q sel) ").value = ''"))]
                    (string "clear failed: " why)
                    (do (browser/call page "Input.insertText" {:text v}) nil)))
                (string "selector not found: " (cut sel)))
              "missing selector or value"))
    :Type (if-let [v (text (field :value))] (js page (string "document.activeElement.value += " (q v))) "missing value")
    :Clear (on-selector "missing selector" |(js page (string "document.querySelector(" (q $) ").value = ''")))
    :Press (on-selector "missing key"
                        |(js page (string/join (map (fn [kind] (string "document.activeElement.dispatchEvent(new KeyboardEvent('" kind "', {key: " (q $) ", bubbles: true}));"))
                                                    ["keydown" "keypress" "keyup"]))))
    :KeyDown (on-selector "missing key" |(js page (string "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {key: " (q $) ", bubbles: true}))")))
    :KeyUp (on-selector "missing key" |(js page (string "document.activeElement.dispatchEvent(new KeyboardEvent('keyup', {key: " (q $) ", bubbles: true}))")))
    :ScrollX (js page (string "window.scrollBy(" (if (number? value) (math/trunc value) 0) ", 0)"))
    :ScrollY (js page (string "window.scrollBy(0, " (if (number? value) (math/trunc value) 300) ")"))
    :ScrollTo (if-let [sel (text (field :selector))]
                (js page (string "document.querySelector(" (q sel) ")?.scrollIntoView({behavior: 'smooth', block: 'center'})"))
                "missing selector")
    :ScrollToPoint (js page (string "window.scrollTo(" (math/trunc (num :x 0)) ", " (math/trunc (num :y 0)) ")"))
    :InfiniteScroll (do
                      (var why nil)
                      (for i 0 (min 100 (if (and (number? value) (>= value 0)) value 5))
                        (unless why
                          (when-let [w (js page "window.scrollTo(0, document.body.scrollHeight)")]
                            (set why (string "failed at scroll " (inc i) ": " w)))
                          (unless why (ev/sleep 0.5))))
                      why)
    :Wait (do (ev/sleep (/ (min max-wait-ms (if (and (number? value) (>= value 0)) value 1000)) 1000)) nil)
    :WaitFor (on-selector "missing selector"
                          (fn [sel]
                            (var hit false)
                            (for _ 0 50 (unless hit (if (found? page sel) (set hit true) (ev/sleep 0.1))))
                            (unless hit (string "timed out waiting for: " (cut sel)))))
    :WaitForWithTimeout (if-let [sel (text (field :selector))]
                          (let [timeout (min max-wait-ms (num :timeout 5000))]
                            (var hit false)
                            (for _ 0 (div timeout 100) (unless hit (if (found? page sel) (set hit true) (ev/sleep 0.1))))
                            (unless hit (string "timed out after " timeout "ms: " (cut sel))))
                          "missing selector")
    :WaitForAndClick (on-selector "missing selector"
                                  (fn [sel]
                                    (var p nil)
                                    (for _ 0 50 (unless p (if-let [at (point-of page sel)] (set p at) (ev/sleep 0.1))))
                                    (if p (do (click-at page p) nil) (string "timed out waiting for: " (cut sel)))))
    :WaitForNavigation (do (js page browser/ready-js) nil)
    :WaitForLoad (match (bounded (/ (min 60000 (num :timeout 15000)) 1000) |(browser/try-evaluate page browser/ready-js))
                   [:error err] (error err)
                   _ nil)
    # The protocol has no network-idle wait of its own: the load is waited for.
    :WaitForNetworkIdle (run-step page :WaitForLoad {:timeout (num :timeout 30000)})
    :WaitForNetworkAlmostIdle (run-step page :WaitForLoad {:timeout (num :timeout 30000)})
    :WaitForDom (let [timeout (min 5000 (num :timeout 5000)) sel (text (field :selector))]
                  (ev/sleep (/ timeout 1000))
                  (when (and sel (not (found? page sel)))
                    (string "selector not found after " timeout "ms: " (cut sel))))
    :Navigate (if-let [url (text value)]
                (match (bounded 30 |(browser/try-navigate page url))
                  [:value [true _]] nil
                  [:timeout] (string "navigation timed out after 30s: " (cut url))
                  [:value _] (string "navigation failed: " (cut url))
                  [:error err] (error err))
                "missing URL")
    :GoBack (js page "window.history.back()")
    :GoForward (js page "window.history.forward()")
    :Reload (js page "window.location.reload()")
    :Hover (on-selector "missing selector" |(js page (string "document.querySelector(" (q $) ")?.dispatchEvent(new MouseEvent('mouseover', {bubbles: true}))")))
    :HoverPoint (do (mouse page "mouseMoved" (num :x 0) (num :y 0)) nil)
    :Select (let [sel (text (field :selector)) v (text (field :value))]
              (if (and sel v)
                (js page (string "document.querySelector(" (q sel) ").value = " (q v) "; document.querySelector(" (q sel) ").dispatchEvent(new Event('change', {bubbles: true}))"))
                "missing selector or value"))
    :Focus (on-selector "missing selector" |(js page (string "document.querySelector(" (q $) ")?.focus()")))
    :Blur (on-selector "missing selector" |(js page (string "document.querySelector(" (q $) ")?.blur()")))
    :Evaluate (if-let [code (text value)]
                (when-let [why (js page code)] (string "JS error: " (tail why 150)))
                "missing JS code")
    # A step with an output (a crawl's, made absolute under the session's
    # directory) saves the png there; the model's own steps name none.
    :Screenshot (when-let [out (text (field :output))]
                  (def transparent (= true (field :omit_background)))
                  (when transparent
                    (browser/call page "Emulation.setDefaultBackgroundColorOverride" {:color {:r 0 :g 0 :b 0 :a 0}}))
                  (def size (when (= true (field :full_page)) (get (browser/call page "Page.getLayoutMetrics") :cssContentSize)))
                  (def data ((browser/call page "Page.captureScreenshot"
                                           (if size
                                             {:format "png" :captureBeyondViewport true
                                              :clip {:x 0 :y 0 :width (size :width) :height (size :height) :scale 1}}
                                             {:format "png"}))
                              :data))
                  (when transparent (browser/call page "Emulation.setDefaultBackgroundColorOverride" {}))
                  (var at "")
                  (each part (slice (string/split "/" out) 1 -2)
                    (set at (string at "/" part))
                    (unless (os/stat at) (os/mkdir at)))
                  (match (protect (spit out (http/base64-decode data)))
                    [true _] nil
                    [false err] (string "screenshot not saved: " err)))
    :SetViewport (if (dictionary? value)
                   (do (browser/call page "Emulation.setDeviceMetricsOverride"
                                     {:width (max 1 (min 16384 (math/trunc (num :width 1280))))
                                      :height (max 1 (min 16384 (math/trunc (num :height 960))))
                                      :deviceScaleFactor (num :device_scale_factor 2.0) :mobile (= true (field :mobile))})
                     nil)
                   "missing viewport object")
    :ValidateChain nil
    "unknown action"))

# ------------------------------------------------------------------
# Rounds

(defn- user-prompt
  "spider_agent's build_user_prompt, without session memory."
  [url-input url title html round stagnated stuck blocklist extra extract-only]
  (def out @"")
  (buffer/push out "RUN CONTEXT:\n- url_input: " url-input "\n- round: " (string (inc round))
               "\n- stagnated: " (if stagnated "true" "false") "\n\n")
  (unless (empty? url) (buffer/push out "CURRENT URL:\n" url "\n\n"))
  (unless (empty? title) (buffer/push out "PAGE TITLE:\n" title "\n\n"))
  (unless (empty? html) (buffer/push out "HTML CONTEXT:\n" html "\n\n"))
  (when (and extra (not (empty? (string/trim extra))))
    (buffer/push out "---\nUSER INSTRUCTIONS:\n" (string/trim extra) "\n\n"))
  (when (>= stuck 3)
    (buffer/push out "--- ACTION LOOP DETECTED ---\n"
                 "You have repeated the EXACT same actions " (string stuck) " consecutive rounds with ZERO progress.\n"
                 "Your current approach is NOT WORKING. You MUST change strategy NOW:\n"
                 "1. Use Evaluate to inspect DOM state - read element text, check CSS classes, find the actual button/element state\n"
                 "2. Try completely different selectors or use ClickPoint at exact pixel coordinates\n"
                 "3. If clicking a button repeatedly does nothing, the task may have FAILED - look for error messages, try refreshing the page\n"
                 "4. If you think you won/completed something but Verify does not advance, you likely LOST or the answer was wrong - retry\n"
                 "5. Do NOT repeat the same steps again. Your next response MUST contain different actions.\n\n"))
  (unless (empty? blocklist)
    (buffer/push out "LOOP BLOCKLIST (DO NOT REPEAT THESE EXACT ACTIONS):\n")
    (each b (take 10 blocklist) (buffer/push out "- " b "\n"))
    (buffer/push out "Use different selectors/coordinates, or switch interaction method entirely.\n\n"))
  (buffer/push out (if extract-only
                     "TASK:\nExtract structured data from the page above. Return JSON with label, done: true, steps: [], and extracted data.\n"
                     "TASK:\nReturn the next automation steps as a single JSON object (no prose).\n"))
  (string out))

(defn- blocklist-of
  "spider_agent's summary of a repeated plan's steps: at most 10, each once."
  [steps]
  (def out @[])
  (each step steps
    (when (dictionary? step)
      (eachp [action v] step
        (def summary
          (cond
            (string? v) (string action ": selector=" v)
            (and (dictionary? v) (string? (v :selector))) (string action ": selector=" (v :selector))
            (and (dictionary? v) (number? (v :x)) (number? (v :y))) (string/format "%s: point=(%.1f, %.1f)" action (v :x) (v :y))
            (let [r (tail (json/encode v) 100)] (if (empty? r) (string action) (string action ": " r)))))
        (when (and (< (length out) 10) (not (index-of summary out))) (array/push out summary)))))
  out)

(defn rounds
  ```spider_agent's engine on `page` (loaded from `url-input`) with `model`
  ({:endpoint :model :key}): up to `max-rounds` rounds, `extra` the user
  instructions every round carries, `extract` an extraction asked of the
  model. `usage` (a table of :llm-calls :prompt-tokens :completion-tokens
  :total-tokens) and `outcome` (:steps, :calls) grow as it goes. Returns
  {:label :success :error :extracted}, :error a round's model failure or
  the rounds running out.```
  [scope page url-input model max-rounds extra &named extract usage outcome]
  (def extract-only (and extract (<= max-rounds 1)))
  (def screenshots (and (vision/supports-vision? (model :model)) (not extract-only)))
  (var label "automation")
  (var extracted nil)
  (var last-sig nil)
  (var feedback nil)
  (var stuck 0)
  (var blocklist @[])
  (def recent @[])
  (var result nil)
  (var round 0)
  (while (and (nil? result) (< round max-rounds))
    (def html (tail (browser/evaluate page (string "(" clean-js ")(" (if (zero? round) "false" "true") ")")) html-max-bytes))
    (def url-now (let [u (browser/evaluate page "location.href")] (if (or (nil? u) (empty? u)) url-input u)))
    (def title (or (browser/evaluate page "document.title") ""))
    (def shot
      (when screenshots
        # A failed screenshot leaves the round text-only.
        (def r (bounded 15 |(browser/call page "Page.captureScreenshot"
                                          (if (zero? round) {:format "png"} {:format "png" :captureBeyondViewport true}))))
        (when (and (= :value (r 0)) (string? (get (r 1) :data))) (string "data:image/png;base64," ((r 1) :data)))))
    (def sig [url-now title (length html) (string/slice html (max 0 (- (length html) 2048)))])
    (def stagnated (= sig last-sig))
    (set last-sig sig)
    (def system
      (if extract-only
        (string extraction-system-prompt "\nExtraction instructions: " (string/trim extract) "\n")
        system-prompt))
    (def system
      (if shot
        system
        (string (->> system
                     (string/replace "- Screenshot of current page state (may be omitted in text-only rounds)\n"
                                     "- No screenshot is provided this round; use URL/title/HTML context.\n")
                     (string/replace-all "→ visible in screenshot" "→ visible in next round context"))
                "\n\n---\nMODE: TEXT-ONLY (no screenshot available for this model/config). Use HTML context and memory only.\n")))
    (def text (user-prompt url-input url-now title html round stagnated stuck blocklist
                           (string (or feedback "") (or extra "")) extract-only))
    (set feedback nil)
    (def content (if shot [{:type "text" :text text} {:type "image_url" :image_url {:url shot}}] [{:type "text" :text text}]))
    (var answer nil)
    (var failure nil)
    (for attempt 0 attempts
      (unless answer
        (def r (bounded (+ request-timeout 1) |(infer scope model system content extract)))
        (if (= :value (r 0))
          (set answer (r 1))
          (do (set failure (if (= :timeout (r 0)) "http error: operation timed out" (r 1)))
            (when (< (inc attempt) attempts) (ev/sleep (* 1 (blshift 1 attempt))))))))
    (if (nil? answer)
      (set result {:label label :success false :extracted extracted
                   :error (string "LLM inference failed on round " (inc round) ": " failure)})
      (let [[plan used] answer]
        (put usage :llm-calls (inc (usage :llm-calls)))
        (put usage :prompt-tokens (+ (usage :prompt-tokens) (used :prompt)))
        (put usage :completion-tokens (+ (usage :completion-tokens) (used :completion)))
        (put usage :total-tokens (+ (usage :total-tokens) (used :prompt) (used :completion)))
        (put outcome :calls (usage :llm-calls))
        (set label (plan :label))
        # A repeated plan: its steps, an Evaluate's code aside.
        (def shape (string/format "%j" (seq [s :in (plan :steps) :when (dictionary? s) [k v] :pairs s]
                                         [k (if (= k :Evaluate) nil v)])))
        (array/push recent shape)
        (when (> (length recent) 10) (array/remove recent 0))
        (set stuck (length (take-while |(= $ shape) (reverse recent))))
        (cond (>= stuck 3) (set blocklist (blocklist-of (plan :steps)))
              (not stagnated) (set blocklist @[]))
        (unless (nil? (plan :extracted)) (set extracted (plan :extracted)))
        (cond
          (>= stuck 5)
          (do (js page inspect-js) (array/clear recent) (set stuck 0))
          (not (empty? (plan :steps)))
          (let [lines @[]]
            (var failed false)
            (each step (plan :steps)
              (when (dictionary? step)
                (eachp [action v] step
                  (if (= action :OpenPage)
                    # Spider opens these in new tabs a crawl follows; a single page has none.
                    (do (put outcome :steps (inc (outcome :steps))) (array/push lines (string "- OpenPage → ok")))
                    (let [why (run-step page action v)]
                      (if why
                        (do (set failed true) (array/push lines (string "- " action " → FAILED: " why)))
                        (do (put outcome :steps (inc (outcome :steps))) (array/push lines (string "- " action " → ok")))))))))
            (browser/evaluate page browser/ready-js)
            (when failed (set feedback (string "PREVIOUS ACTION RESULTS:\n" (string/join lines "\n") "\n\n")))))
        (if (plan :done)
          (set result {:label label :success true :extracted extracted})
          (ev/sleep 0.35))))
    (++ round))
  (or result {:label label :success false :extracted extracted
              :error (string "automation did not complete within " max-rounds " round(s)")}))

(defn automate
  ```Drive `url` toward `goal` with `model` ({:endpoint :model :key}) in a
  fresh browser with `identity` and `jar`'s cookies. Options: :max-steps,
  :extract (what the model returns as :extracted once done), :max-chars,
  :timeout, :journal, :resolve (fn [base ref] -> an absolute link or nil,
  for the final page's markdown) and :outcome, a table the counts for
  telemetry go in as they happen (:steps run, :calls made). Returns {:url
  :final-url :title :label :success :steps :error :extracted :usage
  {:llm-calls :prompt-tokens :completion-tokens :total-tokens} :markdown
  :truncated :text}; the key is scrubbed from it and from an error.```
  [scope url goal model &named max-steps extract max-chars timeout identity jar journal resolve outcome]
  (def outcome (or outcome @{}))
  (put outcome :steps 0)
  (put outcome :calls 0)
  (def usage @{:llm-calls 0 :prompt-tokens 0 :completion-tokens 0 :total-tokens 0})
  (def key (model :key))
  (def [r _]
    (try
      (browser/with-page scope {:url url :identity identity :jar jar :timeout timeout
                                :journal journal :doing "automating"}
        (fn [page]
          (merge (rounds scope page url model max-steps (string "The goal: " goal)
                         :extract extract :usage usage :outcome outcome)
                 {:title (browser/evaluate page "document.title") :final-url (browser/evaluate page "location.href")
                  :html (browser/evaluate page "document.documentElement.outerHTML")})))
      ([err f]
        # The key never leaves in an error, whatever echoed it.
        (if (and key (string? err) (string/find key err)) (error (scrub err key)) (propagate err f)))))
  (def steps (outcome :steps))
  (def final-url (r :final-url))
  (def [shown truncated]
    (wr/truncate ((wr/html->markdown (r :html) |(resolve final-url $)) :markdown) max-chars))
  (def status (cond (r :error) (string "did not finish: " (r :error)) (r :success) "done" "stopped before the goal was reached"))
  (def calls (usage :llm-calls))
  (scrub {:url url :final-url final-url :title (r :title) :label (r :label) :success (r :success) :steps steps
          :error (r :error) :extracted (r :extracted) :usage (table/to-struct usage)
          :markdown shown :truncated truncated
          :text (string "Automated " final-url " in " steps " step" (if (= steps 1) "" "s") " over " calls
                        " model call" (if (= calls 1) "" "s") " (" status "; " (usage :total-tokens) " tokens): "
                        (r :label) "\n\n" shown)}
         key))
