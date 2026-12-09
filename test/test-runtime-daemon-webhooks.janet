# runtime_daemon_e2e's webhooks.rs against the Janet daemon: a session
# defines a webhook and subscribes to it; an authenticated POST runs a turn
# whose prompt is wrapped as untrusted and whose `bash` is refused, and a
# POST with a wrong token, or none, is answered 401 and runs none.
(use ./harness)
(use ./daemon_bed)
(import ../src/std/http :as http)
(import ../src/auth :as auth)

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

(remove-root)
(report)
