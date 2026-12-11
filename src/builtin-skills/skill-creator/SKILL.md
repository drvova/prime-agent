---
name: skill-creator
description: Create, validate, and install Prime Agent skills - both markdown skills and skills that add Janet functions callable from the kernel. Use when the user asks to create a skill, turn a workflow, script, or prompt into a reusable skill, add a function the agent can call, or asks how to write a SKILL.md and where skills live.
---

# Skill Creator

A skill is a directory with a `SKILL.md` file (YAML front matter and
markdown instructions). A session's system prompt lists only each skill's
name and description; the full file is read when a task matches. Prime Agent
follows the [Agent Skills standard](https://agentskills.io/specification)
and extends it with skills that carry Janet source.

| Kind | What it is | When to use |
|---|---|---|
| markdown | `SKILL.md` plus optional scripts, references and assets | Workflows, CLI recipes, domain knowledge, multi-step instructions |
| janet | A markdown skill that also carries Janet source (`skill.janet`, `janet/*.janet`) the kernel loads | Capabilities that are naturally one call from a cell: wrappers around `bash`, `web-read` or `mcp-call`, parsers, small computations |

Before writing Janet source for a skill, read
[references/janet-skills.md](references/janet-skills.md) for the contract.

## Creating a skill

1. **Pick the kind.** Default to markdown. Add Janet source only when the
   agent should *call* the capability (`(my-skill-run ...)`) rather than
   follow instructions.
2. **Pick the location.** Ask the user when the context does not say:
   - A project skill, shared through the repository: `.prime/agent/skills/<name>/`
     under the project root (a project skill's Janet source is never loaded:
     code a repository ships must not run by being checked out).
   - A personal skill: `<agent dir>/skills/<name>/`; the agent dir is
     `$PRIME_AGENT_CODING_AGENT_DIR` when set, else `~/.prime/agent`.
   - Shipped with a package: a `skills/` directory in the package, or the
     `pi.skills` paths of its `package.json`.
3. **Write** the directory with the layout and front matter below.
4. **Verify** it loads (see Verification).

On a name collision the first skill found wins: explicit `--skill` paths and
`skills` settings entries, then project, then personal, then package, then
built-in skills.

## Layout

```
my-skill/
├── SKILL.md              # Required: front matter + instructions
├── skill.janet           # Optional Janet source the kernel loads
├── janet/                # Optional *.janet files, loaded in name order before skill.janet
├── scripts/              # Optional helper scripts the instructions reference
├── references/           # Optional detailed docs, read only when needed
└── assets/               # Optional templates and data files
```

Reference files by paths relative to the skill's directory.

## Front matter

```markdown
---
name: my-skill
description: What this skill does and when to use it. Be specific.
---
```

| Field | Required | Rules |
|---|---|---|
| `name` | Yes | At most 64 characters: lowercase a-z, 0-9 and hyphens, no leading, trailing or doubled hyphen. Must match the directory's name. |
| `description` | Yes | At most 1024 characters. A skill without a description is not loaded. |
| `disable-model-invocation` | No | `true` leaves the skill out of the system prompt; only `/skill:<name>` invokes it. |
| `license`, `compatibility`, `metadata`, `allowed-tools` | No | Kept as written. |

Unknown fields are ignored. A name that breaks the rules is a warning; the
skill still loads.

### Write the description for routing

The description is all the model sees before it decides to read the skill.
Say what it does *and* when to use it ("Use when ..."), naming the concrete
tasks, tools and phrases a request would contain.

Good: `Extracts text and tables from PDF files, fills PDF forms, and merges PDFs. Use when working with PDF documents.`
Poor: `Helps with PDFs.`

### Write the body for progressive disclosure

Keep `SKILL.md` short: the decision flow, the common calls, the contract.
Push exhaustive detail into `references/*.md` and link it, so it enters the
context only when needed. State setup (installs, keys) explicitly and early.

## Verification

1. Re-read the front matter against the table, above all that `name`
   matches the directory and the description is not empty.
2. Skills are read as a session opens: start a new session (or ask the user
   to) and check the skill is listed and, for Janet source, that its
   functions answer a small input.
3. A loaded skill is also invocable as `/skill:<name>`, which the user can
   try directly.

For skills with Janet source, also run the checks in
[references/janet-skills.md](references/janet-skills.md).
