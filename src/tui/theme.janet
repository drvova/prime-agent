# The TUI's colors (pa-tui `theme.rs`, its built-in dark palette in the
# 16-color ANSI set every terminal shows): a role name to the SGR parameters
# a cell is painted with. Everything that paints names a role, never a code.

(def roles
  "Role -> SGR parameters."
  @{:text nil
    :dim "2"
    :muted "90"
    :accent "36"
    :accent-bold "1;36"
    :prompt "1;36"
    :brand "1"
    :success "32"
    :warning "33"
    :error "31"
    :error-bold "1;31"
    :notice "1;35"
    :border "90"
    :selected "7"
    :user "1"
    :user-edge "36"
    :call-title "2;33"
    :code "33"
    :result-ok "2;32"
    :result-error "2;31"
    :md-heading "1;36"
    :md-heading-1 "1;4;36"
    :md-heading-4 "1;3;36"
    :md-heading-5 "3;36"
    :md-bold "1"
    :md-italic "3"
    :md-bold-italic "1;3"
    :md-strike "9"
    :md-code "36"
    :md-code-block "37"
    :md-code-border "90"
    :md-link "4;34"
    :md-link-url "2"
    :md-quote "3;90"
    :md-quote-border "90"
    :md-hr "90"
    :md-bullet "36"
    :syntax-keyword "35"
    :syntax-string "32"
    :syntax-comment "2;3"
    :syntax-number "33"
    :syntax-builtin "36"
    :syntax-punct "90"
    :thinking-off "90"
    :thinking-low "2;36"
    :thinking-medium "36"
    :thinking-high "1;36"
    :thinking-xhigh "1;35"})

(defn style
  "The SGR parameters of role `r` (nil paints in the terminal's defaults)."
  [r]
  (if (keyword? r) (get roles r) r))
