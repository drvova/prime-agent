# The prompt stash (pa-tui `prompt_stash.rs`, `app.prompt.stash`, Ctrl+S):
# a draft set aside while another prompt is written. With text in the
# editor the key stashes it (its paste markers' pastes with it) and clears
# the editor; on an empty editor it puts the newest stashed draft back.
# A submit that leaves the editor empty puts it back too, so a quick
# question typed over a stashed draft returns to it. Drafts stack: a stash
# over one not yet restored keeps it, behind the new one.

(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.prompt.stash" ["ctrl+s"] "Stash or restore draft prompt")

(defn restore
  "Put the newest stashed draft back into an empty editor; whether one was."
  [app]
  (def ed (app :editor))
  (when-let [_ (editor/empty-text? ed)
             draft (array/pop (get app :stash @[]))]
    (editor/set-text ed (draft :text))
    (merge-into (ed :pastes) (draft :pastes))
    (put ed :paste-count (max (ed :paste-count) ;(keys (draft :pastes)) 0))
    true))

(put screens/actions "app.prompt.stash"
     (fn stash-or-restore [app]
       (def ed (app :editor))
       (if (editor/empty-text? ed)
         (restore app)
         (do
           (unless (app :stash) (put app :stash @[]))
           (array/push (app :stash) {:text (editor/text ed) :pastes (merge (ed :pastes))})
           (editor/clear ed)
           (screens/count-use app :tui_prompt_stash_count)
           true))))
