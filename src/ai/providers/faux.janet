# Faux: scripted turns for tests and offline runs.

(import ../turn :as turn)

(defn stream-turn
  ```Answers from a script held in the request (:script, an array the turns
  are taken from in order). Each scripted turn is {:text s :code s-or-list}
  (with :usage, the counts its reply reports), or {:error text}, a request that fails with that error after streaming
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
  {:message {:role :assistant :text (get step :text "") :calls (tuple/slice calls)}
   :usage (table/to-struct (merge (turn/new-usage) (get step :usage {}))) :stop (if (empty? calls) :stop :tool-use)})
