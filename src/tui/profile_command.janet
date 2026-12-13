# /profile [<name>|default|new <name>] (pa-tui `session_ui/commands.rs`,
# pa-cli `client_settings.rs` `save_profile`): which profile the sessions
# this window starts use (src/profiles.janet; the launch's --profile at
# first). Bare, it names the profile and the stored ones; `<name>` picks a
# stored one, `default` none, and `new <name>` saves the window's model
# (its provider and id as defaultProvider/defaultModel) and the account the
# model picker chose for new sessions as a profile and picks it. The
# profiles are read and written off the paint path; /new and the agents
# view's new session carry the pick (src/tui/new_session.janet).

(import ./commands :as commands)
(import ./screens :as screens)
(import ../profiles :as profiles)
(import ../auth :as auth)
(import ../ai/models :as models)

(def usage "Usage: /profile [<name>|default|new <name>]")

(defn outcome
  ```What `/profile <args>` does in agent dir `dir` with `current` the profile
  in use, `model` the window's model and `credential` the account chosen for
  new sessions (a selector, or nil): [:note text profile] (profile the pick
  after it: a name, false for none, :keep for no change) or [:error text]. Raises when a save fails.```
  [dir args current model credential]
  (def [verb & more] args)
  (def name (string/join more " "))
  (def stored (profiles/list-profiles dir))
  (cond
    (nil? verb)
    [:note (string "new sessions use profile " (or current "default") " (profiles: "
                   (if (empty? stored) "none stored" (string/join stored ", ")) ")") :keep]
    (and (= verb "new") (not (empty? name)))
    (let [m (try (models/find-model model) ([_] nil))
          pin (when credential (auth/select-credential dir credential))]
      (profiles/save-profile dir name
                             {:credentials (if pin {(pin :provider) (pin :id)} {})
                              :settings (if m {:defaultProvider (string (m :provider)) :defaultModel (m :id)} {})})
      [:note (string "saved profile " name "; new sessions use it") name])
    (not (empty? more)) [:error usage]
    (= verb "default") [:note "new sessions use no profile" false]
    (index-of verb stored) [:note (string "new sessions use profile " verb) verb]
    (= verb "new") [:error usage]
    [:error (string "profile '" verb "' does not exist; /profile new " verb " saves one")]))

(commands/define "profile"
  {:usage "/profile [<name>|default|new <name>]" :doc "the profile the sessions this window starts use"
   :to (fn [args _]
         {:local (fn [app]
                   (def current (if (has-key? app :profile) (app :profile) (get-in app [:info :launch :profile])))
                   (def model (get-in app [:status :model]))
                   (def credential (app :new-session-credential))
                   (screens/work app |(outcome ($ :agent-dir) args current model credential)
                                 (fn [app [ok r]]
                                   (match (if ok r [:error (string r)])
                                     [:note text pick] (do (unless (= pick :keep) (put app :profile pick))
                                                         (screens/notice app text))
                                     [:error text] (screens/notice app text :error)))))})})
