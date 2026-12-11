(use ./harness)
(import ../src/types :as types)
(import ../src/auth :as auth)
(import ../src/agent :as agent)
(import ../src/ai/oauth :as oauth)
(import ../src/std/http :as http)
(import ../src/std/json :as json)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-auth-" (os/time) "-" (math/floor (* 1000 (os/clock)))))
(os/mkdir tmp)
(var n 0)
(defn fresh-path [] (++ n) (def d (string tmp "/a" n)) (os/mkdir d) (auth/auth-path d))
(defn now-ms [] (math/floor (* 1000 (os/time))))
(defn hex [s] (string/join (map |(string/format "%02x" $) s)))

# ------------------------------------------------------------------
# PKCE (pa-ai oauth/pkce.rs)

(deftest sha256-and-the-pkce-challenge
  (is= "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" (hex (oauth/sha256 "")))
  (is= "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" (hex (oauth/sha256 "abc")))
  (is= "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3" (hex (oauth/sha256 (string/repeat "a" 1000))))
  # RFC 7636 appendix B.
  (is= "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
       (oauth/base64url (oauth/sha256 "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")))
  (def p (oauth/pkce))
  (is= 43 (length (p :verifier)))
  (is (not (peg/find '(set "+/=") (p :verifier))))
  (is= (p :challenge) (oauth/base64url (oauth/sha256 (p :verifier))))
  (is (not= (p :verifier) ((oauth/pkce) :verifier))))

(deftest pasted-authorization-input-shapes
  (is= {:code "c1" :state "s1"} (oauth/parse-authorization-input " http://localhost:53692/callback?code=c1&state=s1 "))
  (is= {:code "c2" :state "s2"} (oauth/parse-authorization-input "c2#s2"))
  (is= {:code "c 3" :state nil} (oauth/parse-authorization-input "code=c+3"))
  (is= {:code "bare"} (oauth/parse-authorization-input "bare"))
  (is= {} (oauth/parse-authorization-input "  ")))

# ------------------------------------------------------------------
# The Claude login: callback server, paste, token exchange

(defn token-server
  "A token endpoint answering every POST with `answer`; records request bodies."
  [answer]
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen (json/decode (req :body)))
                            {:status (get answer :status 200) :body (json/encode-string (answer :body))})))
  [server seen (string "http://127.0.0.1:" (in (net/localname server) 1) "/v1/oauth/token")])

(def tokens {:body {:access_token "acc" :refresh_token "ref" :expires_in 3600}})

(defn start-login
  "Start a login on a free port; returns [result-channel url-params]."
  [token-url &opt manual]
  (def urls (ev/chan 1))
  (def result (ev/chan 1))
  (ev/go (fn [] (ev/give result (try [:ok (oauth/login-anthropic {:on-auth (fn [url _] (ev/give urls url))
                                                                  :manual manual}
                                                                 :port 0 :token-url token-url)]
                                  ([err] [:error err])))))
  (def url (ev/take urls))
  [result (oauth/query-params (string/slice url (inc (string/find "?" url))))])

(deftest login-takes-the-browser-callback
  (def [ts seen token-url] (token-server tokens))
  (defer (:close ts)
    (def [result q] (start-login token-url))
    (is= ["S256" oauth/anthropic-client-id "code"]
         [(q "code_challenge_method") (q "client_id") (q "response_type")])
    (is= (q "code_challenge") (oauth/base64url (oauth/sha256 (q "state"))))
    (def callback (q "redirect_uri"))
    (is (string/has-prefix? "http://localhost:" callback))
    (def cb (string "http://127.0.0.1:" (string/slice callback (length "http://localhost:"))))
    # Wrong state, a missing code and another path are refused; the browser's redirect lands.
    (is= 400 ((http/request "GET" (string cb "?code=x&state=wrong")) :status))
    (is= 400 ((http/request "GET" (string cb "?state=" (q "state"))) :status))
    (is= 404 ((http/request "GET" (string/replace "/callback" "/other" cb)) :status))
    (is= 200 ((http/request "GET" (string cb "?code=the-code&state=" (q "state"))) :status))
    (def [status creds] (ev/take result))
    (is= :ok status)
    (is= ["acc" "ref"] [(creds :access) (creds :refresh)])
    (is (< (math/abs (- (creds :expires) (+ (now-ms) (* 3600 1000) (* -5 60 1000)))) 5000))
    (is= {:grant_type "authorization_code" :client_id oauth/anthropic-client-id :code "the-code"
          :state (q "state") :redirect_uri callback :code_verifier (q "state")}
         (first seen))))

(deftest login-takes-a-paste-and-refuses-a-mismatched-state
  (def [ts seen token-url] (token-server tokens))
  (defer (:close ts)
    (def paste (ev/chan 1))
    (def [result q] (start-login token-url paste))
    (ev/give paste (string "pasted#" (q "state")))
    (is= :ok (first (ev/take result)))
    (is= "pasted" ((first seen) :code))
    (def paste2 (ev/chan 1))
    (def [result2 _] (start-login token-url paste2))
    (ev/give paste2 "x#not-the-state")
    (is= [:error "OAuth state mismatch"] (ev/take result2))
    (def paste3 (ev/chan 1))
    (def [result3 _] (start-login token-url paste3))
    (ev/chan-close paste3)
    (is= [:error oauth/login-cancelled] (ev/take result3))))

(deftest a-token-answer-without-a-field-is-an-error
  (def [ts _ token-url] (token-server {:body {:access_token "a" :expires_in 10}}))
  (defer (:close ts)
    (throws (oauth/refresh-anthropic "r" :token-url token-url) "missing field: refresh_token"))
  (def [ts2 _ token-url2] (token-server {:status 401 :body {:error "invalid_grant"}}))
  (defer (:close ts2)
    (throws (oauth/refresh-anthropic "r" :token-url token-url2) "status=401")))

# ------------------------------------------------------------------
# auth.json (pa-core auth: storage, resolution order)

(deftest auth-json-round-trips-and-keeps-what-it-does-not-know
  (def path (fresh-path))
  (spit path `{"openai":{"type":"api_key","key":"sk-1","primeTeam":{"teamId":"t"}},"custom":{"anything":[1,2]}}`)
  (auth/set-credential path "anthropic" {"type" "api_key" "key" "sk-ant"})
  (def d (json/decode (slurp path) :string))
  (is= {"type" "api_key" "key" "sk-1" "primeTeam" {"teamId" "t"}} (d "openai"))
  (is= {"anything" [1 2]} (d "custom"))
  (is= 8r600 (band (os/stat path :int-permissions) 8r777))
  (auth/remove-credential path "openai")
  (is (nil? ((auth/load path) "openai")))
  (spit path "{not json")
  (throws (auth/load path) "auth.json is not valid JSON")
  # A path that exists but cannot be read as a file is an error, not an empty store.
  (def unreadable (fresh-path))
  (os/mkdir unreadable)
  (throws (auth/load unreadable)))

(deftest config-values-are-commands-variables-or-literals
  (def scope (types/make-scope :cwd tmp :env {"MY_KEY" "from-env" "EMPTY" ""}))
  (is= "from-env" (auth/resolve-config-value scope "MY_KEY"))
  (is= nil (auth/resolve-config-value scope "EMPTY"))
  (is= "sk-literal" (auth/resolve-config-value scope "sk-literal"))
  (is= "from-command" (auth/resolve-config-value scope "!echo $MY_KEY | sed s/-env/-command/"))
  (is= nil (auth/resolve-config-value scope "!exit 3")))

(deftest keys-resolve-in-the-rust-order
  (def path (fresh-path))
  (def scope (types/make-scope :cwd tmp :env {"OPENAI_API_KEY" "env-openai" "PRIME_API_KEY" "env-prime"
                                              "STORED_VAR" "via-var"}))
  (auth/set-credential path "openai" {"type" "api_key" "key" "STORED_VAR"})
  (auth/set-credential path "prime-inference" {"type" "api_key" "key" "stored-prime"})
  (auth/set-credential path "mcp:docs" {"type" "mcp_static_token" "bearer" "tok"})
  # Stored before the environment, except for prime-inference; an override before both.
  (is= {:key "via-var" :type "api_key"} (auth/api-key scope path :openai))
  (is= {:key "env-prime" :type "env"} (auth/api-key scope path :prime-inference))
  (is= {:key "over" :type "api_key"} (auth/api-key scope path :openai :overrides {"openai" "over"}))
  (is= {:key "tok" :type "mcp_static_token"} (auth/api-key scope path "mcp:docs"))
  (is= nil (auth/api-key scope path :groq))
  (is= {:key "env-openai" :type "env"} (auth/api-key scope (fresh-path) :openai))
  # The target reaches the provider with the resolved key.
  (is= "via-var" ((auth/target scope path "gpt-4.1") :key)))

(deftest an-expired-sign-in-is-refreshed-and-written-back
  (def path (fresh-path))
  (def scope (types/make-scope :cwd tmp))
  (auth/set-credential path "anthropic" {"type" "oauth" "access" "old" "refresh" "r1" "expires" (- (now-ms) 1000)
                                         "accountId" "acct"})
  (def calls @[])
  (defn refresh [provider token _ _]
    (array/push calls [provider token])
    {:access "new" :refresh "r2" :expires (+ (now-ms) 3600000)})
  (is= {:key "new" :type "oauth"} (auth/api-key scope path :anthropic :refresh refresh))
  (def stored ((auth/load path) "anthropic"))
  (is= ["new" "r2" "acct"] [(stored "access") (stored "refresh") (stored "accountId")])
  # Fresh now: no second refresh.
  (is= {:key "new" :type "oauth"} (auth/api-key scope path :anthropic :refresh refresh))
  (is= @[["anthropic" "r1"]] calls)
  # A failed refresh names the provider and the sign-in command.
  (auth/set-credential path "anthropic" {"type" "oauth" "access" "old" "refresh" "r1" "expires" 0})
  (throws (auth/api-key scope path :anthropic :refresh (fn [&] (error "invalid_grant")))
          "Sign in again: prime-agent login anthropic")
  # With a key in the environment, a failed refresh falls back to it.
  (def with-env (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "env-ant"}))
  (is= {:key "env-ant" :type "env"}
       (auth/api-key with-env path :anthropic :refresh (fn [&] (error "invalid_grant")))))

(deftest a-pinned-session-resolves-through-its-named-credential
  (def path (fresh-path))
  (def dir (string/slice path 0 -11))
  (def scope (types/make-scope :cwd tmp :env {"ANTHROPIC_API_KEY" "env-ant"}))
  (spit (auth/accounts-path dir)
        (json/encode {"version" 1
                      "providers" {"anthropic" [{"id" "c_00000000000000a1" "label" "Work" "addedAt" 1
                                                 "credential" {"type" "oauth" "access" "old" "refresh" "r1" "expires" 0}}]
                                   "openai" [{"id" "c_00000000000000b2" "label" "work" "addedAt" 2
                                              "credential" {"type" "api_key" "key" "sk-named"}}]}}))
  # A label is matched without case across providers; an id names one.
  (throws (auth/select-credential dir "WORK")
          "the label 'WORK' names credentials of several providers; pass the credential id instead")
  (def pin (auth/new-session-pin dir :credential "c_00000000000000a1"))
  (is= {:provider "anthropic" :id "c_00000000000000a1" :label "Work"} pin)
  (throws (auth/new-session-pin dir :credential "home")
          "no stored credential is named 'home'; /login and choose Add another to store one")
  # The pin wins over the environment and the default slot; its expired
  # sign-in is refreshed and written back to the named slot.
  (defn refresh [provider token _] {:access "fresh" :refresh "r2" :expires (+ (now-ms) 3600000)})
  (is= {:key "fresh" :type "oauth"} (auth/api-key scope path :anthropic :pin pin :refresh refresh))
  (is= "r2" (get-in ((auth/load-accounts (auth/accounts-path dir)) "anthropic") [0 "credential" "refresh"]))
  # Without the pin the provider resolves as before.
  (is= {:key "env-ant" :type "env"} (auth/api-key scope path :anthropic))
  # A deleted credential is the request's error, never a fallback.
  (spit (auth/accounts-path dir) (json/encode {"version" 1 "providers" {}}))
  (throws (auth/api-key scope path :anthropic :pin pin)
          "credential 'Work' for anthropic is no longer stored; /login or choose another"))

(deftest the-claude-login-stores-its-credential
  (def [ts _ token-url] (token-server tokens))
  (defer (:close ts)
    (def path (fresh-path))
    (def paste (ev/chan 1))
    (def urls (ev/chan 1))
    (def done (ev/chan 1))
    (ev/go (fn [] (ev/give done (auth/login-anthropic path {:on-auth (fn [url _] (ev/give urls url)) :manual paste}
                                                     :port 0 :token-url token-url))))
    (def url (ev/take urls))
    (ev/give paste (string "c#" ((oauth/query-params (string/slice url (inc (string/find "?" url)))) "state")))
    (ev/take done)
    (is= {:key "acc" :type "oauth"} (auth/api-key (types/make-scope :cwd tmp) path :anthropic))))

(deftest a-session-sends-its-stored-sign-in
  (def seen @[])
  (def server (http/serve "127.0.0.1" 0
                          (fn [req] (array/push seen req)
                            {:status 200 :headers {"Content-Type" "text/event-stream"}
                             :body (string/join (map |(string "data: " $ "\n\n")
                                                     [`{"type":"message_start","message":{"usage":{"input_tokens":1}}}`
                                                      `{"type":"content_block_start","index":0,"content_block":{"type":"text"}}`
                                                      `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}`
                                                      `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}`
                                                      `{"type":"message_stop"}`]))})))
  (def path (fresh-path))
  (auth/set-credential path "anthropic" {"type" "oauth" "access" "sk-ant-oat-stored" "refresh" "r"
                                         "expires" (+ (now-ms) 3600000)})
  (def s (agent/open-session {:scope (types/make-scope :cwd tmp :env {"ANTHROPIC_BASE_URL"
                                                                       (string "http://127.0.0.1:" (in (net/localname server) 1))})
                              :model "claude-haiku-5-5" :auth-file path}))
  (defer (do (agent/close-session s) (:close server))
    (is= "hi" ((agent/run-turn s "hello") :text))
    (def h ((first seen) :headers))
    (is= ["Bearer sk-ant-oat-stored" "cli"] [(h "authorization") (h "x-app")])))

(os/execute ["rm" "-rf" tmp] :p)
(report)
