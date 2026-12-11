# Learned per-project noise shapes (pa-core `kernel/spill/noise.rs`): line
# shapes (digits, hex and spacing normalized, `spill_preview/line-shape`)
# that every run of a tool family prints and nobody reads (build banners,
# progress bars, test-harness prefixes, timestamps). A preview folds a run
# of them into one `[… N noise lines …]` marker.
#
# The estimator is a decaying count per (family, shape): each distinct
# output a shape appears in adds one, older runs weigh `decay` less per run.
# A shape is noise once its count reaches `promote-at` (about three runs),
# and never if it was ever seen on, or right beside, a failure line. The
# set a session previews with is a snapshot taken at its start, so its
# previews (and the request views built from them) never churn mid-session;
# what the session learns is saved on a background thread for the next one,
# under `<agent dir>/preview-noise/<project hash>.json` (the Rust store's
# format, schema 1).
#
# The estimator belongs to the project, not to a session: the sessions of
# one project in this process share one (as they share its file), so none
# of them saves over what another learned. Each keeps its own snapshot.

(import ./spill_preview :as spill-preview)
(import ./std/json :as json)
(import ./std/sha256 :as sha256)
(import ./std/deadline :as deadline)
(import ./locked_file :as locked-file)

(def- decay "Weight an older run keeps per newer run." 0.9)
(def- promote-at "The decayed count at which a shape is noise (three runs: 1 + 0.9 + 0.81)." 2.7)
(def- max-shapes "Shapes tracked per family (the weakest are dropped past it)." 400)
(def- max-seen "Outputs remembered as folded in, per project, before the memory starts over." 4096)
(def load-budget "How long a session start waits for the stored shapes, in seconds." 0.05)
(def- schema 1)

(defn learned
  "An empty estimator: family -> shape -> @{:count :tainted}."
  []
  @{:families @{}})

(defn observe
  "Fold one output `text` of `family` into estimator `l`; returns how many shapes it promoted to noise."
  [l family text]
  (def lines (spill-preview/lines-of text))
  (def failing (map spill-preview/failure-line? lines))
  (def present @{})
  (eachp [at line] lines
    (def shape (spill-preview/line-shape line))
    (unless (empty? shape)
      (def near (or (failing at) (and (pos? at) (failing (dec at))) (get failing (inc at) false)))
      (put present shape (or (present shape) near))))
  (unless (get-in l [:families family]) (put-in l [:families family] @{}))
  (def shapes (get-in l [:families family]))
  (each stats shapes (put stats :count (* decay (stats :count))))
  (var promoted 0)
  (eachp [shape near] present
    (unless (shapes shape) (put shapes shape @{:count 0 :tainted false}))
    (def stats (shapes shape))
    (def was-noise (and (not (stats :tainted)) (>= (stats :count) promote-at)))
    (put stats :count (+ 1 (stats :count)))
    (put stats :tainted (or (stats :tainted) near))
    (when (and (not was-noise) (not (stats :tainted)) (>= (stats :count) promote-at))
      (++ promoted)))
  (when (> (length shapes) max-shapes)
    (def ranked (sort (map |[(($ 1) :count) ($ 0)] (pairs shapes))))
    (each [_ shape] (array/slice ranked 0 (- (length shapes) max-shapes))
      (put shapes shape nil)))
  promoted)

(defn noise
  "The noise set of `family` in estimator `l`: a table of its noise shapes."
  [l family]
  (tabseq [[shape stats] :pairs (get-in l [:families family] {})
           :when (and (not (stats :tainted)) (>= (stats :count) promote-at))]
    shape true))

(defn- copy [l]
  @{:families (tabseq [[family shapes] :pairs (l :families)]
                family (tabseq [[shape stats] :pairs shapes] shape (table ;(kvs stats))))})

(defn- decoded
  "An estimator from its stored JSON, or nil when it is not schema 1."
  [d]
  (when (and (dictionary? d) (= schema (d :schema)) (dictionary? (d :families)))
    @{:families (tabseq [[family shapes] :pairs (d :families) :when (dictionary? shapes)]
                  (string family)
                  (tabseq [[shape stats] :pairs shapes :when (and (dictionary? stats) (number? (stats :count)))]
                    (string shape) @{:count (stats :count) :tainted (= true (stats :tainted))}))}))

# ------------------------------------------------------------------
# A session's learner

(def- projects "Each project's live estimator in this process, by its store's path." @{})

(defn for-project
  ```The learner of the project at `project`, stored under `agent-dir`: every
  learner of one project in this process shares one estimator. Its snapshot
  is empty until `load`.```
  [agent-dir project]
  (def path (string agent-dir "/preview-noise/" (string/slice (sha256/digest project) 0 16) ".json"))
  (unless (projects path) (put projects path @{:path path :live (learned) :read false :seen @{}}))
  (def p (projects path))
  @{:project p :snapshot (learned) :sets @{} :previews (table/weak-keys 64)})

(defn load
  ```Freeze the learner's snapshot from its project's shapes, reading the
  stored ones first on a thread when no learner of the project in this
  process has, waiting at most `budget` seconds (`load-budget`). A read that
  outlives the budget finishes on its own; until it has, nothing is saved
  (a store that did not answer is never overwritten by what one session
  learned). Returns the learner.```
  [learner &opt budget]
  (def p (learner :project))
  (unless (p :read)
    (unless (p :reading)
      (def done (ev/chan))
      (put p :reading done)
      (def ch (ev/thread-chan 1))
      (def path (p :path))
      (ev/thread (fn [] (ev/give ch (try (json/decode (slurp path)) ([_] nil)))) nil :n)
      (ev/go (fn []
               # What a session learned while the store did not answer was
               # never saved: the stored shapes replace it.
               (when-let [stored (decoded (ev/take ch))] (put p :live stored))
               (put p :read true)
               (put p :reading nil)
               (ev/chan-close done))))
    (deadline/within (or budget load-budget) |(ev/take (p :reading))))
  (put learner :snapshot (copy (p :live)))
  (put learner :sets @{})
  learner)

(defn snapshot
  "The noise set `learner`'s session previews `family` with (its start snapshot)."
  [learner family]
  (or ((learner :sets) family) (put (learner :sets) family (noise (learner :snapshot) family)))
  ((learner :sets) family))

(defn learn
  ```Learn from one output of `family` (once per distinct output in the
  process); returns the shapes it promoted. The save runs on a background
  thread; the snapshot is untouched.```
  [learner family text]
  (def p (learner :project))
  (def id (string family "\0" (hash text) ":" (length text)))
  (if ((p :seen) id)
    0
    (do
      (when (>= (length (p :seen)) max-seen) (table/clear (p :seen)))
      (put (p :seen) id true)
      (def promoted (observe (p :live) family text))
      (when (p :read)
        # One save at a time per project, each of the live state as it
        # starts, so a later save never lands under an earlier one.
        (put p :dirty true)
        (unless (p :saving)
          (put p :saving true)
          (ev/go (fn []
                   (def path (p :path))
                   (while (p :dirty)
                     (put p :dirty false)
                     (def body (json/encode {:schema schema :families (get-in p [:live :families])}))
                     # The store is a cache: a save that fails leaves the last one.
                     (ev/thread (fn [] (try (locked-file/write-private path body) ([_] nil)))))
                   (put p :saving false)))))
      promoted)))

(defn preview
  ```The preview of thinned `text` of `family` within `budget` characters
  for `learner`'s session (nil when it fits whole): built once per text
  with the session's noise snapshot, while the project learns from `text`.```
  [learner text budget family]
  (or ((learner :previews) text)
      (let [built (spill-preview/build text budget (snapshot learner family))]
        (learn learner family text)
        (put (learner :previews) text built)
        built)))
