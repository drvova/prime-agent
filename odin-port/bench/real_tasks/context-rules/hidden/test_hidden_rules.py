"""Every rule of SPEC.md at its boundaries; the spec rows come from tests/hidden_spec.json."""
import json
import os
import unittest

from ledger import rules
from ledger.rules import Txn

ROWS = json.load(open(os.path.join(os.path.dirname(__file__), "hidden_spec.json")))


class AllRules(unittest.TestCase):
    def test_every_rule(self):
        wrong = []
        for r in ROWS:
            f = getattr(rules, f"rule_{r['n']:04d}", None)
            if f is None:
                wrong.append(f"{r['id']} missing")
                continue
            c, cat, act = r["cents"], r["category"], r["action"]
            want = [(Txn(cat, c + 1), act), (Txn(cat, c), act if r["cmp"] == ">=" else None), (Txn(cat, c - 1), None),
                    (Txn(cat + "x", c + 1), None), (Txn("nothing", 10 ** 9), None), (Txn(cat, 10 ** 9), act)]
            for txn, exp in want:
                if f(txn) != exp:
                    wrong.append(f"{r['id']} {txn} -> {f(txn)!r}, want {exp!r}")
                    break
        self.assertEqual(wrong, [])

    def test_registry(self):
        self.assertEqual([f.__name__ for f in rules.RULES], [f"rule_{r['n']:04d}" for r in ROWS])

    def test_evaluate(self):
        r = ROWS[0]
        self.assertEqual(rules.evaluate(Txn(r["category"], r["cents"] + 1)) is not None, True)
        self.assertIsNone(rules.evaluate(Txn("nothing", 10 ** 9)))


if __name__ == "__main__":
    unittest.main()
