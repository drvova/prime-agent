# Autocomplete (pa-tui `autocomplete.rs`, `editor/autocomplete.rs`): slash
# commands while the first word of the prompt is one, and paths for the
# word at the cursor on Tab. A suggestion list is {:kind :slash|:path :start
# col :items [{:label :detail :value}] :selected i}; accepting one replaces
# the word from :start to the cursor with the item's :value.

(import ./commands :as commands)

(def path-limit "The most entries a path completion lists." 200)

(defn slash
  ```The commands whose name starts with the typed `word` ("/mo"), then
  those that contain it; nil when `word` is not a slash word. `extra` are
  the session's own commands (session.commands: its prompt templates and
  `skill:` commands), {:name :description}, listed after the TUI's.```
  [word &opt extra]
  (when (string/has-prefix? "/" word)
    (def typed (string/ascii-lower (string/slice word 1)))
    (def docs (merge (tabseq [name :in commands/order] name (get-in commands/registry [name :doc]))
                     (tabseq [c :in (or extra [])] (c :name) (c :description))))
    (def names [;commands/order ;(filter |(nil? (commands/registry $)) (map |($ :name) (or extra [])))])
    (def items (map |{:label (string "/" $) :value (string "/" $ " ") :detail (docs $)}
                    [;(filter |(string/has-prefix? typed (string/ascii-lower $)) names)
                     ;(filter |(and (not (string/has-prefix? typed (string/ascii-lower $))) (string/find typed (string/ascii-lower $))) names)]))
    (unless (empty? items) items)))

(defn paths
  ```The entries that complete `word` as a path from `cwd` (`~` is `home`):
  directories end in "/", hidden ones only when the typed name starts with
  ".". Sorted, at most `path-limit`.```
  [word cwd home]
  (def full (if (and home (or (= word "~") (string/has-prefix? "~/" word))) (string home (string/slice word 1)) word))
  (def slash-at (last (string/find-all "/" full)))
  (def dir-part (if slash-at (string/slice full 0 (inc slash-at)) ""))
  (def typed-dir (if slash-at (string/slice word 0 (- (length word) (- (length full) (inc slash-at)))) ""))
  (def name-part (if slash-at (string/slice full (inc slash-at)) full))
  (def dir (cond (string/has-prefix? "/" dir-part) dir-part
                 (empty? dir-part) cwd
                 (string cwd "/" dir-part)))
  (def entries (try (os/dir dir) ([_] @[])))
  (def matches (sort (filter |(and (string/has-prefix? name-part $)
                                   (or (string/has-prefix? "." name-part) (not (string/has-prefix? "." $))))
                             entries)))
  (map (fn [e]
         (def is-dir (= :directory (os/stat (string dir (if (string/has-suffix? "/" dir) "" "/") e) :mode)))
         (def shown (string e (if is-dir "/" "")))
         {:label shown :value (string typed-dir shown) :detail nil})
       (take path-limit matches)))

(defn common-prefix
  "The longest prefix every string in `xs` shares."
  [xs]
  (if (empty? xs) ""
    (do
      (var p (first xs))
      (each x xs
        (var i 0)
        (while (and (< i (length p)) (< i (length x)) (= (p i) (x i))) (++ i))
        (set p (string/slice p 0 i)))
      p)))
