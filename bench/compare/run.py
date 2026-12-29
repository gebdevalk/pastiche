#!/usr/bin/env python3
"""Time Pastiche (interpreted, JIT, to-zig) against Fortran.

    python3 bench/compare/run.py

Needs zig and gfortran. Builds in a temporary folder, so zig-out is left alone.
Times are whole programs, best of 3 (interpreted: one run). The first to-zig run,
which builds the Zig, is not counted."""
import os, subprocess, tempfile, time
from pathlib import Path

here = Path(__file__).resolve().parent
root = here.parent.parent
tmp = Path(tempfile.mkdtemp())
zig = os.environ.get("PASTICHE_ZIG", "zig")
subprocess.run([zig, "build", "-Doptimize=ReleaseFast", "-p", str(tmp)], cwd=root, check=True)
exe = str(tmp / "bin" / "pastiche")

# fib is kept from being optimised away: without these flags most calls are skipped
cases = [("fib", ["fib"], "40", ["-fno-inline", "-fno-ipa-pure-const"]),
         ("loop", ["work"], "100000000", []),
         ("arrays", ["work", "many"], "100000", [])]


def best(cmd, runs, env=None):
    times = []
    for _ in range(runs):
        t = time.time()
        p = subprocess.run(cmd, capture_output=True, text=True, env={**os.environ, **(env or {})})
        times.append(time.time() - t)
        if p.returncode:
            raise SystemExit(f"{cmd}: {p.stderr}")
    return min(times), p.stdout.strip()


print(f"{'':8}{'interp':>9}{'jit':>9}{'to-zig':>9}{'fortran':>9}   (seconds)")
for name, words, arg, flags in cases:
    src = here / f"{name}.pstc"
    lines = src.read_text().splitlines()
    zsrc = tmp / f"{name}-zig.pstc"
    zsrc.write_text("\n".join(lines[:-1] + [f"to-zig: {w}" for w in words] + lines[-1:]) + "\n")
    f90 = str(tmp / name)
    subprocess.run(["gfortran", "-O3", "-march=native", *flags, str(here / f"{name}.f90"), "-o", f90], check=True)
    best([exe, str(zsrc)], 1)
    results = [best([exe, str(src)], 1, {"PASTICHE_JIT": "0"}), best([exe, str(src)], 3),
               best([exe, str(zsrc)], 3), best([f90, arg], 3)]
    if len({out for _, out in results}) != 1:
        raise SystemExit(f"{name}: results differ: {[out for _, out in results]}")
    print(f"{name:8}" + "".join(f"{t:9.3f}" for t, _ in results), flush=True)
