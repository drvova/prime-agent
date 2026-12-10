# runtime_daemon_e2e's webhooks.rs against the Janet daemon: a session
# defines a webhook and subscribes to it; an authenticated POST runs a turn
# whose prompt is wrapped as untrusted and whose `bash` is refused, and a
# POST with a wrong token, or none, is answered 401 and runs none.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/http :as http)
(import ../src/auth :as auth)
(import ../src/ai/oauth :as oauth)
(import ../src/sources :as sources)

(defn post [url authorization body]
  ((http/request "POST" url {:headers (merge {"Content-Type" "application/json"}
                                             (if authorization {"Authorization" authorization} {}))
                             :body body :timeout 10})
    :status))

(deftest an-authenticated-post-runs-an-untrusted-turn-and-a-bad-token-runs-none
  (with-daemon [c call dir "hook"]
    (def work (fresh-dir "hook-work"))
    (def define `[(event-define "hook" :webhook {:path "/ci"})
                  (event-define "hook" :kind "subscription" :prompt "Summarize the CI result.")]`)
    (def {:id sid} (call "session.create" {:cwd work :model "faux"
                                           :script [{:code define} {:text "defined"}
                                                    {:code `(bash "touch ran")`} {:text "handled"}]}))
    (def t (call "publish" {:topic (string "agent/" sid "/input") :data {:text "define the webhook"}}))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 20}) :status))
    # The defining call's answer is the only place the token shows.
    (def answer (get (find |(= ($ :role) "tool") (call "session.messages" {:id sid})) :text))
    (def token (first (peg/match ~(* (thru ":token \"") (<- (some (range "09" "af"))) "\"") answer)))
    (is= {"type" "webhook_secret" "token" token} (get (auth/load (auth/auth-path dir)) "webhook:hook"))
    # It listens once defined; its record names its route, never the secret.
    (def src (find |(= ($ :name) "hook") ((call "sources" {}) :sources)))
    (is= [true "/ci" ["token"] "webhook:hook" nil]
         [(src :running) (get-in src [:webhook :path]) (get-in src [:webhook :auth]) (get-in src [:webhook :secret])
          (src :token)])
    (def url (get-in src [:webhook :url]))
    (is= 401 (post url "Bearer wrong" "{}"))
    (is= 401 (post url nil "{}"))
    (is= 202 (post url (string "Bearer " token) `{"build":"green"}`))
    (wait-for |(find |(= ($ :text) "handled") (call "session.messages" {:id sid})) "the delivery's turn to end")
    (def rows (call "session.messages" {:id sid}))
    (def delivered (filter |(and (= ($ :role) "user") (string/find "<untrusted-event source=\"hook\">" ($ :text))) rows))
    (is= 1 (length delivered))
    (is (and (string/find "[agent-message from event hook]" ((first delivered) :text))
             (string/find "green" ((first delivered) :text))))
    (is (find |(string/find "refused for an untrusted turn" (get $ :text "")) rows))
    (is (not (os/stat (string work "/ran"))))))

(deftest a-webhook-with-an-hmac-key-takes-only-a-signed-body
  (with-daemon [c call dir "hmac"]
    (def work (fresh-dir "hmac-work"))
    (def define `[(event-define "signed" :webhook {:path "/gh" :hmac-secret "k3y"})
                  (event-define "signed" :kind "subscription" :prompt "Read the event.")]`)
    (def {:id sid} (call "session.create" {:cwd work :model "faux"
                                           :script [{:code define} {:text "defined"} {:text "read"}]}))
    (def t (call "publish" {:topic (string "agent/" sid "/input") :data {:text "define it"}}))
    (is= "done" ((call "task.wait" {:id (t :task) :timeout 20}) :status))
    (is= {"type" "webhook_secret" "hmacSecret" "k3y"} (get (auth/load (auth/auth-path dir)) "webhook:signed"))
    (def src (find |(= ($ :name) "signed") ((call "sources" {}) :sources)))
    (is= ["hmac-secret"] (get-in src [:webhook :auth]))
    (def body `{"action":"opened"}`)
    # The signature GitHub sends: HMAC-SHA256 of the body under the key, in hex.
    (def signature (string "sha256=" (string/join (map |(string/format "%02x" $) (oauth/hmac-sha256 "k3y" body)))))
    (defn signed-post [sig]
      ((http/request "POST" (get-in src [:webhook :url])
                     {:headers {"Content-Type" "application/json" "X-Signature-256" sig} :body body :timeout 10}) :status))
    (is= 401 (signed-post "sha256=00"))
    (is= 202 (signed-post signature))
    (wait-for |(find |(= ($ :text) "read") (call "session.messages" {:id sid})) "the delivery's turn to end")))

(deftest a-signature-is-compared-as-the-bytes-its-hex-decodes-to
  # pa-sources decodes the header's hex, so either case signs the body.
  (def got (ev/chan 4))
  (def body `{"ref":"main"}`)
  (def w (sources/start-webhook "gh" "/gh" nil |(ev/give got ($ :body)) :hmac-secret "k3y"))
  (defer ((w :stop))
    (def hex (string/join (map |(string/format "%02X" $) (oauth/hmac-sha256 "k3y" body))))
    (defn post-signed [sig]
      ((http/request "POST" (string "http://127.0.0.1:" (w :port) "/gh")
                     {:headers {"X-Signature-256" sig} :body body :timeout 10}) :status))
    (is= [202 401 401] [(post-signed (string "sha256=" hex)) (post-signed (string "sha256=" hex "0"))
                        (post-signed (string "sha256=" (string/slice hex 0 -3) "zz"))])
    (is= body (ev/take got))))

(deftest hmac-sha256-matches-rfc-4231
  # RFC 4231 test case 2.
  (is= "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
       (string/join (map |(string/format "%02x" $) (oauth/hmac-sha256 "Jefe" "what do ya want for nothing?")))))

(remove-root)
(report)
