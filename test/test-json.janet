(use ./harness)
(import ../src/std/json :as json)

(deftest decode-values
  (is= {:a [1 2.5 -300 true false :null {}] :e [] :s "x\"\xC3\xA9\xF0\x9F\x98\x80\n/"}
       (json/decode `{"a":[1,2.5,-3e2,true,false,null,{}],"s":"x\"é😀\n\/","e":[]}`)))

(deftest decode-string-keys
  (is= {"a b" 1} (json/decode `{"a b":1}` :string)))

(deftest decode-errors-name-the-problem
  (throws (json/decode "[1,]") "expected a JSON value")
  (throws (json/decode `{"a" 1}`) "expected ':'")
  (throws (json/decode `"abc`) "unterminated string")
  (throws (json/decode "[1] x") "trailing characters")
  (throws (json/decode `"\q"`) "invalid escape")
  (throws (json/decode "\"a\nb\"") "control character")
  (throws (json/decode "01") "trailing"))

(deftest deep-nesting-is-refused-not-crashed
  (throws (json/decode (string (string/repeat "[" 100000) (string/repeat "]" 100000)))))

(deftest encode-round-trip
  (def v {:b [1 2.5 :null] :a "q\"\n\x01é" :c {:d true :e false} :n -0.125})
  (is= `{"a":"q\"\n\u0001é","b":[1,2.5,null],"c":{"d":true,"e":false},"n":-0.125}`
       (json/encode-string v))
  (is= v (json/decode (json/encode-string v))))

(deftest encode-refuses-non-json
  (throws (json/encode math/nan) "no JSON form")
  (throws (json/encode print) "no JSON form"))

(deftest fields-name-the-missing-key
  (def m (json/decode `{"role":"user","content":"hi"}`))
  (is= ["user" "hi"] (json/with-fields m [role content] [role content]))
  (throws (json/with-fields m [role name] name) "missing field name"))

(json/defschema msg {:role [:enum "user" "assistant"] :content :string :tag [:opt :keyword]})

(deftest schema-validates
  (is= {:role "user" :content "x"} (msg! {:role "user" :content "x"}))
  (throws (msg! {:role "bot" :content "x"}) "role: expected one of")
  (throws (msg! {:role "user"}) "missing field content")
  (is= ["0: expected integer, got 1.5"] (tuple/slice (json/validate [:array :integer] [1.5])))
  (throws (json/conform [:object {:a :number} :closed] {:a 1 :b 2} "who") "unknown field :b"))

(deftest json-schema-translation
  (is= {:type "object"
        :properties {"content" {:type "string"} "role" {:enum ["user" "assistant"]}
                     "tag" {:type "string"}}
        :required ["content" "role"]}
       (json/json-schema msg)))

(report)
