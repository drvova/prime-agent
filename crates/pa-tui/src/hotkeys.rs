//! The `/hotkeys` guide (TS `getHotkeysGuide`): the full
//! keyboard-shortcut reference rendered from the EFFECTIVE bindings, so
//! user `keybindings.json` overrides show their keys in the guide.

use crate::keybindings::{format_key_text, KeybindingsManager};
use std::fmt::Write;

/// TS `getAppKeyDisplay` / `getEditorKeyDisplay`: every effective key of
/// the binding joined with `/`, each part formatted for display
/// (`ctrl+o` -> `Ctrl+O`, arrows -> glyphs, `escape` -> `Esc`).
fn key_display(kb: &KeybindingsManager, id: &str) -> String {
    format_key_text(&kb.get_keys(id).join("/"))
}

/// The `/hotkeys` reference. Keys render from the effective binding set;
/// a disabled binding (an empty user override) omits its conditional row,
/// like TS (`${interrupt ? ...}`).
#[must_use]
pub fn hotkeys_guide(kb: &KeybindingsManager) -> String {
    let cursor_up = key_display(kb, "tui.editor.cursorUp");
    let cursor_down = key_display(kb, "tui.editor.cursorDown");
    let cursor_left = key_display(kb, "tui.editor.cursorLeft");
    let cursor_right = key_display(kb, "tui.editor.cursorRight");
    let cursor_word_left = key_display(kb, "tui.editor.cursorWordLeft");
    let cursor_word_right = key_display(kb, "tui.editor.cursorWordRight");
    let cursor_line_start = key_display(kb, "tui.editor.cursorLineStart");
    let cursor_line_end = key_display(kb, "tui.editor.cursorLineEnd");
    let jump_forward = key_display(kb, "tui.editor.jumpForward");
    let jump_backward = key_display(kb, "tui.editor.jumpBackward");
    let page_up = key_display(kb, "tui.editor.pageUp");
    let page_down = key_display(kb, "tui.editor.pageDown");
    let submit = key_display(kb, "tui.input.submit");
    let new_line = key_display(kb, "tui.input.newLine");
    let delete_word_backward = key_display(kb, "tui.editor.deleteWordBackward");
    let delete_word_forward = key_display(kb, "tui.editor.deleteWordForward");
    let delete_to_line_start = key_display(kb, "tui.editor.deleteToLineStart");
    let delete_to_line_end = key_display(kb, "tui.editor.deleteToLineEnd");
    let yank = key_display(kb, "tui.editor.yank");
    let yank_pop = key_display(kb, "tui.editor.yankPop");
    let undo = key_display(kb, "tui.editor.undo");
    let redo = key_display(kb, "tui.editor.redo");
    let cursor_doc_start = key_display(kb, "tui.editor.cursorDocStart");
    let cursor_doc_end = key_display(kb, "tui.editor.cursorDocEnd");
    let cursor_paragraph_up = key_display(kb, "tui.editor.cursorParagraphUp");
    let cursor_paragraph_down = key_display(kb, "tui.editor.cursorParagraphDown");
    let select_all = key_display(kb, "tui.editor.selectAll");
    let select_word_left = key_display(kb, "tui.editor.selectWordLeft");
    let select_word_right = key_display(kb, "tui.editor.selectWordRight");
    let select_line_start = key_display(kb, "tui.editor.selectLineStart");
    let select_line_end = key_display(kb, "tui.editor.selectLineEnd");
    let cut_selection = key_display(kb, "tui.editor.cutSelection");
    let copy_selection = key_display(kb, "tui.editor.copySelection");
    let transpose_chars = key_display(kb, "tui.editor.transposeChars");
    let tab = key_display(kb, "tui.input.tab");
    let clear = key_display(kb, "app.clear");
    let clear_input = key_display(kb, "app.input.clear");
    let interrupt = key_display(kb, "app.interrupt");
    let exit = key_display(kb, "app.exit");
    let select_model = key_display(kb, "app.model.select");
    let cycle_recent_model = key_display(kb, "app.model.cycleRecent");
    let model_actions = key_display(kb, "app.model.actions");
    let model_sort = key_display(kb, "app.model.sort");
    let model_filters = [
        "app.model.filterProvider",
        "app.model.filterBilling",
        "app.model.filterCapability",
        "app.model.filterContext",
    ]
    .map(|binding| key_display(kb, binding))
    .join(" / ");
    let model_scope = key_display(kb, "app.model.toggleScope");
    let cycle_thinking = key_display(kb, "app.thinking.cycle");
    let history_search = key_display(kb, "app.history.search");
    let shortcuts = key_display(kb, "app.shortcuts.open");
    let expand_tools = key_display(kb, "app.tools.expand");
    let focus_subagents = key_display(kb, "app.subagents.focus");
    let external_editor = key_display(kb, "app.editor.external");
    let prompt_stash = key_display(kb, "app.prompt.stash");
    let follow_up = key_display(kb, "app.message.followUp");
    let browse_queue = key_display(kb, "app.message.navigateOlder");
    let reorder_queue = format!(
        "{} / {}",
        key_display(kb, "app.message.moveEarlier"),
        key_display(kb, "app.message.moveLater")
    );
    let paste_image = key_display(kb, "app.clipboard.pasteImage");
    let viewport_page_up = key_display(kb, "tui.viewport.pageUp");
    let viewport_page_down = key_display(kb, "tui.viewport.pageDown");
    let viewport_top = key_display(kb, "tui.viewport.top");
    let viewport_follow = key_display(kb, "tui.viewport.follow");
    let viewport_previous_prompt = key_display(kb, "tui.viewport.previousPrompt");
    let viewport_next_prompt = key_display(kb, "tui.viewport.nextPrompt");
    let transcript_search = key_display(kb, "app.transcript.search");
    let search_next = key_display(kb, "app.transcript.searchNext");
    let search_previous = key_display(kb, "app.transcript.searchPrevious");
    let suspend = key_display(kb, "app.suspend");
    let select_paragraph_up = key_display(kb, "tui.editor.selectParagraphUp");
    let select_paragraph_down = key_display(kb, "tui.editor.selectParagraphDown");
    let select_doc_start = key_display(kb, "tui.editor.selectDocStart");
    let select_doc_end = key_display(kb, "tui.editor.selectDocEnd");
    let browse_queue_newer = key_display(kb, "app.message.navigateNewer");
    let changes_open = key_display(kb, crate::session_changes::OPEN_BINDING);
    let changes_scope = key_display(kb, crate::session_changes::SCOPE_BINDING);
    let changes_attach = key_display(kb, crate::session_changes::ATTACH_BINDING);
    let usage_refresh = key_display(kb, "app.usage.refresh");
    let usage_overview = key_display(kb, "app.usage.overview");
    let select_confirm = key_display(kb, "tui.select.confirm");
    let select_cancel = key_display(kb, "tui.select.cancel");

    // A default key a user binding took leads the guide: the one place that says what the key
    // did before and which action is left without it.
    let mut takeovers = String::new();
    for line in crate::keybinding_notice::takeover_lines(kb, kb.get_takeovers()) {
        if takeovers.is_empty() {
            takeovers.push_str("\n**Default keys your keybindings.json took**\n");
        }
        let _ = writeln!(takeovers, "- {}", line.text);
    }
    let mut hotkeys = format!(
        r"{takeovers}
**Navigation**
| Key | Action |
|-----|--------|
| `{cursor_up}` / `{cursor_down}` / `{cursor_left}` / `{cursor_right}` | Move cursor / browse history (Up when empty) |
| `{cursor_word_left}` / `{cursor_word_right}` | Move by word |
| `{cursor_line_start}` | Start of line |
| `{cursor_line_end}` | End of line |
| `{cursor_doc_start}` / `{cursor_doc_end}` | Start / end of text |
| `{cursor_paragraph_up}` / `{cursor_paragraph_down}` | Move one paragraph |
| `{jump_forward}` | Jump forward to character |
| `{jump_backward}` | Jump backward to character |
| `{page_up}` / `{page_down}` | Scroll by page |

**Editing**
| Key | Action |
|-----|--------|
| `{submit}` | Send message |
| `{new_line}` | New line |
| `{delete_word_backward}` | Delete word backwards |
| `{delete_word_forward}` | Delete word forwards |
| `{delete_to_line_start}` | Delete to start of line |
| `{delete_to_line_end}` | Delete to end of line |
| `{yank}` | Paste the most-recently-deleted text |
| `{yank_pop}` | Cycle through the deleted text after pasting |
| `{undo}` | Undo |
| `{redo}` | Redo |
| `{transpose_chars}` | Swap the characters around the cursor |

**Selection**
| Key | Action |
|-----|--------|
| Shift+arrows | Select by character / line |
| `{select_word_left}` / `{select_word_right}` | Select by word |
| `{select_line_start}` / `{select_line_end}` | Select to line start / end |
| `{select_paragraph_up}` / `{select_paragraph_down}` | Select one paragraph |
| `{select_doc_start}` / `{select_doc_end}` | Select to start / end of text |
| `{select_all}` | Select all text |
| `{cut_selection}` | Cut selection |
| `{copy_selection}` | Copy selection |

**Other**
| Key | Action |
|-----|--------|
| `{tab}` | Path completion / accept autocomplete |
| `{clear_input}` | Clear input / cancel autocomplete |
| `{clear}` | Interrupt running work, keeping the draft; when idle, clear the draft (Up recalls it) (first) / exit (second) |
"
    );
    if !interrupt.is_empty() {
        let _ = writeln!(hotkeys, "| `{interrupt}` | Interrupt current operation |");
    }
    let _ = writeln!(
        hotkeys,
        r"| `{exit}` | Exit (when editor is empty) |
| `{suspend}` | Suspend to background |
| `{select_model}` | Open model selector |
| `{cycle_recent_model}` | Switch to the next recently used model |
| `{cycle_thinking}` | Cycle thinking level |
| `{history_search}` | Search prompt history |
| `{shortcuts}` | Show the most useful keys (on an empty prompt; type to dismiss) |
| `{expand_tools}` | Cycle overview → thinking + diffs → all output |"
    );
    let _ = writeln!(
        hotkeys,
        r"| `{focus_subagents}` | Focus activity (←/→ select group, Enter open) |
| `{external_editor}` | Edit message in external editor |
| `{prompt_stash}` | Stash or restore draft prompt |
| `{follow_up}` | Queue follow-up message |
| `{browse_queue}` / `{browse_queue_newer}` | Browse and edit queued messages |
| `{reorder_queue}` | Reorder the selected queued message |
| `{paste_image}` | Paste image from clipboard |
| `/` | Slash commands |

**Transcript navigation (the always-fullscreen surface)**
| Key | Action |
|-----|--------|
| `{viewport_page_up}` / `{viewport_page_down}` | Scroll transcript by page |
| `{viewport_top}` | Scroll to top |
| `{viewport_follow}` | Scroll to bottom and follow output |
| `{viewport_previous_prompt}` / `{viewport_next_prompt}` | Jump to the previous / next prompt |
| `{transcript_search}` | Search the conversation: Enter stays at the match, Esc goes back |
| `{search_next}` / `{search_previous}` | Next / previous match while searching |
| mouse wheel | Scroll transcript |
| mouse drag | Select and copy text |
| mouse double-click / triple-click | Copy a word / a row |
| mouse click on link | Open link in browser |
| mouse click on image | View it full-screen (Esc, q or a click closes) |
| mouse click on the tray's model / thinking level | Open the model / effort picker |

**Model picker (`/model`)**
| Key | Action |
|-----|--------|
| `{cursor_left}` / `{cursor_right}` | Change the highlighted model's effort |
| `{model_actions}` | The highlighted model's actions (default, effort, favorite, details) |
| `{model_sort}` | Cycle the sort (recent, name, price, context) |
| `{model_filters}` | Cycle the provider / billing / capability / context filter |
| `{model_scope}` | Switch between the scoped models and the catalog |

**Session changes (`/diff`)**
| Key | Action |
|-----|--------|
| `{changes_open}` | Open the files changed this turn, and whether a test ran after each |
| `{changes_scope}` | Switch between this turn and the whole session |
| `{select_confirm}` | Show the selected file's diff |
| `{changes_attach}` | Attach the selected file's diff to the next message |
| `{select_cancel}` | Close the panel |

**Usage page (`/usage`)**
| Key | Action |
|-----|--------|
| `{usage_refresh}` | Refresh provider quotas and spend |
| `{select_confirm}` | Open the details view |
| `{usage_overview}` | Switch between overview and details |
| `{select_cancel}` | Back to the overview / close the page |"
    );
    hotkeys
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guide_renders_default_keys() {
        let kb = KeybindingsManager::new();
        let guide = hotkeys_guide(&kb);
        assert!(guide.contains("| `Ctrl+O` | Cycle overview"), "{guide}");
        assert!(
            guide.contains("| `Esc` | Clear input / cancel autocomplete |"),
            "{guide}"
        );
        // The interrupt row is conditional: no default binding, no row.
        assert!(!guide.contains("Interrupt current operation |"), "{guide}");
        // The old `?` quick-shortcut overlay stays removed (the operator's 2026-09-26
        // directive); the `?` shortcut overview names its own row.
        assert!(!guide.contains("quick shortcuts"), "{guide}");
        assert!(
            guide.contains(
                "| `?` | Show the most useful keys (on an empty prompt; type to dismiss) |"
            ),
            "{guide}"
        );
        // The fullscreen toggle is retired (the operator's 2026-09-28 ruling):
        // the guide never advertises `/fullscreen`.
        assert!(
            guide.contains("**Transcript navigation (the always-fullscreen surface)**"),
            "{guide}"
        );
        assert!(!guide.contains("/fullscreen"), "{guide}");
        // The suspend binding and the paragraph/doc selection pairs gained rows,
        // and the queue browse row names both of its keys.
        assert!(
            guide.contains("| `Ctrl+Z` | Suspend to background |"),
            "{guide}"
        );
        let alt = crate::keybindings::format_key_text("alt");
        assert!(
            guide.contains(&format!(
                "| `Shift+Ctrl+\u{2191}` / `Shift+{alt}+\u{2193}` | Select one paragraph |"
            )),
            "{guide}"
        );
        assert!(guide.contains("Select to start / end of text"), "{guide}");
        // Every composer binding lists, the prompt-history search among them.
        assert!(
            guide.contains("| `Ctrl+R` | Search prompt history |"),
            "{guide}"
        );
        assert!(
            guide.contains(&format!(
                "| `{alt}+\u{2191}` / `{alt}+\u{2193}` | Browse and edit queued messages |"
            )),
            "{guide}"
        );
    }

    #[test]
    fn guide_renders_user_overrides() {
        let mut cfg = crate::keybindings::KeybindingsConfig::new();
        cfg.insert(
            "app.tools.expand".to_string(),
            vec!["ctrl+alt+x".to_string()],
        );
        let kb = KeybindingsManager::with_user_bindings(cfg);
        let guide = hotkeys_guide(&kb);
        let alt = crate::keybindings::format_key_text("alt");
        assert!(
            guide.contains(&format!("| `Ctrl+{alt}+X` | Cycle overview")),
            "{guide}"
        );
        assert!(!guide.contains("`Ctrl+O`"), "{guide}");
    }

    #[test]
    fn guide_renders_disabled_binding_with_empty_key_cell() {
        // TS renders the expandTools row unconditionally: a disabled binding
        // (an empty user override) keeps the row with an empty key cell; only
        // `app.interrupt` is conditional (its row omits when unbound).
        let mut cfg = crate::keybindings::KeybindingsConfig::new();
        cfg.insert("app.tools.expand".to_string(), Vec::new());
        let kb = KeybindingsManager::with_user_bindings(cfg);
        let guide = hotkeys_guide(&kb);
        assert!(guide.contains("| `` | Cycle overview"), "{guide}");
        assert!(!guide.contains("`Ctrl+O`"), "{guide}");
    }
}
