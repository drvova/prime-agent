# A reference joins to its page's URL as the url crate's `Url::join` (2.5)
# joins it. Each case of fixtures/web_url/joins.txt (cases split by a
# `#####` line: the base URL, then the reference) is joined; expected.txt
# holds the Rust build's joins of the same cases (`ERR ...` where the crate
# refuses one): relative paths and dot segments, queries, fragments, hosts
# (case, percent-decoding, IPv4 forms, punycode, ports, user info), other
# schemes, the characters each part encodes, 400 random references, then
# IPv6 addresses compressed and file URLs (no port or user, `localhost`
# none, `file:` without `//`; a regression: an IPv6 address was kept as
# written and a file URL's authority read as an http one's), then 2,095
# international hosts as idna writes them (UTS #46's mapping and NFC,
# labels already in punycode, joiners, the bidi rule; a regression: only
# Latin, Greek and Cyrillic letters were mapped and no label was checked).

(use ./harness)
(import ../src/web_url :as url)

(def- here (string/slice (dyn :current-file) 0 (- (length (dyn :current-file)) (length "/test-web-url.janet"))))

(deftest every-reference-joins-as-the-url-crate-joins-it
  (def cases (string/split "\n#####\n" (slurp (string here "/fixtures/web_url/joins.txt"))))
  (def expected (string/split "\n#####\n" (slurp (string here "/fixtures/web_url/expected.txt"))))
  (is= (length expected) (length cases))
  (def wrong (seq [[i c] :pairs cases
                   :let [j (string/find "\n" c)
                         joined (url/join (string/slice c 0 j) (string/slice c (inc j)))]
                   :unless (if joined (= joined (expected i)) (string/has-prefix? "ERR" (expected i)))]
               [i c]))
  (is= @[] wrong))

(report)
