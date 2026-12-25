#!/usr/bin/env python3
"""Run the examples of docs/tutorial.md and docs/threads.md and compare what they print with the ```text block
under each. `--write` puts the real output there instead. Run after `zig build`:
python3 -I docs/check-tutorial.py

Each ```forth block is run after the earlier ones of its chapter. A block that is refused
shows the message, without the file name."""
import os, re, subprocess, sys, tempfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
exe = os.path.join(root, "zig-out", "bin", "pastiche")
pages = [os.path.join(root, "docs", p) for p in ("tutorial.md", "threads.md")]


def run(source):
    with tempfile.NamedTemporaryFile("w", suffix=".pstc") as f:
        f.write(source)
        f.flush()
        r = subprocess.run([exe, f.name], capture_output=True, text=True, input="", timeout=30)
        out = re.sub(re.escape(f.name) + r":\d+:\d+: ", "", r.stdout)
        # traces name the file and line; the pages show neither
        return re.sub(r" \(" + re.escape(f.name) + r":\d+\)", "", out), r.returncode


def tidy(s):
    return "\n".join(line.rstrip() for line in s.strip("\n").split("\n"))


write = "--write" in sys.argv
wrong, count = 0, 0
block = re.compile(r"```forth\n(.*?)```\n(\n```text\n(.*?)```\n)?", re.S)
for path in pages:
    chapters = re.split(r"(?m)^(?=## )", open(path).read())
    for n, chapter in enumerate(chapters):
        before = ""

        def check(m):
            global before, wrong, count
            code = m.group(1)
            count += 1
            old, _ = run(before)
            new, status = run(before + code)
            assert new.startswith(old), (code, old, new)
            out = tidy(new[len(old):])
            # a block that stops the program is not part of what follows
            if status == 0:
                before += code
            shown = tidy(m.group(3) or "")
            if out != shown and not write:
                wrong += 1
                print(f"--- {code}shown:\n{shown}\nprinted:\n{out}\n")
            result = f"```forth\n{code}```\n"
            return result + (f"\n```text\n{out}\n```\n" if out else "") if write else m.group(0)

        chapters[n] = block.sub(check, chapter)
    if write:
        open(path, "w").write("".join(chapters))
print(f"{count} examples, {wrong} wrong")
sys.exit(1 if wrong else 0)
