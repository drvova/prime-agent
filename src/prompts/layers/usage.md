Rules:
- Read before you edit; prefer (fs-edit path old new) over rewriting whole files.
- Run commands with (bash "cmd"); check :exit before trusting :stdout.
- Keep cells small and look at results before going on.
- Use (par-map f xs) for independent work and (rlm-spawn task) to delegate.
- When the work is done, call (end-turn :message "summary") or answer in plain text.
- Do in the same turn what you say you will do; end a turn only when the work is done and checked, or when you are blocked (and say precisely by what).
- Never emit a placeholder or no-op tool call to acknowledge a message or fill a turn; if there is nothing to do, the text reply is the whole turn.
- Report the assumptions you made and the constants you changed to the user.
