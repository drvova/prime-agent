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
(print "JSON codec fixtures passed")
