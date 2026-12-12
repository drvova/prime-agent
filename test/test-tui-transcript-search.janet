# The transcript search bar (pa-tui `view/search.rs`), pure: matches over
# every entry as it renders with everything shown, the nearest first, the
# step keys wrapping, a collapsed card opened while current, Esc restoring
# the window, Enter keeping it, and `tui transcript search` once per outcome.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/chat :as chat)
(import ../src/tui/layout :as layout)
(import ../src/tui/screens :as screens)
(import ../src/tui/transcript_search :as transcript-search)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-search-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(defn- press [a & ks] (each k ks (app/key a k)) a)
(defn- frame-text [a cols rows]
  (def scr (layout/frame a cols rows))
  (string/join (map (fn [row] (string/trimr (string/join (map first row)))) (scr :cells)) "\n"))

(defn- conversation []
  (def a (app/make {:cwd tmp :model "faux" :env {}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (def c (a :chat))
  (chat/add c @{:kind :user :text "find the needle early"})
  # A cell whose result hides a needle past the collapsed rows.
  (chat/add c @{:kind :call :code "(spill)" :result {:status "ok" :output (string (string/join (map |(string "row " $) (range 20)) "\n") "\nneedle hidden\n") :value ""}})
  (each i (range 30) (chat/add c @{:kind :notice :text (string "filler " i) :role :text}))
  (chat/add c @{:kind :assistant :text "a needle at the end"})
  (frame-text a 80 20)
  (app/take-effects a)
  a)

(deftest every-entry-is-searched-as-it-renders-whole
  (def a (conversation))
  # Entry 0 is the splash; the prompt row starts "› ", the result rows are indented.
  (is= @[[1 0 13] [2 22 2] [33 0 2]] (transcript-search/hits (a :chat) 80 "Needle")))

(deftest the-bar-starts-at-the-nearest-match-and-steps-wrap
  (def a (conversation))
  (press a "alt+/" "n" "e" "e" "d" "l" "e")
  (def bar (frame-text a 80 20))
  (is (string/find " / needle" bar) bar)
  (is (string/find "3 of 3" bar) bar)
  # Up steps back to the cell's hidden row: its card opens, and the window shows it.
  (press a "up")
  (def opened (frame-text a 80 20))
  (is (string/find "2 of 3" opened) opened)
  (is (string/find "needle hidden" opened) opened)
  (press a "up" "up")
  (is (string/find "3 of 3" (frame-text a 80 20)))
  (press a "enter")
  (is= nil (screens/top a))
  (is= @[[:track "tui transcript search" {:outcome "jumped" :steps 3 :revealed true :history "complete"}]]
       (filter |(= (first $) :track) (app/take-effects a))))

(deftest esc-puts-the-window-and-the-opened-card-back
  (def a (conversation))
  (def call ((get-in a [:chat :entries]) 2))
  (press a "alt+/" "h" "i" "d" "d" "e" "n")
  (is (call :open))
  (is (pos? (get-in a [:chat :scroll])))
  (press a "escape")
  (is= [false 0] [(truthy? (call :open)) (get-in a [:chat :scroll])])
  # A query with no match closes as no_match.
  (press a "alt+/" "z" "z" "z")
  (is (string/find "no match" (frame-text a 80 20)))
  (press a "escape")
  (is= @["cancelled" "no_match"]
       (map |(get-in $ [2 :outcome]) (filter |(= (first $) :track) (app/take-effects a)))))

(os/rmdir tmp)
