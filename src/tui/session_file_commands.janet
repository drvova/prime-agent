# The session written out and read back in from the window (pa-tui
# `session_ui/share.rs`, `session_ui/settings.rs` `open_import_confirm`,
# `export_share.rs`):
#
# - `/export [path]`: the session as the standalone HTML viewer, or, for a
#   path ending in .jsonl, its current branch as one transcript file (the
#   daemon's `session.export_html` / `session.export_jsonl`); "Session
#   exported to: <path>".
# - `/share`: the HTML export uploaded as a secret GitHub gist with the
#   GitHub CLI (`gh gist create --public=false`), while a loader says so
#   (Esc cancels it and stops `gh`); "Share URL: <viewer>#<gist id>" and
#   "Gist: <url>". `gh auth status` is asked first: not installed or not
#   logged in is said and nothing is exported.
# - `/import <path.jsonl>`: after a yes, the session goes on from that
#   transcript under its own id (`session.import_jsonl`); a transcript whose
#   working directory is gone asks again whether to go on in the session's.
#   The window then reads the replaced session again.
#
# A path argument is the text after the command: quoted, up to its closing
# quote; else up to the first space.

(import ./commands :as commands)
(import ./screens :as screens)
(import ./keybindings :as kb)
(import ./width :as width)
(import ../kernel/processes :as processes)

(defn path-argument
  ```The path argument of `text` (the whole command as typed, `/name ...`)
  for command `name` ("/export"): nil for none or an unclosed quote.```
  [text name]
  (when (string/has-prefix? (string name " ") text)
    (def rest (string/triml (string/slice text (inc (length name)))))
    (cond
      (empty? rest) nil
      (index-of (rest 0) (string/bytes "\"'"))
      (when-let [close (string/find (string/from-bytes (rest 0)) rest 1)] (string/slice rest 1 close))
      (string/slice rest 0 (or (find-index |(index-of $ (string/bytes " \t\r\n")) rest) (length rest))))))

(defn gist-id
  "The gist id in the URL `gh gist create` printed (its last path segment), or nil."
  [url]
  (def seg (last (string/split "/" (string/trim url))))
  (unless (empty? seg) seg))

(defn viewer-url
  ```The share viewer's URL for gist `id`: PI_SHARE_VIEWER_URL in `env` (a
  wire identifier the field's installs set), else the product's default.```
  [env id]
  (def base (get env "PI_SHARE_VIEWER_URL" ""))
  (string (if (empty? base) "https://pi.dev/session/" base) "#" id))

# ------------------------------------------------------------------
# The yes/no confirm /import asks.

(screens/register "confirm"
  (fn [app spec]
    @{:render (fn confirm-render [self app w h]
                (def out @[@[[(spec :title) :accent-bold]]])
                (each l (string/split "\n" (spec :text)) (array/push out @[[(width/truncate l w) :text]]))
                (array/push out (screens/footer app w ["y yes" "n no"]))
                (if (> (length out) h) (array/slice out 0 h) out))
      :key (fn confirm-key [self app k]
             (def km (app :keymap))
             (cond
               (or (= k "y") (kb/bound? km "tui.select.confirm" k)) (do ((spec :on-yes) app) :close)
               (or (= k "n") (kb/bound? km "tui.select.cancel" k)) :close
               nil))}))

(defn- import-session [app path cwd]
  (screens/call app "session.import_jsonl" {:inputPath path :cwdOverride cwd}
                (fn [app ok r]
                  (def info (when (dictionary? r) (r :info)))
                  (cond
                    ok (do (screens/switch-to app (app :sid))
                         (screens/notice app (string "Session imported from: " path)))
                    (= (get info :code) "session_import_file_not_found")
                    (screens/notice app (string "Failed to import session: File not found: " (info :filePath)) :error)
                    (= (get info :code) "missing_session_cwd")
                    (screens/open app "confirm"
                                  {:title "Session cwd not found"
                                   :text (string "cwd from session file does not exist\n" (get-in info [:issue :sessionCwd])
                                                 "\n\ncontinue in current cwd\n" (get-in info [:issue :fallbackCwd]))
                                   :on-yes |(import-session $ path (get-in info [:issue :fallbackCwd]))})
                    (screens/notice app (string "Failed to import session: " (if (dictionary? r) (r :message) r)) :error)))))

(commands/define "import"
  {:usage "/import <path.jsonl>" :doc "replace this session with a transcript file" :raw true
   :to (fn [_ raw]
         (if-let [path (path-argument (string "/import" raw) "/import")]
           {:local |(screens/open $ "confirm" {:title "Import session"
                                              :text (string "Replace current session with " path "?")
                                              :on-yes (fn [app] (import-session app path nil))})}
           {:error "Usage: /import <path.jsonl>"}))})

(commands/define "export"
  {:usage "/export [path]" :doc "write this session as an HTML viewer, or its branch to a .jsonl path" :raw true
   :to (fn [_ raw]
         (def path (path-argument (string "/export" raw) "/export"))
         {:local (fn [app]
                   (screens/call app (if (and path (string/has-suffix? ".jsonl" (string/ascii-lower path)))
                                       "session.export_jsonl" "session.export_html")
                                 (if path {:outputPath path} {})
                                 (fn [app ok r]
                                   (if ok
                                     (screens/notice app (string "Session exported to: " (r :path)))
                                     (screens/notice app (string "Failed to export session: " r) :error)))))})})

# ------------------------------------------------------------------
# /share

(defn- run-gh
  # Run gh with `args` in launch environment `env`, `run` holding the process
  # (for a cancel): [exit stdout stderr].
  [env args run]
  (with [null (os/open "/dev/null" :r)]
    (def p (os/spawn ["gh" ;args] :pe (merge env {:in null :out :pipe :err :pipe})))
    (put run :proc p)
    (def [out err] (ev/gather (ev/read (p :out) :all) (ev/read (p :err) :all)))
    (def code (os/proc-wait p))
    (os/proc-close p)
    (put run :proc nil)
    [code (string (or out "")) (string (or err ""))]))

(defn- share-done [app run text role]
  (unless (run :cancelled)
    (screens/close-named app "share")
    (screens/notice app text role))
  (when-let [f (run :file)] (when (os/stat f) (os/rm f)))
  (when-let [d (run :dir)] (os/rmdir d)))

(screens/register "share"
  (fn [app run]
    @{:render (fn share-render [self app w h]
                @[@[["Creating gist…" :accent-bold]] (screens/footer app w [["cancel" "tui.select.cancel"]])])
      :key (fn share-key [self app k]
             (when (kb/bound? (app :keymap) "tui.select.cancel" k)
               (put run :cancelled true)
               (when-let [p (run :proc)] (processes/signal-child p :kill))
               (screens/notice app "Share cancelled")
               :close))}))

(commands/define "share"
  {:usage "/share" :doc "upload this session as a secret GitHub gist"
   :to (fn [args _]
         (if (empty? args)
           {:local
            (fn [app]
              (def run @{})
              (screens/work app (fn [info]
                                  (def [ok r] (protect (run-gh (or (info :env) {}) ["auth" "status"] run)))
                                  (cond
                                    (not ok) :not-installed
                                    (not (zero? (r 0))) :not-logged-in
                                    # The export's own folder, so a second window's share never takes it.
                                    (let [dir (string (get-in info [:env "TMPDIR"] "/tmp") "/prime-agent-share-"
                                                      (string/join (map |(string/format "%02x" $) (os/cryptorand 6))))]
                                      (os/mkdir dir)
                                      dir)))
                            (fn [app [ok status]]
                              (case status
                                :not-installed (screens/notice app "GitHub CLI (gh) is not installed. Install it from https://cli.github.com/" :error)
                                :not-logged-in (screens/notice app "GitHub CLI is not logged in. Run 'gh auth login' first." :error)
                                (if-not ok
                                  (screens/notice app (string "Failed to export session: " status) :error)
                                  (do
                                    (put run :dir status)
                                    (put run :file (string status "/session.html"))
                                    (screens/open app "share" run)
                                    (screens/call app "session.export_html" {:outputPath (run :file)}
                                                  (fn [app ok r]
                                                    (cond
                                                      (run :cancelled) (share-done app run "" nil)
                                                      ok
                                                      (screens/work
                                                        app
                                                        (fn [info]
                                                          (def env (or (info :env) {}))
                                                          (def [code out err] (run-gh env ["gist" "create" "--public=false" (run :file)] run))
                                                          (cond
                                                            (not= code 0) [:failed (let [m (string/trim err)] (if (empty? m) "Unknown error" m))]
                                                            (nil? (gist-id out)) [:failed "Failed to parse gist ID from gh output"]
                                                            [:ok (string/trim out) (viewer-url env (gist-id out))]))
                                                        (fn [app [ok r]]
                                                          (match (if ok r [:failed (string r)])
                                                            [:ok url viewer] (share-done app run (string "Share URL: " viewer "\nGist: " url) :text)
                                                            [:failed message] (share-done app run (string "Failed to create gist: " message) :error))))
                                                      (share-done app run (string "Failed to export session: " r) :error))))))))))}
           {:error "Usage: /share"}))})
