//! The `/tree` selector surface (also the Esc Esc rewind): the bordered pane
//! over the tree list, its label-edit input, the post-selection "Rewind to
//! here?" choice (code and conversation, conversation only, code only), and
//! the "Summarize branch?" choice a conversation move asks next (TS
//! `TreeSelectorComponent`).

use crate::keybindings::KeybindingsManager;
use crate::menu_chrome::{title_row, EscVerb, Footer, HintRank};
use crate::search_input::SearchInput;
use crate::theme::{Theme, ThemeColor};
use crate::tree_list::{FilterMode, TreeList, TreeListAction};
use crate::tree_nodes::{build_tree, TreeNode};
use crate::width::truncate_line;
use crate::Line;
use serde_json::Value;

/// What the caller must run after a key press.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TreeSelectorAction {
    /// Nothing emitted; the view re-renders from the component state.
    None,
    /// Rewind to the entry (the daemon `navigate_tree` call): the
    /// conversation, the workspace files, or both, by `scope`.
    Navigate {
        target_id: String,
        scope: RewindScope,
        summarize: bool,
        custom_instructions: Option<String>,
    },
    Cancel,
    /// A label was saved: persist it (`set_session_entry_label`).
    LabelChange {
        entry_id: String,
        label: Option<String>,
    },
}

/// What a rewind puts back, in the order the choice lists them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RewindScope {
    /// The conversation moves to the point and the files go back to its
    /// checkpoint (the default).
    CodeAndConversation,
    /// The conversation moves; the files stay as they are.
    ConversationOnly,
    /// The files go back to the point's checkpoint; the conversation stays.
    CodeOnly,
}

impl RewindScope {
    const ALL: [RewindScope; 3] = [
        RewindScope::CodeAndConversation,
        RewindScope::ConversationOnly,
        RewindScope::CodeOnly,
    ];

    /// The choice's row text.
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            RewindScope::CodeAndConversation => "Restore code and conversation",
            RewindScope::ConversationOnly => "Restore conversation only",
            RewindScope::CodeOnly => "Restore code only",
        }
    }

    /// Whether the conversation moves.
    #[must_use]
    pub fn moves_conversation(self) -> bool {
        match self {
            RewindScope::CodeAndConversation | RewindScope::ConversationOnly => true,
            RewindScope::CodeOnly => false,
        }
    }

    /// Whether the workspace files are restored.
    #[must_use]
    pub fn restores_code(self) -> bool {
        match self {
            RewindScope::CodeAndConversation | RewindScope::CodeOnly => true,
            RewindScope::ConversationOnly => false,
        }
    }
}

/// The interactive modes inside the selector pane.
enum Mode {
    /// The tree list.
    Tree,
    /// The label input for one entry (TS `LabelInput`): the search
    /// input holds the draft, so its full edit grammar (Backspace,
    /// Delete, the word/line kills) owns the non-intercepted keys.
    LabelInput {
        entry_id: String,
        input: SearchInput,
    },
    /// "Rewind to here?": what goes back (code, conversation, or both).
    Restore { target_id: String, selected: usize },
    /// "Summarize branch?" (the TS three-option selector), for a rewind
    /// that moves the conversation.
    Summarize {
        target_id: String,
        scope: RewindScope,
        selected: usize,
    },
    /// Custom summarization instructions (the TS inline editor).
    CustomPrompt {
        target_id: String,
        scope: RewindScope,
        input: SearchInput,
    },
}

const SUMMARIZE_OPTIONS: [&str; 3] = ["No summary", "Summarize", "Summarize with custom prompt"];

/// The `/tree` selector.
pub struct TreeSelector {
    list: TreeList,
    mode: Mode,
    /// The `branchSummary.skipPrompt` setting: select navigates
    /// directly with no summary instead of asking.
    skip_summarize_prompt: bool,
}

impl TreeSelector {
    /// Build the selector over the `get_session_tree` response data.
    pub fn new(
        data: &Value,
        terminal_rows: u16,
        skip_summarize_prompt: bool,
        initial_filter_mode: FilterMode,
    ) -> Option<Self> {
        let flat = crate::tree_nodes::parse_flat_nodes(data);
        if flat.is_empty() {
            return None;
        }
        let tree: Vec<TreeNode> = build_tree(flat);
        if tree.is_empty() {
            return None;
        }
        let leaf_id = data
            .get("leafId")
            .and_then(Value::as_str)
            .map(str::to_string);
        let max_visible_lines = (terminal_rows as usize / 2).max(5);
        let list = TreeList::new(&tree, leaf_id, max_visible_lines, None, initial_filter_mode);
        Some(TreeSelector {
            list,
            mode: Mode::Tree,
            skip_summarize_prompt,
        })
    }

    /// The current leaf id (the caller's no-op check).
    #[must_use]
    pub fn current_leaf_id(&self) -> Option<&str> {
        self.list.current_leaf_id()
    }

    /// Re-open helper: after a cancelled branch summary, TS re-shows
    /// the selector with the same selection.
    pub fn set_initial_selection(&mut self, entry_id: Option<&str>) {
        self.list.move_selection_to(entry_id);
    }

    /// Apply a saved label locally.
    pub fn update_label(&mut self, entry_id: &str, label: Option<&str>) {
        self.list
            .update_node_label(entry_id, label.map(str::to_string), "");
    }

    /// One bracketed paste (TS routes the raw data to the open input):
    /// the label and custom-prompt inputs take it, the tree search
    /// appends it, and the summarize choice list consumes it.
    pub fn paste(&mut self, text: &str) {
        match &mut self.mode {
            Mode::Tree => self.list.paste(text),
            Mode::LabelInput { input, .. } | Mode::CustomPrompt { input, .. } => input.paste(text),
            Mode::Restore { .. } | Mode::Summarize { .. } => {}
        }
    }

    /// Handle one key id; the emitted action carries the caller's work.
    pub fn handle_key(&mut self, kb: &KeybindingsManager, id: &str) -> TreeSelectorAction {
        match &mut self.mode {
            Mode::Tree => match self.list.handle_key(kb, id) {
                TreeListAction::Select(target_id) => {
                    self.mode = Mode::Restore {
                        target_id,
                        selected: 0,
                    };
                    TreeSelectorAction::None
                }
                TreeListAction::Cancel => TreeSelectorAction::Cancel,
                TreeListAction::EditLabel(entry_id) => {
                    // TS `LabelInput` seeds the input with the current label
                    // (`setValue`, which leaves the caret at 0); the port's
                    // prefill puts it at the end.
                    let current = self.list.label_of(&entry_id).unwrap_or_default();
                    let mut input = SearchInput::new();
                    input.prefill(&current);
                    self.mode = Mode::LabelInput { entry_id, input };
                    TreeSelectorAction::None
                }
                TreeListAction::None => TreeSelectorAction::None,
            },
            Mode::LabelInput { entry_id, input } => {
                if kb.matches(id, "tui.select.confirm") {
                    let label = input.value().trim().to_string();
                    let label = (!label.is_empty()).then_some(label);
                    let action = TreeSelectorAction::LabelChange {
                        entry_id: entry_id.clone(),
                        label,
                    };
                    self.mode = Mode::Tree;
                    action
                } else if kb.matches(id, "tui.select.cancel") {
                    self.mode = Mode::Tree;
                    TreeSelectorAction::None
                } else {
                    // TS `LabelInput.handleInput`: every other key id goes whole to the input.
                    input.handle_key(id, kb);
                    TreeSelectorAction::None
                }
            }
            Mode::Restore {
                target_id,
                selected,
            } => {
                let options = RewindScope::ALL.len();
                if kb.matches(id, "tui.select.confirm") {
                    let target_id = target_id.clone();
                    let scope = RewindScope::ALL[*selected];
                    // Only a conversation move leaves a branch to summarize.
                    if scope.moves_conversation() && !self.skip_summarize_prompt {
                        self.mode = Mode::Summarize {
                            target_id,
                            scope,
                            selected: 0,
                        };
                        return TreeSelectorAction::None;
                    }
                    self.mode = Mode::Tree;
                    TreeSelectorAction::Navigate {
                        target_id,
                        scope,
                        summarize: false,
                        custom_instructions: None,
                    }
                } else if kb.matches(id, "tui.select.up") {
                    *selected = (*selected + options - 1) % options;
                    TreeSelectorAction::None
                } else if kb.matches(id, "tui.select.down") {
                    *selected = (*selected + 1) % options;
                    TreeSelectorAction::None
                } else if kb.matches(id, "tui.select.cancel") {
                    // Escape re-opens the tree with the same selection.
                    self.mode = Mode::Tree;
                    TreeSelectorAction::None
                } else {
                    TreeSelectorAction::None
                }
            }
            Mode::Summarize {
                target_id,
                scope,
                selected,
            } => {
                if kb.matches(id, "tui.select.confirm") {
                    let (target_id, scope) = (target_id.clone(), *scope);
                    match *selected {
                        0 => {
                            self.mode = Mode::Tree;
                            TreeSelectorAction::Navigate {
                                target_id,
                                scope,
                                summarize: false,
                                custom_instructions: None,
                            }
                        }
                        1 => {
                            self.mode = Mode::Tree;
                            TreeSelectorAction::Navigate {
                                target_id,
                                scope,
                                summarize: true,
                                custom_instructions: None,
                            }
                        }
                        _ => {
                            self.mode = Mode::CustomPrompt {
                                target_id,
                                scope,
                                input: SearchInput::new(),
                            };
                            TreeSelectorAction::None
                        }
                    }
                } else if kb.matches(id, "tui.select.up") {
                    *selected = (*selected + SUMMARIZE_OPTIONS.len() - 1) % SUMMARIZE_OPTIONS.len();
                    TreeSelectorAction::None
                } else if kb.matches(id, "tui.select.down") {
                    *selected = (*selected + 1) % SUMMARIZE_OPTIONS.len();
                    TreeSelectorAction::None
                } else if kb.matches(id, "tui.select.cancel") {
                    // Escape goes back to the rewind choice it came from.
                    let selected = RewindScope::ALL
                        .iter()
                        .position(|option| option == scope)
                        .unwrap_or(0);
                    self.mode = Mode::Restore {
                        target_id: target_id.clone(),
                        selected,
                    };
                    TreeSelectorAction::None
                } else {
                    TreeSelectorAction::None
                }
            }
            Mode::CustomPrompt {
                target_id,
                scope,
                input,
            } => {
                if kb.matches(id, "tui.select.confirm") {
                    let instructions = input.value().trim().to_string();
                    let target_id = target_id.clone();
                    let scope = *scope;
                    self.mode = Mode::Tree;
                    TreeSelectorAction::Navigate {
                        target_id,
                        scope,
                        summarize: true,
                        custom_instructions: (!instructions.is_empty()).then_some(instructions),
                    }
                } else if kb.matches(id, "tui.select.cancel") {
                    // A cancelled editor loops back to the choice.
                    let target_id = target_id.clone();
                    self.mode = Mode::Summarize {
                        target_id,
                        scope: *scope,
                        selected: 2,
                    };
                    TreeSelectorAction::None
                } else {
                    // TS's custom-prompt editor (`ExtensionEditorComponent`) takes
                    // every other key id whole.
                    input.handle_key(id, kb);
                    TreeSelectorAction::None
                }
            }
        }
    }

    /// The menu's search query (empty when not searching).
    #[must_use]
    pub fn query(&self) -> &str {
        self.list.search_query()
    }

    /// The full pane.
    #[must_use]
    pub fn render(&self, theme: &Theme, width: usize, kb: &KeybindingsManager) -> Vec<Line> {
        let border = || vec![theme.fg_span(ThemeColor::Border, "─".repeat(width.max(1)))];
        let mut lines: Vec<Line> = Vec::new();
        lines.push(Vec::new());
        lines.push(border());
        lines.push(title_row(theme, width, "Session tree"));
        let query = self.list.search_query();
        lines.extend(crate::menu_panel::search_field_lines(
            theme,
            width,
            query,
            query.chars().count(),
            matches!(self.mode, Mode::Tree),
            "Search entries",
        ));
        lines.push(Vec::new());
        match &self.mode {
            Mode::Tree
            | Mode::Restore { .. }
            | Mode::Summarize { .. }
            | Mode::CustomPrompt { .. } => {
                lines.extend(self.list.render(theme, width, kb));
                match &self.mode {
                    Mode::Restore {
                        selected,
                        target_id,
                    } => {
                        lines.push(Vec::new());
                        let jump = self.list.branch_jump(target_id);
                        let consequence = match jump.turns_left {
                            0 => "no turn after this point on the branch".to_string(),
                            1 => "undoes 1 turn after this point".to_string(),
                            n => format!("undoes {n} turns after this point"),
                        };
                        let options = RewindScope::ALL.map(RewindScope::label);
                        lines.extend(render_choice(
                            theme,
                            width,
                            Choice {
                                consequence: &consequence,
                                question: "Rewind to here?",
                                options: &options,
                                selected: *selected,
                            },
                        ));
                    }
                    Mode::Summarize {
                        selected,
                        target_id,
                        ..
                    } => {
                        lines.push(Vec::new());
                        let jump = self.list.branch_jump(target_id);
                        let head = if jump.edits_message {
                            "the head moves before this message"
                        } else {
                            "the head moves here"
                        };
                        let consequence = match jump.turns_left {
                            0 => head.to_string(),
                            1 => format!("{head}; 1 turn stays as a branch"),
                            n => format!("{head}; {n} turns stay as a branch"),
                        };
                        lines.extend(render_choice(
                            theme,
                            width,
                            Choice {
                                consequence: &consequence,
                                question: "Summarize branch?",
                                options: &SUMMARIZE_OPTIONS,
                                selected: *selected,
                            },
                        ));
                    }
                    Mode::CustomPrompt { input, .. } => {
                        lines.push(Vec::new());
                        lines.push(truncate_line(
                            &vec![theme.fg_span(
                                ThemeColor::Muted,
                                "  Custom summarization instructions".to_string(),
                            )],
                            width,
                            "",
                        ));
                        lines.push(input_row(theme, width, input));
                    }
                    Mode::Tree | Mode::LabelInput { .. } => {}
                }
            }
            Mode::LabelInput { input, .. } => {
                lines.push(truncate_line(
                    &vec![
                        theme.fg_span(ThemeColor::Muted, "  Label (empty to remove):".to_string())
                    ],
                    width,
                    "",
                ));
                lines.push(input_row(theme, width, input));
            }
        }
        lines.push(Vec::new());
        lines.extend(self.footer(kb).rows(theme, width));
        lines.push(border());
        lines
    }

    /// The footer for the active mode: the tree's navigation, fold, label, and filter keys; the
    /// summarize choice's navigation; the input panes' save. Every key renders from the effective
    /// bindings, and Esc goes back out of the inner panes.
    fn footer(&self, kb: &KeybindingsManager) -> Footer {
        match &self.mode {
            Mode::Tree => {
                // A filter that hides every entry leaves nothing to move to, fold, label, or
                // select: the footer keeps the filter keys and the way out.
                let selected = self.list.selected_id();
                let footer =
                    Footer::new().enter(kb, selected.as_ref().map(|_| "navigates to this entry"));
                let footer = match selected {
                    Some(_) => footer
                        .navigate(kb)
                        .bound(
                            kb,
                            &["tui.editor.cursorLeft", "tui.editor.cursorRight"],
                            "page",
                            HintRank::Extra,
                        )
                        .bound(
                            kb,
                            &["app.tree.foldOrUp", "app.tree.unfoldOrDown"],
                            "fold",
                            HintRank::Extra,
                        )
                        .bound(kb, &["app.tree.editLabel"], "label", HintRank::Useful),
                    None => footer,
                };
                let footer = footer
                    .bound(
                        kb,
                        &[
                            "app.tree.filter.cycleForward",
                            "app.tree.filter.cycleBackward",
                        ],
                        "filter",
                        HintRank::Useful,
                    )
                    .bound(
                        kb,
                        &[
                            "app.tree.filter.default",
                            "app.tree.filter.noTools",
                            "app.tree.filter.userOnly",
                            "app.tree.filter.labeledOnly",
                            "app.tree.filter.all",
                        ],
                        "filters",
                        HintRank::Extra,
                    )
                    .bound(
                        kb,
                        &["app.tree.toggleLabelTimestamp"],
                        "label time",
                        HintRank::Extra,
                    );
                match selected {
                    Some(_) => footer.bound(kb, &["tui.select.confirm"], "select", HintRank::Core),
                    None => footer,
                }
                .esc(kb, EscVerb::Close)
            }
            Mode::Restore { .. } | Mode::Summarize { .. } => Footer::new()
                .navigate(kb)
                .bound(kb, &["tui.select.confirm"], "select", HintRank::Core)
                .esc(kb, EscVerb::Back),
            Mode::LabelInput { .. } | Mode::CustomPrompt { .. } => Footer::new()
                .bound(kb, &["tui.select.confirm"], "save", HintRank::Core)
                .esc(kb, EscVerb::Back),
        }
    }
}

/// The input panes' field row (TS `LabelInput.render`): the two-space
/// indent, then `Input.render` at the remaining width with its caret.
fn input_row(theme: &Theme, width: usize, input: &SearchInput) -> Line {
    let mut row = vec![crate::Span::raw("  ")];
    row.extend(crate::menu_panel::input_render(
        theme,
        width.saturating_sub(2),
        input.value(),
        input.cursor(),
        /*focused*/ true,
    ));
    truncate_line(&row, width, "")
}

/// One post-selection choice: its consequence line, its question, and its rows.
#[derive(Clone, Copy)]
struct Choice<'a> {
    /// What the move does to the session.
    consequence: &'a str,
    question: &'a str,
    options: &'a [&'a str],
    selected: usize,
}

/// A post-selection choice (the rewind's scope, the summarize options) under one fixed
/// consequence line, which never wraps, so the options never move.
fn render_choice(theme: &Theme, width: usize, choice: Choice<'_>) -> Vec<Line> {
    let mut lines = vec![
        truncate_line(
            &vec![theme.fg_span(ThemeColor::Text, format!("  {}", choice.consequence))],
            width,
            "\u{2026}",
        ),
        truncate_line(
            &vec![theme.fg_span(ThemeColor::Muted, format!("  {}", choice.question))],
            width,
            "",
        ),
    ];
    for (index, option) in choice.options.iter().enumerate() {
        lines.push(crate::menu_panel::menu_row(
            theme,
            width,
            vec![crate::Span::raw(option.to_string())],
            &[],
            index == choice.selected,
        ));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::{ColorMode, Theme};
    use serde_json::{json, Value};

    /// A selector over one visible user-message node (the default filter
    /// hides settings-class entries, so the fixtures use `wire_chain`).
    fn selector() -> TreeSelector {
        TreeSelector::new(&wire_chain(1), 40, false, FilterMode::Default)
            .expect("a selector over one node")
    }

    fn frame_text(frame: &[Line]) -> String {
        frame
            .iter()
            .map(|line| {
                line.iter()
                    .map(|span| span.content.as_str())
                    .collect::<String>()
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// The tree's footer renders every key from the effective bindings: a rebound label or filter
    /// key moves with the handler.
    #[test]
    fn tree_footer_renders_the_effective_bindings() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let text = frame_text(&selector().render(&theme, 240, &kb));
        assert!(
            text.contains(
                "  \u{2191}/\u{2193} navigate \u{b7} \u{2190}/\u{2192} page \u{b7} Ctrl+\u{2190}/Ctrl+\u{2192} fold \u{b7} Shift+L label \u{b7} Ctrl+O/Shift+Ctrl+O filter \u{b7} Ctrl+D/Ctrl+T/Ctrl+U/Ctrl+L/Ctrl+A filters \u{b7} Shift+T label time \u{b7} Enter select \u{b7} Esc close"
            ),
            "{text}"
        );
        let mut cfg = crate::keybindings::KeybindingsConfig::new();
        cfg.insert("app.tree.editLabel".to_string(), vec!["ctrl+b".to_string()]);
        cfg.insert(
            "app.tree.filter.noTools".to_string(),
            vec!["ctrl+y".to_string()],
        );
        let kb = KeybindingsManager::with_user_bindings(cfg);
        let text = frame_text(&selector().render(&theme, 240, &kb));
        assert!(text.contains("Ctrl+B label"), "{text}");
        assert!(
            text.contains("Ctrl+D/Ctrl+Y/Ctrl+U/Ctrl+L/Ctrl+A filters"),
            "{text}"
        );
        assert!(!text.contains("Shift+L label"), "{text}");
    }

    /// The inner panes' footers: the summarize choice goes back with Esc, the label input saves
    /// with the effective confirm key, and an unbound Esc drops its hint.
    #[test]
    fn inner_pane_footers_render_the_effective_bindings() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let mut sel = selector();
        sel.handle_key(&kb, "enter");
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(
            text.contains("  \u{2191}/\u{2193} navigate \u{b7} Enter select \u{b7} Esc back"),
            "{text}"
        );
        let mut cfg = crate::keybindings::KeybindingsConfig::new();
        cfg.insert("tui.select.confirm".to_string(), vec!["ctrl+m".to_string()]);
        let kb = KeybindingsManager::with_user_bindings(cfg);
        let mut sel = selector();
        sel.handle_key(&kb, "shift+l");
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(text.contains("  Ctrl+M save \u{b7} Esc back"), "{text}");
        let mut cfg = crate::keybindings::KeybindingsConfig::new();
        cfg.insert("tui.select.cancel".to_string(), Vec::new());
        let kb = KeybindingsManager::with_user_bindings(cfg);
        let mut sel = selector();
        sel.handle_key(&kb, "enter");
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(text.contains("Enter select\n"), "{text}");
        assert!(!text.contains("Esc back"), "{text}");
    }

    /// Every non-intercepted key reaches the label input: the typed
    /// space lands, ctrl+w deletes the trailing word, ctrl+u clears the
    /// draft.
    #[test]
    fn label_input_edits_through_the_full_key_grammar() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let mut sel = selector();
        sel.handle_key(&kb, "shift+l");
        for key in ["a", "b", "space", "c", "d"] {
            sel.handle_key(&kb, key);
        }
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(text.contains("ab cd"), "the typed space lands: {text}");
        sel.handle_key(&kb, "ctrl+w");
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(
            text.contains("ab "),
            "ctrl+w deletes the trailing word: {text}"
        );
        // The cleared draft saves as the label's removal (TS
        // `onSubmit`'s empty-label arm — the frame's hint rows would
        // swallow a plain substring check, so the action carries the
        // proof).
        sel.handle_key(&kb, "ctrl+u");
        let action = sel.handle_key(&kb, "enter");
        assert_eq!(
            action,
            TreeSelectorAction::LabelChange {
                entry_id: "n0".to_string(),
                label: None,
            },
            "ctrl+u clears the label"
        );
        // The save hands a typed draft out (TS `onSubmit`).
        sel.handle_key(&kb, "shift+l");
        sel.handle_key(&kb, "x");
        let action = sel.handle_key(&kb, "enter");
        assert_eq!(
            action,
            TreeSelectorAction::LabelChange {
                entry_id: "n0".to_string(),
                label: Some("x".to_string()),
            }
        );
    }

    /// TS's custom-prompt editor (the `ExtensionEditorComponent`) hands
    /// every non-intercepted key to the full editor grammar.
    #[test]
    fn custom_prompt_edits_through_the_full_key_grammar() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let mut sel = selector();
        // Enter opens the rewind choice, Enter on its default the summarize
        // choice; its third option opens the custom-prompt editor.
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "down");
        sel.handle_key(&kb, "down");
        sel.handle_key(&kb, "enter");
        for key in ["s", "u", "m", "space", "i", "t"] {
            sel.handle_key(&kb, key);
        }
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(text.contains("sum it"), "the typed space lands: {text}");
        sel.handle_key(&kb, "ctrl+w");
        let text = frame_text(&sel.render(&theme, 120, &kb));
        assert!(
            text.contains("sum "),
            "ctrl+w deletes the trailing word: {text}"
        );
        // Enter submits the trimmed instructions (TS `onSubmit`).
        let action = sel.handle_key(&kb, "enter");
        assert_eq!(
            action,
            TreeSelectorAction::Navigate {
                target_id: "n0".to_string(),
                scope: RewindScope::CodeAndConversation,
                summarize: true,
                custom_instructions: Some("sum".to_string()),
            }
        );
        // The cancel arm keeps its ladder: escape returns to the choice,
        // and Enter on the choice re-opens the editor with an empty draft
        // (TS's cancelled editor loops back to the choice — the frame's
        // hint rows would swallow a plain substring check, so the
        // submitted instructions carry the proof).
        let mut sel = selector();
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "down");
        sel.handle_key(&kb, "down");
        sel.handle_key(&kb, "enter");
        for key in ["o", "l", "d"] {
            sel.handle_key(&kb, key);
        }
        sel.handle_key(&kb, "escape");
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "b");
        let action = sel.handle_key(&kb, "enter");
        assert_eq!(
            action,
            TreeSelectorAction::Navigate {
                target_id: "n0".to_string(),
                scope: RewindScope::CodeAndConversation,
                summarize: true,
                custom_instructions: Some("b".to_string()),
            },
            "the reopened editor starts empty, so the draft is exactly the new keystroke"
        );
    }

    /// A paste lands in the active input (TS routes the raw data to the
    /// open `Input`): the label editor takes it, the tree search appends
    /// it, and the rewind choice list consumes it.
    #[test]
    fn a_paste_reaches_the_open_input() {
        let kb = KeybindingsManager::new();
        // The label input.
        let mut sel = selector();
        sel.handle_key(&kb, "shift+l");
        sel.paste("renamed");
        let value = match &sel.mode {
            Mode::LabelInput { input, .. } => input.value().to_string(),
            _ => panic!("the label input stays open"),
        };
        assert_eq!(value, "renamed");
        sel.handle_key(&kb, "escape");
        // The tree search appends it.
        sel.paste("chain");
        assert_eq!(sel.list.search_query(), "chain");
        // The rewind choice list consumes it (a fresh selector, the
        // search-filtered list above has no confirm target).
        let mut sel = selector();
        sel.handle_key(&kb, "enter");
        assert!(matches!(sel.mode, Mode::Restore { .. }));
        sel.paste("ignored");
        assert_eq!(sel.list.search_query(), "");
    }

    /// The summarize confirm says what the navigation does: jumping to a user message two turns
    /// up the chain moves the head before it, so that message and the two after it stay behind
    /// as a branch, on one fixed line above the choice.
    #[test]
    fn the_summarize_confirm_names_the_turns_left_behind() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let mut sel = TreeSelector::new(&wire_chain(4), 40, false, FilterMode::Default)
            .expect("a selector over the chain");
        sel.handle_key(&kb, "up");
        sel.handle_key(&kb, "up");
        sel.handle_key(&kb, "enter");
        sel.handle_key(&kb, "enter");
        let text: Vec<String> = sel
            .render(&theme, 80, &kb)
            .iter()
            .map(|line| line.iter().map(|span| span.content.as_str()).collect())
            .collect();
        let at = text
            .iter()
            .position(|row| row.contains("Summarize branch?"))
            .expect("the choice renders");
        assert_eq!(
            text[at - 1].trim_end(),
            "  the head moves before this message; 3 turns stay as a branch"
        );
    }

    /// A selected point asks what to rewind, code and conversation first:
    /// each choice hands out its scope (a conversation move goes on to the
    /// summarize choice unless the setting skips it, and Esc there comes
    /// back to the scope it chose); the code-only rewind never asks to
    /// summarize, since the conversation stays.
    #[test]
    fn a_selected_point_asks_what_to_rewind() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let skipping = || {
            TreeSelector::new(&wire_chain(3), 40, true, FilterMode::Default)
                .expect("a selector over the chain")
        };
        let navigate = |scope| TreeSelectorAction::Navigate {
            target_id: "n2".to_string(),
            scope,
            summarize: false,
            custom_instructions: None,
        };
        let choose = |sel: &mut TreeSelector, downs: usize| {
            sel.handle_key(&kb, "enter");
            for _ in 0..downs {
                sel.handle_key(&kb, "down");
            }
            sel.handle_key(&kb, "enter")
        };
        let mut sel = skipping();
        sel.handle_key(&kb, "enter");
        let text = frame_text(&sel.render(&theme, 80, &kb));
        let at = text.find("Rewind to here?").expect("the choice renders");
        let rows: Vec<&str> = text[at..]
            .lines()
            .skip(1)
            .take(3)
            .map(str::trim_end)
            .collect();
        let picked: Vec<TreeSelectorAction> =
            (0..3).map(|downs| choose(&mut skipping(), downs)).collect();
        // Asked to summarize: code only skips the question; Esc on it goes
        // back to the conversation-only row, which Enter picks again.
        let mut asking = TreeSelector::new(&wire_chain(3), 40, false, FilterMode::Default)
            .expect("a selector over the chain");
        let code_only = choose(&mut asking, 2);
        let mut asking = TreeSelector::new(&wire_chain(3), 40, false, FilterMode::Default)
            .expect("a selector over the chain");
        choose(&mut asking, 1);
        asking.handle_key(&kb, "escape");
        let again = asking.handle_key(&kb, "enter");
        let summarized = asking.handle_key(&kb, "enter");
        assert_eq!(
            (rows, picked, code_only, again, summarized),
            (
                vec![
                    "\u{203a} Restore code and conversation",
                    "  Restore conversation only",
                    "  Restore code only"
                ],
                vec![
                    navigate(RewindScope::CodeAndConversation),
                    navigate(RewindScope::ConversationOnly),
                    navigate(RewindScope::CodeOnly),
                ],
                navigate(RewindScope::CodeOnly),
                TreeSelectorAction::None,
                navigate(RewindScope::ConversationOnly),
            )
        );
    }

    /// The label pane draws its caret at the cursor (TS `Input.render`'s
    /// reversed cell): two lefts after "abc" put it on the "b".
    #[test]
    fn label_input_draws_the_caret_at_the_cursor() {
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let kb = KeybindingsManager::new();
        let mut sel = selector();
        sel.handle_key(&kb, "shift+l");
        for key in ["a", "b", "c", "left", "left"] {
            sel.handle_key(&kb, key);
        }
        let frame = sel.render(&theme, 120, &kb);
        let is_caret = |span: &crate::Span| {
            span.style
                .add_modifier
                .contains(ratatui::style::Modifier::REVERSED)
        };
        let row = frame
            .iter()
            .find(|line| line.iter().any(is_caret))
            .expect("the label row draws a caret");
        let at = row.iter().position(is_caret).expect("the caret cell");
        let before: String = row[..at].iter().map(|span| span.content.as_str()).collect();
        assert_eq!((before.as_str(), row[at].content.as_str()), ("  a", "b"));
    }

    /// The `get_session_tree` wire payload of a linear chain of user
    /// messages `n0..n{depth-1}`, leaf at the far end.
    fn wire_chain(depth: usize) -> Value {
        let mut flat_nodes = Vec::with_capacity(depth);
        let mut parent: Option<String> = None;
        for step in 0..depth {
            let id = format!("n{step}");
            flat_nodes.push(json!({
                "entry": {
                    "type": "message",
                    "id": id,
                    "parentId": parent,
                    "timestamp": "2024-01-01T00:00:00.000Z",
                    "message": {
                        "role": "user",
                        "content": format!("m{step}"),
                        "timestamp": 0,
                    },
                },
            }));
            parent = Some(id);
        }
        json!({
            "flatNodes": flat_nodes,
            "leafId": format!("n{}", depth - 1),
        })
    }

    /// A cycle-only or cycle-plus-clean-roots payload, with `leaf` as
    /// the reported leaf.
    fn wire_parents(leaf: &str) -> Value {
        json!({
            "flatNodes": [
                {
                    "entry": {
                        "type": "message", "id": "a", "parentId": "b",
                        "timestamp": "2024-01-01T00:00:00.000Z",
                        "message": { "role": "user", "content": "a", "timestamp": 0 },
                    },
                },
                {
                    "entry": {
                        "type": "message", "id": "b", "parentId": "a",
                        "timestamp": "2024-01-01T00:00:01.000Z",
                        "message": { "role": "user", "content": "b", "timestamp": 0 },
                    },
                },
                {
                    "entry": {
                        "type": "message", "id": "r", "parentId": null,
                        "timestamp": "2024-01-01T00:00:02.000Z",
                        "message": { "role": "user", "content": "r", "timestamp": 0 },
                    },
                },
                {
                    "entry": {
                        "type": "message", "id": "c", "parentId": "r",
                        "timestamp": "2024-01-01T00:00:03.000Z",
                        "message": { "role": "user", "content": "c", "timestamp": 0 },
                    },
                },
            ],
            "leafId": leaf,
        })
    }

    fn rows_text(selector: &TreeSelector, theme: &Theme, width: usize) -> Vec<String> {
        selector
            .render(theme, width, &KeybindingsManager::new())
            .iter()
            .map(|line| line.iter().map(|span| span.content.as_str()).collect())
            .collect()
    }

    #[test]
    fn empty_wire_tree_returns_none() {
        let empty = json!({ "flatNodes": [], "leafId": null });
        assert!(
            TreeSelector::new(&empty, 40, false, FilterMode::Default).is_none(),
            "empty flatNodes must not open"
        );
        let missing = json!({ "leafId": null });
        assert!(
            TreeSelector::new(&missing, 40, false, FilterMode::Default).is_none(),
            "missing flatNodes must not open"
        );
    }

    #[test]
    fn deep_wire_chain_opens_and_renders() {
        // The operator's crash input: a linear session tens of thousands
        // of entries deep — build, walk, and render stay off the call
        // stack.
        let data = wire_chain(30_000);
        let selector =
            TreeSelector::new(&data, 24, false, FilterMode::Default).expect("deep chain opens");
        assert_eq!(selector.current_leaf_id(), Some("n29999"));
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let text = rows_text(&selector, &theme, 80);
        assert!(
            text.iter().any(|row| row.contains("(30000/30000)")),
            "counter: {text:?}"
        );
        assert!(
            text.iter().any(|row| row.contains("m29999")),
            "leaf row rendered: {text:?}"
        );
    }

    #[test]
    fn single_wire_node_renders() {
        let data = wire_chain(1);
        let selector =
            TreeSelector::new(&data, 24, false, FilterMode::Default).expect("single node opens");
        assert_eq!(selector.current_leaf_id(), Some("n0"));
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let text = rows_text(&selector, &theme, 40);
        assert!(text.iter().any(|row| row.contains("user: m0")), "{text:?}");
        assert!(text.iter().any(|row| row.contains("(1/1)")), "{text:?}");
    }

    #[test]
    fn zero_terminal_rows_and_zero_width_render() {
        let data = wire_chain(2);
        let selector = TreeSelector::new(&data, 0, false, FilterMode::Default)
            .expect("selector opens at zero terminal rows");
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        let rows = selector.render(&theme, 0, &KeybindingsManager::new());
        assert!(!rows.is_empty());
        let rows = selector.render(&theme, 1, &KeybindingsManager::new());
        assert!(!rows.is_empty());
    }

    #[test]
    fn parent_cycles_terminate() {
        let cycle_only = json!({
            "flatNodes": [
                {
                    "entry": {
                        "type": "message", "id": "a", "parentId": "b",
                        "timestamp": "2024-01-01T00:00:00.000Z",
                        "message": { "role": "user", "content": "a", "timestamp": 0 },
                    },
                },
                {
                    "entry": {
                        "type": "message", "id": "b", "parentId": "a",
                        "timestamp": "2024-01-01T00:00:01.000Z",
                        "message": { "role": "user", "content": "b", "timestamp": 0 },
                    },
                },
            ],
            "leafId": "a",
        });
        assert!(TreeSelector::new(&cycle_only, 24, false, FilterMode::Default).is_none());
        let theme = Theme::builtin("prime", ColorMode::TrueColor);
        for leaf in ["c", "a"] {
            let selector = TreeSelector::new(&wire_parents(leaf), 24, false, FilterMode::Default)
                .expect("clean root survives a sibling cycle");
            assert_eq!(selector.current_leaf_id(), Some(leaf));
            let rows = selector.render(&theme, 60, &KeybindingsManager::new());
            assert!(!rows.is_empty());
        }
    }
}
