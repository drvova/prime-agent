# The one way the host calls into a session's sandboxed worker: a tool call (or a cell's
# command) becomes worker source, evaluated through the session's evaluate
# (fn [source timeout-seconds] text, agent/isolation.janet session-evaluator), so it runs
# under the session's native policy exactly like the model's eval.

# A value as source that reads back as that value: arrays and tables (a tuple would read
# as a call).
(defn- literal [v]
  (cond
    (indexed? v) (array ;(map literal v))
    (dictionary? v) (tabseq [[k x] :pairs v] k (literal x))
    v))
(defn- source-of [v] (string/format "%j" (literal v)))

# A cell's :worker source as the body of a function of name, applied to value.
(defn worker-program [source name value]
  (string "((fn [" name "]\n" source "\n) " (source-of value) ")"))

# (f :field value ...) of a call's arguments, under dyns {key value} when given.
(defn- worker-call [f args dyns]
  (def call (string "(" f (string/join (seq [[k v] :pairs args] (string " " (source-of k) " " (source-of v)))) ")"))
  (if dyns
    (string "(with-dyns [" (string/join (seq [[k v] :pairs dyns] (string (source-of k) " " (source-of v))) " ")
            "] " call ")")
    call))

# A result of content blocks crosses from the worker as an envelope, so its blocks
# survive the trip: the marker, then JSON {:text s} or {:content blocks}. Images stay in
# the host as attachments (a cell's reply is capped at 1MB).
(def- envelope-marker "\x1Eomp-tool\x1E")

(defn tool-envelope [value]
  (string envelope-marker (json-encode (if (bytes? value) {:text (string value)} value))))

# A cell's text whose last part is an envelope, as text or {:content blocks};
# attachment (fn [n]) -> {:mime :data} gives back the images the host kept.
(defn- tool-unwrap [text attachment]
  (if-let [at (last (string/find-all envelope-marker text))]
    (let [prefix (string/slice text 0 at)
          value (json-decode (string/slice text (+ at (length envelope-marker))))]
      (if (value :text)
        (string prefix (value :text))
        (let [blocks (seq [b :in (value :content)]
                       (if (= "image" (b :type))
                         (if-let [image (if (b :data) b (and attachment (attachment (b :attachment))))]
                           {:type :image :mime (image :mime) :data (image :data)}
                           {:type :text :text "[image no longer available]"})
                         {:type :text :text (b :text)}))]
          (when (and (not (empty? prefix)) (= :text (get-in blocks [0 :type])))
            (put blocks 0 {:type :text :text (string prefix (get-in blocks [0 :text]))}))
          {:content blocks})))
    text))

(defn worker-tool
  "The model tool declared by spec, run in the session's worker through evaluate. spec:
  {:name :description :params | :schema} and either :fn, the worker function called with the
  arguments as :field value pairs, or :worker, source run with `args` bound (a cell's
  tool); :timeout seconds or (fn [args] seconds) (default the session's); :dyns {key
  value} bound around the call; :blocks true for a result of content blocks, whose images
  come back through attachment."
  [spec evaluate &named attachment]
  (def {:fn f :worker source :timeout timeout :dyns dyns :blocks blocks} spec)
  {:name (spec :name) :description (spec :description) :params (spec :params) :schema (spec :schema)
   :run (fn [args]
          (def call (if source (worker-program source "args" args) (worker-call f args dyns)))
          (def text (evaluate (if blocks (string "(tool-envelope " call ")") call)
                              (if (function? timeout) (timeout args) timeout)))
          (if blocks (tool-unwrap text attachment) text))})
