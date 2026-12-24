#!/usr/bin/env python3
"""Write docs/words.md from what `help` says about every word. Run after `zig build`:
python3 -I docs/gen-words.py"""
import os, subprocess, tempfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
exe = os.path.join(root, "zig-out", "bin", "pastiche")


def run(source):
    with tempfile.NamedTemporaryFile("w", suffix=".pstc") as f:
        f.write(source)
        f.flush()
        return subprocess.run([exe, f.name], capture_output=True, text=True, check=True).stdout


everyday = run("words").split()
with_math = run("use: math words").split()
out = ["# Words", "", "Written by `docs/gen-words.py` from what `help` says."]
for title, names in (("Words", everyday), ("`math`", sorted(set(with_math) - set(everyday)))):
    out += ["", f"## {title}", "", "| Word | Takes and leaves | |", "|---|---|---|"]
    use = "use: math " if title == "`math`" else ""
    for name in names:
        lines = run(f"{use}help {name}").splitlines()
        head, rest = lines[0], " ".join(l.strip() for l in lines[1:])
        effect = head.split("  ", 1)[1] if "  " in head else ""
        cell = lambda s: s.replace("|", "\\|")
        out.append(f"| `{cell(name)}` | {f'`{cell(effect)}`' if effect else ''} | {cell(rest)} |")
with open(os.path.join(root, "docs", "words.md"), "w") as f:
    f.write("\n".join(out) + "\n")
print(f"{len(with_math)} words")
