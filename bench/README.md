# Benchmarks

The figures are in [perf.txt](../perf.txt).

| | |
|---|---|
| `*.pstc` | the twelve benchmarks in Pastiche |
| `to-zig/` | the same, with the word translated by `to-zig:` |
| `other/` | the same work in C, Zig, Java, Clojure, Gforth, Python, Lua (and LuaJIT) and Node |
| `more/` | unions and vectors kept as values, the figures under table 1 |
| `measure.py` | tables 1 and 2: `python3 -I bench/measure.py --langs all` |
| `tiers.py` | table 3, interpreter, compiler and to-zig: run it after `zig build` |
| `run.sh` | a quick look: each Pastiche program's time and answer |

`--langs all` takes several minutes, most of it Python, Lua and Clojure warming up. Measure on
a machine that is otherwise idle.
