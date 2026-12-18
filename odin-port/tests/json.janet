(def doc (json-decode ` {"a": [1, -2.5e3, true, false, null, "x\u00e9\ud83d\ude00\n\"\\\/"], "b": {}, "": 0} `))
(assert (= 1 (get-in doc [:a 0])))
(assert (= -2500 (get-in doc [:a 1])))
(assert (= false (get-in doc [:a 3])))
(assert (nil? (get-in doc [:a 4])))
(assert (= "x\u00e9\U01f600\n\"\\/" (get-in doc [:a 5])))
(assert (empty? (doc :b)))
(each bad ["" "{" "[1,]" "{\"a\" 1}" "01" "\"\x01\"" "\"\\ud800\"" "[1] 2" "nul" "{a:1}"]
  (assert (fails? |(json-decode bad)) (string "accepted invalid JSON: " bad)))
(assert (= `{"a":{},"b":[1,2.5,"q\"\n\u0001",null],"c":true,"d":"kw"}`
           (json-encode {:c true :b [1 2.5 "q\"\n\x01" nil] :a @{} :d :kw})))
(assert (= "1e+300" (json-encode 1e300)))
(assert (fails? |(json-encode math/nan)))
(assert (fails? |(json-encode math/inf)))
(assert (fails? |(json-encode print)))
(def round {:text "é\t😀" :n -0.125 :list [[] {}]})
(assert (deep= (json-decode (json-encode round)) @{:text "é\t😀" :n -0.125 :list @[@[] @{}]}))
# Invalid UTF-8 (binary tool output) becomes U+FFFD; valid multi-byte text is kept.
(assert (= "\"a\xef\xbf\xbdb\xef\xbf\xbd\\u0001\xc3\xa9\"" (json-encode "a\xffb\xc0\x01\xc3\xa9")))
(assert (= "\"\xef\xbf\xbd\xef\xbf\xbd\"" (json-encode "\xed\xa0"))) # a surrogate's lead bytes
(assert (= "\"\xf0\x9f\x98\x80\"" (json-encode "\xf0\x9f\x98\x80")))
(assert (deep= @{:t "x\xef\xbf\xbd"} (json-decode (json-encode {:t (buffer "x" "\xfa")}))))
# One U+FFFD per maximal subpart, as Rust's from_utf8_lossy (eighth review): a truncated
# sequence is one, a byte that cannot continue it starts the next.
(def fffd "\xef\xbf\xbd")
(each [in expect] [["\xf0\x9f\x98A\xe1\x80B" (string fffd "A" fffd "B")]
                   ["\xf1\x80\x80" fffd]
                   ["\xf4\x90\x80\x80" (string fffd fffd fffd fffd)]
                   ["\xc0\xaf" (string fffd fffd)]
                   ["\xe0\x80" (string fffd fffd)]
                   ["\xe0\xa0" fffd]
                   ["\xed\x9f" fffd]]
  (assert (= (string "\"" expect "\"") (json-encode in)) (string/format "%q -> %q" in (json-encode in))))
# Keys that differ only in invalid bytes are both kept (documented in agent/json.janet).
(assert (= (string "{\"a" fffd "\":1,\"a" fffd "\":2}") (json-encode @{"a\xfe" 1 "a\xff" 2})))
# A long string's literal is cached: the same text again, and a buffer is not cached.
(def long-binary (string (string/repeat "x\x01" 3000) "\xff"))
(def literal (json-encode long-binary))
(assert (= literal (json-encode long-binary) (json-encode (buffer long-binary))))
(assert (string/has-suffix? (string fffd "\"") literal))
(print "JSON codec fixtures passed")
