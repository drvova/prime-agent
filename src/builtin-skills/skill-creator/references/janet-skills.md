# Skills With Janet Source

A skill with Janet source is a markdown skill that also carries code for the
agent's kernel. Prime Agent evaluates the source in the session's Janet
kernel as it starts, so what it defines can be called from any `eval` cell,
next to the kernel's own functions.

## Contract

- The source is `skill.janet` beside `SKILL.md`, and any `*.janet` files in a
  `janet/` directory beside it. The `janet/` files load first, in file-name
  order, then `skill.janet`. A skill with neither is documentation only.
- The files are evaluated in the session's kernel as one cell: every
  top-level `def` and `defn` is global to the session. Name every function
  after the skill (`word-count-run`, `word-count-top`), so it cannot replace
  a kernel function or another skill's.
- Sources load when the session's kernel starts; a new or changed skill is
  loaded by the next session.
- A source that fails to read or evaluate leaves its skill unloaded; the
  other skills still load.
- Skills in the project's own directory are never loaded: only personal,
  package and built-in skills run code.
- `SKILL.md` must describe each function: its call form, what it returns and
  when to use it. The model learns of the functions only from there.

## Example

```
word-count/
├── SKILL.md
└── skill.janet
```

`skill.janet`:

```janet
(defn word-count-run
  "The :top (default 5) most frequent words of `text`: [[word count] ...]."
  [text &named top]
  (def counts (frequencies (filter |(not (empty? $)) (string/split " " text))))
  (take (or top 5) (sort-by |(- ($ 1)) (pairs counts))))
```

`SKILL.md` then documents it: "`(word-count-run text :top n)` returns the
`:top` (default 5) most frequent words as `[word count]` pairs."

## What the source can use

- Everything a cell can: the kernel API (`bash`, `fs-read`, `web-read`,
  `mcp-call`, `rlm-spawn`, ...; `(api-help)` prints its reference) and the
  Janet core a cell reaches (`json/decode` and `json/encode` included).
- Options are Janet's own: `&named` keywords and `&opt` positionals.
- There are no packages to depend on and no `import`. For work that needs
  another language, ship a script in the skill's `scripts/` directory and run
  it with `bash`, giving its absolute path.
- A skill function runs in the agent's kernel, so it can spawn sub-agents
  itself with `(rlm-spawn "subtask" :name "worker")`.
- Code runs when the file loads: keep the top level to definitions, with no
  network, no commands and nothing slow.

## Verifying

1. Write the files, then start a new session.
2. Call each function with a small input in a cell, and compare the answer
   with what `SKILL.md` says it returns.
3. Fix a failure in the source and start another session to load it again.
