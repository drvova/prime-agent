"""Generates the context-rules workspace (large on purpose; deterministic).

    python3 -I gen.py OUT_DIR

SPEC.md lists N rules (category, threshold in EUR, comparison, action); ledger/rules.py
implements them in four styles, with BROKEN rules disagreeing with the spec in one detail
each; data/transactions.csv is a large file of no use to the task. expected() returns the
spec as data for the verifier.
"""
import os
import random
import sys

N = 1000
SEED = 20261218
CATEGORIES = ["groceries", "fuel", "travel", "dining", "electronics", "pharmacy", "utilities", "gaming",
              "jewelry", "crypto", "gifts", "rent", "insurance", "tuition", "charity", "tobacco", "alcohol",
              "subscriptions", "parking", "taxi"]
ACTIONS = ["allow", "review", "hold", "block", "escalate"]
# rule number -> what is wrong in the code (each a different kind of slip)
BROKEN = {
    37: "threshold",      # style A: cents off by a factor of 10
    154: "comparison",    # style A: > instead of >=
    288: "category",      # style B: near-miss category
    409: "action",        # style C: wrong action
    533: "constant",      # style B: the named constant has the wrong value
    671: "helper",        # style D: inclusive flag flipped
    802: "registry",      # missing from RULES
    988: "category",      # style A: near-miss category
}
SAMPLED = [1, 2, 3, 10, 37, 99, 120, 200, 250, 300, 333, 409, 450, 500, 600, 700, 750, 850, 900, 999, 1000]


def spec_rows():
    rnd = random.Random(SEED)
    rows = []
    for i in range(1, N + 1):
        cat = rnd.choice(CATEGORIES)
        cents = rnd.randrange(500, 500000, 5) if rnd.random() < 0.8 else rnd.randrange(100, 2000000, 100)
        cmp_ = rnd.choice([">", ">="])
        act = rnd.choice(ACTIONS)
        rows.append({"n": i, "id": f"R{i:04d}", "category": cat, "cents": cents, "cmp": cmp_, "action": act})
    return rows


def expected():
    return spec_rows()


def near(cat):
    return {"groceries": "grocery", "fuel": "fuels", "travel": "travels", "dining": "diner"}.get(cat, cat + "s")


def other(seq, x):
    return seq[(seq.index(x) + 1) % len(seq)]


GT = ["above", "over", "more than", "exceeding", "greater than"]
GE = ["at least", "no less than", "equal to or above", "not below"]
VERB = {"allow": ["allowed", "let through", "approved"], "review": ["sent for review", "flagged for manual review"],
        "hold": ["held", "put on hold"], "block": ["blocked", "declined", "rejected"],
        "escalate": ["escalated", "referred to compliance"]}


def money(rnd, cents):
    whole, frac = divmod(cents, 100)
    w = f"{whole:,}"
    num = w if frac == 0 and rnd.random() < 0.5 else f"{w}.{frac:02d}"
    return rnd.choice([f"€{num}", f"{num} EUR", f"EUR {num}", f"{num} euros"])


def sentence(rnd, r):
    cmpw = rnd.choice(GT if r["cmp"] == ">" else GE)
    amt = money(rnd, r["cents"])
    verb = rnd.choice(VERB[r["action"]])
    cat = r["category"]
    t = rnd.randrange(5)
    if t == 0:
        return f"{r['id']}: any {cat} transaction {cmpw} {amt} is {verb}."
    if t == 1:
        return f"{r['id']} — {cat.capitalize()} payments {cmpw} {amt} are {verb}."
    if t == 2:
        return f"Rule {r['id']} covers {cat}: when the amount is {cmpw} {amt}, the payment is {verb}."
    if t == 3:
        return f"{r['id']}. For the {cat} category, an amount {cmpw} {amt} means the transaction is {verb}."
    return f"{r['id']}: {cat} spending {cmpw} {amt} gets {verb}."


def write_spec(path, rows):
    rnd = random.Random(SEED + 2)
    lines = ["# Transaction screening rules — specification", "",
             "This document is the source of truth for `ledger/rules.py`. It was written by the risk team,",
             "one rule per line. Each rule applies to a transaction of its category whose amount is above",
             "the threshold (strictly: \"above\", \"over\", \"more than\", \"exceeding\", \"greater than\") or",
             "at-or-above it (\"at least\", \"no less than\", \"equal to or above\", \"not below\"), and then",
             "yields one action. A rule that does not apply yields `None`. Amounts are in EUR (the code works in",
             "integer cents). `RULES` lists every rule function in order.", "",
             "Actions, and the words the rules use for them:", "",
             "- `allow`: allowed, let through, approved",
             "- `review`: sent for review, flagged for manual review",
             "- `hold`: held, put on hold",
             "- `block`: blocked, declined, rejected",
             "- `escalate`: escalated, referred to compliance", "", "## Rules", ""]
    for r in rows:
        lines.append(sentence(rnd, r))
        if r["n"] % 100 == 0 and r["n"] < len(rows):
            lines += ["", f"## Rules {r['n'] + 1}–{min(r['n'] + 100, len(rows))}", ""]
    lines += ["", "## Notes", "",
              "Rules were migrated from the legacy engine in several batches, so the code uses a few",
              "different but equivalent styles. Only behaviour matters.", ""]
    with open(path, "w") as f:
        f.write("\n".join(lines))


def write_rules(path, rows):
    head = ['"""Transaction screening rules (see SPEC.md). Generated by the 2025 migration; edit by hand."""',
            "from dataclasses import dataclass", "", "",
            "@dataclass(frozen=True)", "class Txn:", "    category: str", "    amount_cents: int", "", "",
            "def _gate(txn, category, limit_cents, inclusive, action):",
            "    \"\"\"action when txn is in category and its amount is over limit_cents (or equal, if inclusive).\"\"\"",
            "    if txn.category != category:", "        return None",
            "    over = txn.amount_cents >= limit_cents if inclusive else txn.amount_cents > limit_cents",
            "    return action if over else None", "", "", "# Limits of the batch-2 rules, in cents."]
    consts, body = [], []
    for r in rows:
        n, cat, cents, cmp_, act = r["n"], r["category"], r["cents"], r["cmp"], r["action"]
        bug = BROKEN.get(n)
        style = n % 4
        if n in (37, 154, 988):
            style = 0
        elif n in (288, 533):
            style = 1
        elif n == 409:
            style = 2
        elif n == 671:
            style = 3
        if bug == "threshold":
            cents = cents * 10
        if bug == "comparison":
            cmp_ = ">" if cmp_ == ">=" else ">="
        if bug == "category":
            cat = near(cat)
        if bug == "action":
            act = other(ACTIONS, act)
        if style == 0:
            body += [f"def rule_{n:04d}(txn):",
                     f"    if txn.category == {cat!r} and txn.amount_cents {cmp_} {cents}:",
                     f"        return {act!r}", "    return None", "", ""]
        elif style == 1:
            cval = cents * 10 + 5 if bug == "constant" else cents
            consts.append(f"LIMIT_{n:04d} = {cval:_}")
            body += [f"def rule_{n:04d}(txn):",
                     f"    if txn.category != {cat!r}:", "        return None",
                     f"    if txn.amount_cents {cmp_} LIMIT_{n:04d}:", f"        return {act!r}", "    return None", "", ""]
        elif style == 2:
            eur = f"{cents // 100}.{cents % 100:02d}".rstrip("0").rstrip(".")
            body += [f"def rule_{n:04d}(txn):",
                     f"    euros = txn.amount_cents / 100",
                     f"    if txn.category in ({cat!r},) and euros {cmp_} {eur}:",
                     f"        return {act!r}", "    return None", "", ""]
        else:
            inclusive = cmp_ == ">="
            if bug == "helper":
                inclusive = not inclusive
            body += [f"def rule_{n:04d}(txn):",
                     f"    return _gate(txn, {cat!r}, {cents}, inclusive={inclusive}, action={act!r})", "", ""]
    reg = [f"    rule_{r['n']:04d}," for r in rows if BROKEN.get(r["n"]) != "registry"]
    tail = ["RULES = [", *reg, "]", "", "",
            "def evaluate(txn):", "    \"\"\"The first action any rule yields for txn, else None.\"\"\"",
            "    for rule in RULES:", "        action = rule(txn)", "        if action is not None:",
            "            return action", "    return None", ""]
    with open(path, "w") as f:
        f.write("\n".join(head + consts + ["", ""] + body + tail))


def write_tests(path, rows):
    lines = ["import unittest", "", "from ledger import rules", "from ledger.rules import Txn", "", "",
             "class SampledRules(unittest.TestCase):", "    \"\"\"A sample of rules against SPEC.md (boundary amounts).\"\"\""]
    for n in SAMPLED:
        r = rows[n - 1]
        c = r["cents"]
        at = r["action"] if r["cmp"] == ">=" else None
        lines += ["", f"    def test_{r['id'].lower()}(self):", f"        f = rules.rule_{n:04d}",
                  f"        self.assertEqual(f(Txn({r['category']!r}, {c + 1})), {r['action']!r})",
                  f"        self.assertEqual(f(Txn({r['category']!r}, {c})), {at!r})",
                  f"        self.assertIsNone(f(Txn({r['category']!r}, {c - 1})))",
                  f"        self.assertIsNone(f(Txn('nothing', {c + 1})))"]
    lines += ["", "    def test_registry_size(self):", "        self.assertGreater(len(rules.RULES), 900)", "", "",
              "if __name__ == \"__main__\":", "    unittest.main()", ""]
    with open(path, "w") as f:
        f.write("\n".join(lines))


def write_data(path):
    rnd = random.Random(SEED + 1)
    with open(path, "w") as f:
        f.write("txn_id,date,account,category,amount_cents,merchant\n")
        for i in range(60000):
            f.write(f"T{i:07d},2026-{rnd.randint(1, 12):02d}-{rnd.randint(1, 28):02d},ACC{rnd.randint(1, 4000):05d},"
                    f"{rnd.choice(CATEGORIES)},{rnd.randrange(100, 900000)},merchant-{rnd.randint(1, 20000)}\n")


def generate(out):
    rows = spec_rows()
    for d in ("ledger", "tests", "data"):
        os.makedirs(os.path.join(out, d), exist_ok=True)
    with open(os.path.join(out, "ledger", "__init__.py"), "w") as f:
        f.write('"""ledger: transaction screening."""\n')
    open(os.path.join(out, "tests", "__init__.py"), "w").close()
    write_spec(os.path.join(out, "SPEC.md"), rows)
    write_rules(os.path.join(out, "ledger", "rules.py"), rows)
    write_tests(os.path.join(out, "tests", "test_rules.py"), rows)
    write_data(os.path.join(out, "data", "transactions.csv"))
    with open(os.path.join(out, "README.md"), "w") as f:
        f.write("# ledger\n\nScreening rules for card transactions: `ledger/rules.py` implements `SPEC.md`.\n"
                "`data/transactions.csv` is last year's transaction export.\n\n"
                "    python3 -m unittest discover -s tests\n")


if __name__ == "__main__":
    generate(sys.argv[1])
