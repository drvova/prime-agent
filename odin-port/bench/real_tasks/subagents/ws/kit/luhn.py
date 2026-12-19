"""The Luhn (mod 10) check digit scheme, as used by card numbers."""


def digits_of(number):
    """The digits of number as a list of ints. number is a str of digits that may contain
    spaces and dashes as separators (ignored); any other character, or no digits at all,
    raises ValueError."""
    raise NotImplementedError


def is_valid(number):
    """True when the Luhn checksum of number (separators allowed, see digits_of) is 0 mod 10.
    A number with fewer than 2 digits is never valid. Raises ValueError like digits_of."""
    raise NotImplementedError


def check_digit(partial):
    """The digit (0-9, as an int) that, appended to partial, makes a valid number."""
    raise NotImplementedError


def generate(prefix, length):
    """A valid number (str of digits, no separators) of exactly length digits starting with
    prefix (digits only), padded with zeros before the check digit. ValueError if
    length <= len(prefix)."""
    raise NotImplementedError
