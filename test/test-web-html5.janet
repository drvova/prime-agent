# The page parser builds the document html5ever builds. Each case of
# fixtures/web_html5/trees.html (cases split by a `#####` line: the
# insertion modes, scopes, the adoption agency, foster parenting, foreign
# content, quirks mode, raw text and script escapes, character references,
# and 150 random tag soups) is parsed and its tree written in html5lib's
# test format; fixtures/web_html5/trees.txt holds html5ever 0.39's trees of
# the same cases (RcDom, default options), recorded from the Rust build.

(use ./harness)
(import ../src/web_html5 :as html5)

(def- here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-html5.janet"))))

(defn- tree-text
  "The document `d` in html5lib's tree format, as the recorder writes html5ever's."
  [d]
  (def out @"")
  (defn walk [n depth]
    (def pad (string/repeat "  " depth))
    (cond
      (string? n) (buffer/push out "| " pad "\"" n "\"\n")
      (= (n :tag) "#comment") (buffer/push out "| " pad "<!-- " (n :text) " -->\n")
      (= (n :tag) "#doctype") (buffer/push out "| " pad "<!DOCTYPE " (n :name) ">\n")
      (do
        (buffer/push out "| " pad "<" (if (n :ns) (string (n :ns) " ") "") (n :tag) ">\n")
        (each [k v] (sort (seq [[k v] :pairs (n :attrs)]
                            [(if-let [ns (get-in n [:attr-ns k])] (string ns " " (last (string/split ":" k))) k) v]))
          (buffer/push out "| " pad "  " k "=\"" v "\"\n"))
        (when-let [c (n :content)]
          (buffer/push out "| " pad "  content\n")
          (each k (c :children) (walk k (+ depth 2))))
        (each k (n :children) (walk k (inc depth))))))
  (each n (d :children) (walk n 0))
  (string out))

(deftest every-case-builds-html5evers-tree
  (def cases (string/split "\n#####\n" (slurp (string here "/fixtures/web_html5/trees.html"))))
  (def expected (string/split "\n#####\n" (slurp (string here "/fixtures/web_html5/trees.txt"))))
  (is= (length expected) (length cases))
  (def wrong (seq [[i c] :pairs cases :unless (= (expected i) (tree-text (html5/parse c)))] [i c]))
  (is= @[] wrong))

# The character references of text, with the legacy names read without
# their `;` and a numeric reference to a C1 control read as windows-1252.
(deftest text-decodes-every-named-reference
  (is= "é&é≠∉A€&x &unknown; ∾̳" (html5/decode "&eacute;&amp&eacute&ne;&notin;&#x41;&#x80;&ampx &unknown; &acE;")))

(report)
