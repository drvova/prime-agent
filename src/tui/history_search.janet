# The prompt-history search (pa-tui `history_search.rs`, `app.history.search`,
# Ctrl+R): a picker over this window's past prompts, newest first, each once.
# Every word of the query must appear in a prompt (case folded). Enter puts
# the picked prompt in the editor; Esc closes with the draft untouched.

(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.history.search" ["ctrl+r"] "Search prompt history")

(defn rows
  "The history `entries` (oldest first) as the search lists them: newest first, each prompt once."
  [entries]
  (def seen @{})
  (seq [text :in (reverse entries)
        :unless (seen text)
        :before (put seen text true)]
    {:label (string/join (string/split "\n" text) " ⏎ ") :text text}))

(defn- every-word [items query]
  (def words (map string/ascii-lower (filter |(not (empty? $)) (string/split " " query))))
  (filter (fn [it] (def t (string/ascii-lower (it :text))) (all |(string/find $ t) words)) items))

(screens/register "history-search"
  (fn [app _]
    (screens/picker {:title "Prompt history"
                     :items (rows (get-in app [:editor :history]))
                     :match every-word
                     :empty "no prompt matches"
                     :on-pick (fn [app item] (editor/set-text (app :editor) (item :text)))})))

(put screens/actions "app.history.search" (fn [app] (screens/open app "history-search") true))
