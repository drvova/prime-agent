"""Greedy text wrapping."""


def wrap(text, width):
    """Wrap text into lines of at most width characters; returns a list of lines.

    - Words are separated by any whitespace; lines are filled greedily, words joined by one
      space, with no leading or trailing spaces.
    - A word longer than width is split into chunks of width characters (the last chunk may
      be shorter and may be followed by more words on its line).
    - Paragraphs (separated by one or more blank lines, i.e. lines containing only whitespace)
      are wrapped separately and separated by exactly one empty line in the output.
    - Empty or whitespace-only text gives [].
    - width < 1 raises ValueError.
    """
    raise NotImplementedError
