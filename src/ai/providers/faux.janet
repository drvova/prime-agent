# Faux: scripted turns for tests and offline runs.

(import ../turn :as turn)
(import ../../std/json :as json)

(defn- chars
  "The characters (UTF-8 code points) of text `s`."
  [s]
  (count |(not= 0x80 (band $ 0xC0)) s))

(defn- assistant-text [m]
  (string/join [;(if (empty? (get m :text "")) [] [(m :text)])
                ;(map |(string "eval:" (json/encode {:code ($ :code)})) (get m :calls []))] "\n"))

(defn- estimate
  ```The usage the faux provider reports for a reply when its script names
  none (pa-ai faux `with_usage_estimate`, without the prompt cache): the
  request's serialized prompt (system, then each message as role:text,
  then the tool) and the reply, each by chars/4 rounded up.```
  [request reply]
  (def prompt (string/join [;(if-let [s (request :system)] [(string "system:" s)] [])
                            ;(map |(case ($ :role)
                                     :assistant (string "assistant:" (assistant-text $))
                                     :tool (string "toolResult:eval\n" (get $ :text ""))
                                     (string "user:" (get $ :text "")))
                                  (get request :messages []))
                            (string "tools:" (json/encode [{:name "eval" :description turn/eval-tool-doc
                                                            :parameters turn/eval-schema}]))]
                           "\n\n"))
  (def input (math/ceil (/ (chars prompt) 4)))
  {:input input :output (math/ceil (/ (chars (assistant-text reply)) 4)) :cache-read 0 :cache-write 0})

(defn stream-turn
  ```Answers from a script held in the request (:script, an array the turns
  are taken from in order). Each scripted turn is {:text s :code s-or-list}
  (with :usage, the counts its reply reports, else the faux estimate of the
  request and reply), or {:error text}, a request that fails with that error after streaming
  any :text. A turn with :delayMs waits that long before it answers (a held
  reply a test aborts, as Rust's faux script's `delayMs`). A turn given as a
  table records the messages its request carried as :seen, and one with
  :gate (a channel) answers only once something is given to it.```
  [target request on-event]
  (def script (or (request :script) (error "provider: the faux model has no script")))
  (when (empty? script) (error "provider: the faux script is exhausted"))
  (def step (first script))
  (array/remove script 0)
  (when (table? step) (put step :seen (request :messages)))
  (when-let [ms (step :delayMs)] (ev/sleep (/ ms 1000)))
  (when-let [gate (get step :gate)] (ev/take gate))
  (def codes (let [c (get step :code)] (cond (nil? c) [] (string? c) [c] c)))
  (def calls (map (fn [c] {:id (string "call_" (hash c) "_" (length script)) :code c}) codes))
  (when-let [t (step :text)] (on-event {:type :text :delta t}))
  (when-let [e (step :error)] (error e))
  (each c calls (on-event (merge {:type :call} c)))
  (def message {:role :assistant :text (get step :text "") :calls (tuple/slice calls)})
  {:message message
   :usage (table/to-struct (merge (turn/new-usage) (or (step :usage) (estimate request message))))
   :stop (if (empty? calls) :stop :tool-use)})
