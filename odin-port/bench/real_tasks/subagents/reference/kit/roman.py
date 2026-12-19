VALS = [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"), (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
        (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]


def to_roman(n):
    if isinstance(n, bool) or not isinstance(n, int):
        raise TypeError("int required")
    if not 1 <= n <= 3999:
        raise ValueError("out of range")
    out = []
    for v, s in VALS:
        while n >= v:
            out.append(s)
            n -= v
    return "".join(out)


TABLE = {to_roman(i): i for i in range(1, 4000)}


def from_roman(s):
    if not isinstance(s, str):
        raise TypeError("str required")
    if s not in TABLE:
        raise ValueError(f"not a canonical numeral: {s!r}")
    return TABLE[s]
