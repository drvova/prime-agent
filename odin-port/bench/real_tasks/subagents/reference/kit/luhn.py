def digits_of(number):
    if not isinstance(number, str):
        raise ValueError("str required")
    out = []
    for c in number:
        if c in " -":
            continue
        if c not in "0123456789":
            raise ValueError(f"bad character {c!r}")
        out.append(int(c))
    if not out:
        raise ValueError("no digits")
    return out


def _sum(ds):
    total = 0
    for i, d in enumerate(reversed(ds)):
        if i % 2 == 1:
            d *= 2
            if d > 9:
                d -= 9
        total += d
    return total


def is_valid(number):
    ds = digits_of(number)
    return len(ds) >= 2 and _sum(ds) % 10 == 0


def check_digit(partial):
    ds = digits_of(partial)
    return (10 - _sum(ds + [0]) % 10) % 10


def generate(prefix, length):
    if not prefix.isdigit() and prefix != "":
        raise ValueError("digits only")
    if length <= len(prefix):
        raise ValueError("too short")
    body = prefix + "0" * (length - 1 - len(prefix))
    return body + str(check_digit(body)) if body else str(check_digit("0"))
