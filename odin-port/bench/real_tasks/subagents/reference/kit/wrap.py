import re


def wrap(text, width):
    if width < 1:
        raise ValueError("width must be >= 1")
    paras = [p for p in re.split(r"\n[ \t\r\f\v]*\n(?:[ \t\r\f\v]*\n)*", text) if p.strip()]
    out = []
    for i, p in enumerate(paras):
        if i:
            out.append("")
        line = ""
        for word in p.split():
            chunks = [word[j:j + width] for j in range(0, len(word), width)]
            for c in chunks:
                if not line:
                    line = c
                elif len(line) + 1 + len(c) <= width:
                    line += " " + c
                else:
                    out.append(line)
                    line = c
        if line:
            out.append(line)
    return out
