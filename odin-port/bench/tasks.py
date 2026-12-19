"""Benchmark tasks shared by the scripted model server and the runner.

Each task is a scripted tool-using conversation: the model server replays its steps as
`eval` tool calls, written once per dialect -- Scheme for the Rust agent's Chez kernel,
Janet for the Odin + Janet port -- doing the same real work in a fixture workspace, then
answers. `expect` is a substring the tool result must contain (proof the tool ran and
returned the right data); `check` verifies the workspace afterwards.
"""
import os


def lit(s):
    """A string literal valid in both Janet and Scheme."""
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


# Scheme helpers: the kernel's fs-* functions return association lists; `len` accepts
# both lists and vectors so the cells do not depend on which one a field uses.
S_LEN = "(define (len x) (if (vector? x) (vector-length x) (length x)))"
S_FIELD = "(define (field r k) (cdr (assq k r)))"
S_PRELUDE = S_LEN + " " + S_FIELD + " "


def step(scheme, janet, expect):
    return {"scheme": scheme, "janet": janet, "expect": expect}


def bash_step(cmd, expect):
    # Janet: {:exit n :output s}; Scheme: alist with exit-code/output.
    return step(
        f"(let ([r (bash {lit(cmd)})]) (string-append \"exit=\" (number->string (cdr (assq 'exit-code r))) \"\\n\" (cdr (assq 'output r))))",
        f"(let [r (bash {lit(cmd)})] (string \"exit=\" (r :exit) \"\\n\" (r :output)))",
        expect,
    )


def read_step(path, expect):
    return step(f"(cdr (assq 'text (fs-read {lit(path)})))", f"(fs-read {lit(path)})", expect)


def edit_step(path, old, new):
    return step(
        f"(begin (fs-edit {lit(path)} (list (cons 'old {lit(old)}) (cons 'new {lit(new)}))) \"edited ok\")",
        f"(do (fs-edit {lit(path)} {lit(old)} {lit(new)}) \"edited ok\")",
        "edited ok",
    )


def grep_count_step(pattern, path, glob, label):
    return step(
        S_PRELUDE + f"(string-append \"{label}=\" (number->string (len (field (fs-grep {lit(pattern)} path: {lit(path)} glob: {lit(glob)}) 'matches))))",
        f"(string \"{label}=\" (length (fs-grep {lit(pattern)} :path {lit(path)} :glob {lit(glob)})))",
        None,
    )


def grep_lines_step(pattern, path, expect):
    return step(
        f"(cdr (assq 'text (fs-grep {lit(pattern)} path: {lit(path)})))",
        f"(string/join (fs-grep {lit(pattern)} :path {lit(path)}) \"\\n\")",
        expect,
    )


def find_count_step(path, glob, label):
    return step(
        S_PRELUDE + f"(string-append \"{label}=\" (number->string (len (field (fs-find path: {lit(path)} glob: {lit(glob)}) 'entries))))",
        f"(string \"{label}=\" (length (fs-find :path {lit(path)} :glob {lit(glob)})))",
        None,
    )


def write_step(path, text):
    return step(
        f"(begin (fs-write {lit(path)} {lit(text)}) \"written ok\")",
        f"(do (fs-write {lit(path)} {lit(text)}) \"written ok\")",
        "written ok",
    )


def with_expect(s, expect):
    return dict(s, expect=expect)


# ---------------------------------------------------------------- fixture workspace

def make_fixture(root):
    files = {
        "README.md": "# Widget\n\nWidget is a tiny fixture project for the agent benchmark.\n"
        "Version: 1.4.2\n\n## Layout\n\n- src/: the code\n- data/: inputs\n- check.sh: the acceptance check\n"
        + "".join(f"\nNote {i}: the quick brown fox jumps over the lazy dog.\n" for i in range(20)),
        "src/config.txt": "# widget settings\nname = widget\nmax_retries = 3\ntimeout_ms = 250\n",
        "src/a.py": "def parse(text):\n    # TODO: handle empty input\n    return text.split()\n\n"
        "def total(xs):\n    # TODO: overflow guard\n    return sum(xs)\n"
        + "".join(f"\ndef helper_{i}(x):\n    return x + {i}\n" for i in range(15)),
        "src/b.py": "def render(x):\n    # TODO: escape html\n    return str(x)\n",
        "src/c.py": "def main():\n    # TODO: argument parsing\n    print('widget')\n",
        "data/numbers.txt": "".join(f"{i}\n" for i in range(1, 101)),
        "check.sh": "#!/bin/sh\nif grep -q '^max_retries = 5$' src/config.txt; then echo CHECK OK; else echo CHECK FAIL; exit 1; fi\n",
    }
    for rel, text in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(text)


def _read(ws, rel):
    try:
        with open(os.path.join(ws, rel)) as f:
            return f.read()
    except OSError:
        return None


def check_unchanged(ws):
    return _read(ws, "src/config.txt") is not None and "max_retries = 3" in _read(ws, "src/config.txt")


def check_edit(ws):
    c = _read(ws, "src/config.txt") or ""
    return "max_retries = 5" in c and "max_retries = 3" not in c


def check_multi(ws):
    a = _read(ws, "src/a.py") or ""
    notes = _read(ws, "NOTES.md") or ""
    return (check_edit(ws) and "# handled: empty input" in a and "TODO: handle empty input" not in a
            and "Resolved 1 TODO" in notes)


PYCHECK = "python3 -c 'import ast,sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]; print(\"PARSE OK\")' src/a.py src/b.py src/c.py"

TASKS = {
    # No tools: startup plus one model turn.
    "hello": {"steps": [], "answer": "Hello from the bench.", "check": check_unchanged},
    "read": {
        "steps": [
            read_step("README.md", "Version: 1.4.2"),
            step("(cdr (assq 'total-lines (fs-read \"data/numbers.txt\")))",
                 "(length (filter |(not (empty? $)) (string/split \"\\n\" (fs-read \"data/numbers.txt\"))))",
                 "100"),
        ],
        "answer": "Widget 1.4.2; data/numbers.txt has 100 lines.",
        "check": check_unchanged,
    },
    "grep": {
        "steps": [
            with_expect(grep_count_step("TODO", "src", "*.py", "TODOS"), "TODOS=4"),
            with_expect(find_count_step("src", "*.py", "PYFILES"), "PYFILES=3"),
            grep_lines_step("def ", "src", "helper_14"),
        ],
        "answer": "4 TODOs across 3 Python files.",
        "check": check_unchanged,
    },
    "bash": {
        "steps": [
            bash_step("echo FILES=$(ls src | wc -l)", "FILES=4"),
            bash_step("seq 1 2000 | awk '{s+=$1} END {print \"SUM=\" s}'", "SUM=2001000"),
            bash_step("sh check.sh", "CHECK FAIL"),
        ],
        "answer": "4 files; the sum is 2001000; the check fails before the fix.",
        "check": check_unchanged,
    },
    "edit": {
        "steps": [
            read_step("src/config.txt", "max_retries = 3"),
            edit_step("src/config.txt", "max_retries = 3", "max_retries = 5"),
            bash_step("sh check.sh", "CHECK OK"),
        ],
        "answer": "max_retries is now 5 and the check passes.",
        "check": check_edit,
    },
    "multi": {
        "steps": [
            grep_lines_step("TODO", "src", "a.py"),
            read_step("src/a.py", "def parse"),
            edit_step("src/a.py", "# TODO: handle empty input", "# handled: empty input"),
            write_step("NOTES.md", "Resolved 1 TODO in src/a.py\n"),
            bash_step(PYCHECK, "PARSE OK"),
            with_expect(grep_count_step("TODO", "src", "*.py", "TODOS"), "TODOS=3"),
            edit_step("src/config.txt", "max_retries = 3", "max_retries = 5"),
            bash_step("sh check.sh", "CHECK OK"),
        ],
        "answer": "Resolved one TODO, recorded it in NOTES.md, raised max_retries; checks pass.",
        "check": check_multi,
    },
}

TASK_ORDER = ["hello", "read", "grep", "bash", "edit", "multi"]
