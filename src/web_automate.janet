# `(web-automate url goal)`: a model-driven browser automation (pa-core's
# web_crawl/automate.rs, which runs spider_agent's engine). Each round the
# page (its URL, title and cleaned HTML) and the goal go to the
# OpenAI-compatible chat-completions endpoint the user's `web.crawl.ai`
# names; the steps the model answers with run on the page (click, fill,
# type, press, scroll, wait, navigate, evaluate), until the model says it
# is done or after :max-steps rounds. The final page is read as web-read
# reads one.
#
# Off unless the user turned it on (./web_identity `model`): it spends model
# tokens on the user's account. The key is read at each call, sent only to
# the configured endpoint, and scrubbed from everything the call returns or
# raises, so neither the transcript nor telemetry sees it. The page is
# ./web_browser's: contained, killed when the call ends or its cell stops.

(import ./web_browser :as browser)
(import ./web_read :as wr)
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
(def- max-html-chars "The most of a page's cleaned HTML one model request carries." 60000)
(def- max-wait-ms "The longest Wait step, in milliseconds." 10000)
(def redacted "What the key reads as wherever it would have appeared." "[redacted key]")

(def- system-prompt
  ```What the model is told: the protocol of one round.```
  `You drive a web browser toward a goal. Each turn you get the page's URL, title and cleaned HTML, and the goal. Answer with one JSON object and nothing else:
{"label": "what you are doing, a few words", "done": false, "steps": [...], "extracted": null}
Each step is one of: {"Click": "<css selector>"}, {"Fill": {"selector": "<css selector>", "value": "<text>"}}, {"Type": "<text typed into the focused element>"}, {"Press": "<key, e.g. Enter>"}, {"Scroll": <pixels down, negative up>}, {"Wait": <milliseconds>}, {"Navigate": "<url>"}, {"Evaluate": "<javascript>"}.
Set "done" to true, with no steps, once the goal is reached (or cannot be). When asked to extract, put what was asked for in "extracted" as JSON.`)

(def- clean-js
  "The page's HTML without scripts, styles and comments."
  `(() => { const d = document.documentElement.cloneNode(true); d.querySelectorAll('script,style,noscript,template,svg,link,meta').forEach((n) => n.remove()); return d.outerHTML.replace(/<!--[\s\S]*?-->/g, '').replace(/\s+/g, ' '); })()`)

(defn- scrub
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

(defn- ask-model
  ```One chat completion: the model's message text and the usage. Raises
  with the endpoint's answer when it is not a completion.```
  [scope model messages]
  (def r (http/request "POST" (model :endpoint)
                       {:headers (merge {"Content-Type" "application/json"}
                                        (if (model :key) {"Authorization" (string "Bearer " (model :key))} {}))
                        :body (json/encode {:model (model :model) :messages messages :temperature 0})
                        :timeout request-timeout
                        :proxy (http/proxy-for (scope :env) (http/parse-url (model :endpoint)))}))
  (def body (string (r :body)))
  (unless (= 200 (r :status))
    (errorf "the automation failed: the model endpoint answered %d: %s" (r :status) (string/slice body 0 (min (length body) 2000))))
  (def d (try (json/decode body) ([_] (errorf "the automation failed: the model endpoint's answer is not JSON: %s" (string/slice body 0 (min (length body) 2000))))))
  (def text (get-in d [:choices 0 :message :content]))
  (unless (string? text) (errorf "the automation failed: the model endpoint's answer has no message: %s" (string/slice body 0 (min (length body) 2000))))
  [text (d :usage)])

(defn- plan-of
  "The model's answer read as its plan: {:label :done :steps :extracted}; nil when it is not one."
  [text]
  # A model may fence its JSON.
  (def start (string/find "{" text))
  (def end (last (string/find-all "}" text)))
  (when (and start end)
    (def d (try (json/decode (string/slice text start (inc end))) ([_] nil)))
    (when (dictionary? d) d)))

(defn- run-step
  ```Run one step of the model's on `page`: nil once it ran, else why it
  could not (no element matches, the page raised, a load failed, a step
  that does not exist).```
  [page step]
  (def [kind arg] (if (dictionary? step) (or (first (pairs step)) [nil nil]) [nil nil]))
  (def q |(json/encode $))
  (defn on-element [selector action]
    (def [ok why] (browser/try-evaluate page (string "(() => { const e = document.querySelector(" (q (string selector))
                                                    "); if (!e) return 'no element matches ' + " (q (string selector))
                                                    "; " action " return null; })()")))
    (if ok (when (string? why) why) why))
  (def failed
    (case kind
      :Click (on-element arg "e.scrollIntoView({block: 'center'}); e.click();")
      :Fill (if (dictionary? arg)
              (on-element (arg :selector) (string "e.focus(); e.value = " (q (string (arg :value)))
                                                  "; e.dispatchEvent(new Event('input', {bubbles: true})); e.dispatchEvent(new Event('change', {bubbles: true}));"))
              (string "a Fill step is {\"selector\": ..., \"value\": ...}: " (json/encode step)))
      :Type (do (browser/call page "Input.insertText" {:text (string arg)}) nil)
      :Press (do (each type ["keyDown" "keyUp"]
                   (browser/call page "Input.dispatchKeyEvent"
                                 (merge {:type type :key (string arg)}
                                        (if (= arg "Enter") {:code "Enter" :windowsVirtualKeyCode 13 :text (if (= type "keyDown") "\r" "")} {}))))
               nil)
      :Scroll (let [[ok why] (browser/try-evaluate page (string "window.scrollBy(0, " (if (number? arg) arg 0) ")"))] (unless ok why))
      :Wait (do (ev/sleep (/ (min max-wait-ms (max 0 (if (number? arg) arg 0))) 1000)) nil)
      :Navigate (let [[ok why] (browser/try-navigate page (string arg))] (unless ok why))
      :Evaluate (let [[ok why] (browser/try-evaluate page (string arg))] (unless ok why))
      (string "the model asked for a step that does not exist: " (json/encode step))))
  (browser/evaluate page browser/ready-js)
  failed)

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
          (var label "")
          (var success false)
          (var failure nil)
          (var extracted nil)
          (var round 0)
          (while (and (< round max-steps) (not success) (not failure))
            (++ round)
            (def html (browser/evaluate page clean-js))
            (def html (string/slice html 0 (min (length html) max-html-chars)))
            (def [text used]
              (ask-model scope model
                              [{:role "system" :content system-prompt}
                               {:role "user"
                                :content (string "The goal: " goal "\n"
                                                 (if extract (string "Extract, once done: " extract "\n") "")
                                                 "Round " round " of " max-steps ".\nURL: " (browser/evaluate page "location.href")
                                                 "\nTitle: " (browser/evaluate page "document.title") "\nHTML:\n" html)}]))
            (put usage :llm-calls (inc (usage :llm-calls)))
            (put outcome :calls (usage :llm-calls))
            (each [k from] [[:prompt-tokens :prompt_tokens] [:completion-tokens :completion_tokens] [:total-tokens :total_tokens]]
              (when-let [n (get used from)] (when (number? n) (put usage k (+ (usage k) n)))))
            (if-let [plan (plan-of text)]
              (do
                (set label (string (or (plan :label) "")))
                (when (not= :null (get plan :extracted :null)) (set extracted (plan :extracted)))
                (each step (or (plan :steps) [])
                  (unless failure
                    (if-let [why (run-step page step)]
                      (set failure why)
                      (put outcome :steps (inc (outcome :steps))))))
                (when (= true (plan :done)) (set success true)))
              (set failure (string "the model's answer is not a plan: " (string/slice text 0 (min (length text) 500))))))
          {:label label :success success :error failure :extracted extracted
           :title (browser/evaluate page "document.title") :final-url (browser/evaluate page "location.href")
           :html (browser/evaluate page "document.documentElement.outerHTML")}))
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
