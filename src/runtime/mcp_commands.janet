# The daemon's MCP methods: what the TUI's /mcp page and /mcp login,
# paste and logout call (pa-runtime `session.mcp_connections` and the
# composition root's MCP auth commands), on the session's own MCP client
# (src/mcp_client.janet).
#
#   session.mcp_connections {id}          the /mcp page's rows
#   session.mcp_login {id server}         start a login; its progress and
#                                         outcome are `notify` events on the
#                                         session's stream
#   session.mcp_login_paste {id server text}  the redirect URL (or code) the
#                                         user pasted, for a login waiting
#   session.mcp_logout {id server}        forget the stored credential and
#                                         the connection's record
#   session.mcp_paste_prompt {id server}  what the TUI's masked paste
#                                         prompt asks for a catalog service
#                                         that collects one token
#   session.mcp_paste_token {id server token}  install a token pasted for a
#                                         catalog service that collects one:
#                                         {endpoint verified toolCount error}
#
# A login's authorization URL reaches the user the same way, as a `notify`
# event (the session opens its MCP client with the runtime's login UI), so
# the kernel's `(mcp-reload "server" :login true)` shows it too.

(import ../mcp_client :as mcp)
(import ./session_stream :as session-stream)
(import ./entries :as entries)

(defn- client-of [rt p]
  (def id (or (p :id) (error "missing parameter id")))
  (or (get-in (entries/live rt id) [:session :mcp]) (errorf "no open session %s" id)))

(defn- server-of [p]
  (def server (p :server))
  (unless (and (string? server) (not (empty? server))) (error "missing parameter server"))
  server)

(defn login-ui
  ```The login UI of session `id`'s MCP client: the authorization URL as a
  `notify` event on its stream, with how to finish from another machine.```
  [rt id]
  (fn [server url]
    (session-stream/publish rt id
                 {:type "notify"
                  :text (string "Log in to " server ": open " url
                                "\nIf the browser is on another machine, paste the address it ends on with /mcp paste "
                                server " <url>")})))

(def methods
  @{"session.mcp_connections" (fn [rt conn p] (mcp/connections-view (client-of rt p)))
    "session.mcp_login"
    (fn [rt conn p]
      (def m (client-of rt p))
      (def server (server-of p))
      (ev/go (fn []
               (def r (mcp/login m server))
               (session-stream/publish rt (p :id)
                            {:type "notify" :text (string "MCP " server ": " (r :status) " (" (r :message) ")")}))
             nil (ev/chan 1))
      {:started true})
    "session.mcp_login_paste"
    (fn [rt conn p] (mcp/paste-login (client-of rt p) (server-of p) (or (p :text) (error "missing parameter text"))))
    "session.mcp_logout" (fn [rt conn p] {:removed (mcp/logout (client-of rt p) (server-of p))})
    "session.mcp_paste_prompt" (fn [rt conn p] {:prompt (mcp/paste-prompt (client-of rt p) (server-of p))})
    "session.mcp_paste_token"
    (fn [rt conn p] (mcp/install-token (client-of rt p) (server-of p) (or (p :token) (error "missing parameter token"))))})
