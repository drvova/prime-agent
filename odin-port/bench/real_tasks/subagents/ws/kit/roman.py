"""Roman numerals."""


def to_roman(n):
    """The canonical (subtractive) Roman numeral for n, 1 <= n <= 3999, e.g. 1994 -> "MCMXCIV".

    Raises ValueError for n outside 1..3999 and TypeError for a non-int (bool included).
    """
    raise NotImplementedError


def from_roman(s):
    """The integer value of a canonical Roman numeral (uppercase only).

    Only canonical numerals are accepted: exactly the strings to_roman produces. Anything else
    ("IIII", "VX", "IC", "MMMM", "", "mcm", " X") raises ValueError; a non-str raises TypeError.
    """
    raise NotImplementedError
