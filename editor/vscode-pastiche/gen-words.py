#!/usr/bin/env python3
"""Regenerate the built-in word list of syntaxes/pastiche.tmLanguage.json from the interpreter.

    python3 editor/vscode-pastiche/gen-words.py [path/to/pastiche]     (default zig-out/bin/pastiche)

It asks the interpreter for `words` (the kernel, then with `use: math`) and writes one
pattern, "builtin-words", into the grammar: every word that the grammar does not colour
as control flow or a definition. Run it again after words are added.
"""
import json, re, subprocess, sys, os

here = os.path.dirname(os.path.abspath(__file__))
exe = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "..", "..", "zig-out", "bin", "pastiche")
grammar = os.path.join(here, "syntaxes", "pastiche.tmLanguage.json")

def words(prelude):
    out = subprocess.run([exe], input=prelude + "words\n", capture_output=True, text=True).stdout
    out = re.sub(r"pstc<\d+> ", "", out).replace("ok", "")
    return set(out.split())

names = words("") | words("use: math\n")
g = json.load(open(grammar))
skip = set()
repo = g["repository"]
for rule in repo.values():
    m = rule.get("match", "")
    if rule.get("name", "").startswith(("keyword.control.pastiche", "storage.modifier.pastiche")):
        skip |= set(re.findall(r"[^|()?:]+", m.split("(?:", 1)[-1].split(")")[0])) if "(?:" in m else set()
names -= skip | {":", "::", "to", ";", "\\", "(", ")", "'(", "{", "}", "[", "]"}
alt = "|".join(re.escape(n) for n in sorted(names, key=lambda n: (-len(n), n)))
repo["builtin-words"] = {
    "name": "support.function.builtin.pastiche",
    "match": "(?<=^|\\s)(?:" + alt + ")(?=\\s|$)",
}
if {"include": "#builtin-words"} not in g["patterns"]:
    g["patterns"].append({"include": "#builtin-words"})
json.dump(g, open(grammar, "w"), indent=2)
open(grammar, "a").write("\n")
print(len(names), "words")
