# The /mcp page and the /mcp login, paste and logout commands (pa-tui
# `mcp_view.rs`, `client_auth.rs`): the session's MCP servers from the
# daemon (`session.mcp_connections`), each with its transport, its state,
# how many tools it lists and whether it signs in and holds a credential.
# Enter on a server that signs in with OAuth starts its login
# (`session.mcp_login`): the authorization URL and the outcome arrive as
# notices in the chat, and `/mcp paste <name> <url>` finishes a login whose
# browser is on another machine.

(import ./width :as width)
(import ./keybindings :as kb)
(import ./commands :as commands)
(import ./screens :as screens)

(def usage "Usage: /mcp login <name> | /mcp paste <name> <url> | /mcp logout <name>")

(defn make "A view over the page's rows." [rows] @{:rows (sort-by |($ :connectionId) (array ;rows)) :selected 0})

(defn state-of
  "What a row says of its server: its status, then how it signs in."
  [r]
  (string (r :status)
          (case (r :login)
            "oauth" (cond (r :waiting) ", login waiting" (r :credential) ", logged in" ", login needed")
            "token" (if (r :credential) ", token stored" ", token needed")
            "")))

(defn apply-key
  "One key on view `v`: :close, [:login server], or nil."
  [v km k]
  (def n (length (v :rows)))
  (cond
    (or (kb/bound? km "tui.select.cancel" k) (kb/bound? km "app.modal.back" k)) :close
    (kb/bound? km "tui.select.up" k) (do (when (pos? n) (put v :selected (mod (dec (v :selected)) n))) nil)
    (kb/bound? km "tui.select.down" k) (do (when (pos? n) (put v :selected (mod (inc (v :selected)) n))) nil)
    (kb/bound? km "tui.select.confirm" k)
    (when-let [r (get (v :rows) (v :selected))]
      (when (= (r :login) "oauth") [:login (r :connectionId)]))))

(defn render
  "View `v`'s lines at `w` x `h`."
  [v app w h]
  (def out @[[["MCP servers" :accent-bold] [(string "  " (length (v :rows))) :dim]]])
  (def rows (v :rows))
  (def room (max 1 (- h 3)))
  (def start (screens/window-start (length rows) (v :selected) room))
  (if (empty? rows)
    (array/push out [["  no MCP server is configured (mcpServers in settings.json)" :dim]])
    (for i start (min (length rows) (+ start room))
      (def r (rows i))
      (def on (= i (v :selected)))
      (def ok (= (r :status) "connected"))
      (array/push out (screens/spread w
                                      [[(if on "› " "  ") :accent] [(if ok "● " "○ ") (if ok :success :muted)]
                                       [(width/clean (r :connectionId)) (if on :accent-bold :text)]
                                       [(string "  " (r :transport)) :dim]]
                                      [[(state-of r) :muted]
                                       [(if (r :tools) (string "  " (r :tools) " tools") "") :dim]]))))
  (when-let [r (get rows (v :selected))]
    (when-let [e (r :error)] (array/push out (width/truncate-line [[(string "  " (width/clean e)) :error]] w))))
  (array/push out (screens/footer app w [["move" "tui.select.up"] ["log in" "tui.select.confirm"] ["close" "tui.select.cancel"]]))
  out)

(defn- load [s app]
  (screens/call app "session.mcp_connections" {}
                (fn [app ok r]
                  (if ok
                    (put s :view (make r))
                    (put s :error (string r))))))

(screens/register "mcp"
  (fn [app _]
    (def s @{:view nil :error nil})
    (load s app)
    (merge-into s
      {:render (fn [self app w h]
                 (if (self :view)
                   (let [ls (render (self :view) app w (if (self :error) (dec h) h))]
                     (when (self :error) (array/insert ls 1 [[(string "  " (self :error)) :error]]))
                     ls)
                   @[[["MCP servers" :accent-bold]]
                     (if (self :error) [[(string "  " (self :error)) :error]] [["  loading…" :dim]])]))
       :key (fn [self app k]
              (put self :error nil)
              (if-let [v (self :view)]
                (match (apply-key v (app :keymap) k)
                  :close :close
                  [:login server]
                  (screens/call app "session.mcp_login" {:server server}
                                (fn [app ok r]
                                  (if ok
                                    (do (screens/notice app (string "logging in to " server "; follow the link below"))
                                      (load self app))
                                    (put self :error (string r)))))
                  _ nil)
                (when (kb/bound? (app :keymap) "tui.select.cancel" k) :close)))})))

(defn action
  "What `/mcp` with `args` does (a commands action)."
  [args]
  (def [verb server url] args)
  (def n (length args))
  (cond
    (zero? n) {:screen "mcp"}
    (and (= verb "login") (= n 2)) {:method "session.mcp_login" :params {:server server}}
    (and (= verb "paste") (= n 3)) {:method "session.mcp_login_paste" :params {:server server :text url}}
    (and (= verb "logout") (= n 2)) {:method "session.mcp_logout" :params {:server server}}
    (= verb "login") {:error "Usage: /mcp login <name>"}
    (= verb "paste") {:error "Usage: /mcp paste <name> <url>"}
    (= verb "logout") {:error "Usage: /mcp logout <name>"}
    {:error usage}))

(commands/define "mcp" {:usage "/mcp [login|paste|logout <name>]"
                        :doc "MCP servers: their state, and logging in or out of one"
                        :to (fn [args _] (action args))
                        :render (fn [answer]
                                  (cond
                                    (= answer true) "pasted; the login finishes in a moment"
                                    (get answer :started) "login started; follow the link the next notice shows"
                                    (has-key? answer :removed)
                                    (if (answer :removed) "logged out" "no credential was stored")
                                    (string/format "%q" answer)))})
