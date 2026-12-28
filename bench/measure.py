#!/usr/bin/env python3
"""Measure the twelve benchmarks: pastiche, to-zig and any of the other languages.

    python3 -I bench/measure.py                     pastiche and to-zig, cold and warmed up
    python3 -I bench/measure.py --langs c,gforth    these too
    python3 -I bench/measure.py --langs all
    python3 -I bench/measure.py --only fib,text --runs 3 --cold

Everything is built in a temporary folder. Times are milliseconds: "cold" is one whole run of
the program, the best of --runs; "warm" is the program's work inside a running process. A
language that is not installed, or has no such program, shows "-".
"""
import argparse, glob, os, re, shutil, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OTHER = os.path.join(HERE, 'other')
NAMES = dict(fib='Recursive fib', loop='Integer loop', float='Decimal loop', ratio='Ratios',
             collatz='Collatz', mandel='Mandelbrot', array='Array: map, filter, sum',
             chain='Decimal vector chain', sieve='Sieve with a buffer', struct='Structs',
             map='Maps', text='Text')
LANGS = ['pastiche', 'to-zig', 'gforth', 'c', 'zig', 'java', 'clojure', 'luajit', 'lua', 'node', 'python']
IN_C_JAVA = ('fib', 'collatz', 'mandel', 'sieve', 'chain', 'loop', 'array')  # the others are in B.java
SCRIPTS = dict(python=(['python3', '-I'], 'python', 'py'), luajit=(['luajit'], 'lua', 'lua'),
               lua=(['lua'], 'lua', 'lua'), node=(['node'], 'node', 'js'))


def run(cmd, timeout=300, env=None):
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
    if r.returncode:
        raise RuntimeError(f'{" ".join(cmd)[:200]}\n{(r.stdout + r.stderr)[:400]}')
    return r.stdout


def best(cmd, runs):
    """(milliseconds, the answer) of the fastest run."""
    fastest, out = 1e18, ''
    for _ in range(runs):
        t = time.perf_counter()
        out = run(cmd)
        d = time.perf_counter() - t
        fastest = min(fastest, d * 1000)
        if d > 3:
            break
    return fastest, out.split()[-1]


def timed_inside(cmd, scale=1.0):
    """The best of the times a program printed after BEST."""
    found = re.findall(r'^BEST\s+(\S+)', run(cmd, 600), re.M)
    return float(found[-1]) * scale


def clojure_path():
    base = os.path.expanduser('~/.m2/repository/org/clojure')
    jars = []
    for name in ('clojure', 'spec.alpha', 'core.specs.alpha'):
        found = [j for j in glob.glob(f'{base}/{name}/*/*.jar') if 'sources' not in j]
        if not found:
            return None
        jars.append(max(found, key=lambda p: [int(n) if n.isdigit() else 0 for n in re.split(r'\D+', p)]))
    return ':'.join(jars)


def forms(source):
    """The top-level forms of a Clojure file."""
    out, depth, start, string, i = [], 0, 0, False, 0
    while i < len(source):
        c = source[i]
        if string:
            if c == '\\':
                i += 1
            elif c == '"':
                string = False
        elif c == '"':
            string = True
        elif c == '(':
            if depth == 0:
                start = i
            depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0:
                out.append(source[start:i + 1])
        i += 1
    return out


def clojure_warm(k, tmp):
    f = forms(open(f'{OTHER}/clojure/{k}.clj').read())
    top = [x for x in f if x.startswith(('(defn', '(defrecord'))]
    body = [x for x in f if x not in top]
    path = f'{tmp}/{k}.clj'
    with open(path, 'w') as out:
        out.write('\n'.join(top) + '\n(defn body [] ' + '\n'.join(body) + ''')
(loop [best 1.0e18 spent 0.0 runs 0]
  (if (and (< runs 20) (or (< runs 3) (< spent 25000.0)))
    (let [t (System/nanoTime)]
      (binding [*out* (java.io.StringWriter.)] (body))
      (let [d (/ (- (System/nanoTime) t) 1.0e6)]
        (recur (min best d) (+ spent d) (inc runs))))
    (println "BEST" best)))
''')
    return path


def pastiche_warm(tmp, pst, k, which):
    """The work of a program, run again and again by `time` in one process."""
    src = f'{HERE}/{k}.pstc' if which == 'pastiche' else f'{HERE}/to-zig/{k}.pstc'
    lines = [l for l in open(src).read().rstrip().split('\n') if not l.startswith('\\')]
    path = f'{tmp}/warm-{which}-{k}.pstc'
    if k == 'loop' and which == 'pastiche':
        # a top-level loop on a box, which only runs as machine code there
        def whole(n):
            with open(path, 'w') as f:
                f.write(lines[0] + '\n' + '\n'.join(['0 acc !\n' + lines[1]] * n) + '\n' + lines[2] + '\n')
            return best([pst, path], 7)[0]
        return (whole(21) - whole(1)) / 20
    defs, call = (lines[:-2], ' '.join(lines[-2:])) if k == 'array' else (lines[:-1], lines[-1])
    n = 12 if (which, k) == ('pastiche', 'collatz') else 20
    with open(path, 'w') as f:
        f.write('\n'.join(defs) + f'\n: bench {call} ;\n' + "'bench time\n" * n)
    return min(float(x) for x in re.findall(r'([0-9.]+) ms', run([pst, path], 600)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--langs', default='pastiche,to-zig')
    ap.add_argument('--only', default=','.join(NAMES))
    ap.add_argument('--runs', type=int, default=7)
    ap.add_argument('--cold', action='store_true', help='cold times only')
    ap.add_argument('--warm', action='store_true', help='warmed-up times only')
    a = ap.parse_args()
    langs = LANGS if a.langs == 'all' else a.langs.split(',')
    keys = a.only.split(',')
    unknown = [x for x in langs if x not in LANGS] + [x for x in keys if x not in NAMES]
    if unknown:
        sys.exit(f'unknown: {", ".join(unknown)}')
    modes = ['cold'] if a.cold else ['warm'] if a.warm else ['cold', 'warm']

    with tempfile.TemporaryDirectory() as tmp:
        os.environ['XDG_CACHE_HOME'] = f'{tmp}/cache'
        pst = f'{tmp}/out/bin/pastiche'
        if 'pastiche' in langs or 'to-zig' in langs:
            run(['zig', 'build', '--build-file', f'{ROOT}/build.zig', '-Doptimize=ReleaseFast',
                 '--prefix', f'{tmp}/out'], 600)
        needs = dict(c='gcc', zig='zig', java='javac', clojure='java', gforth='gforth-fast')
        for x in list(langs):
            tool = needs.get(x, SCRIPTS[x][0][0] if x in SCRIPTS else None)
            if (tool and not shutil.which(tool)) or (x == 'clojure' and not clojure_path()):
                print(f'{x}: not installed', file=sys.stderr)
                langs.remove(x)
        if 'c' in langs:
            run(['gcc', '-O3', '-march=native', '-o', f'{tmp}/bc', f'{OTHER}/c/b.c'])
        if 'zig' in langs:
            for name in ('b', 'bw'):
                run(['zig', 'build-exe', '-O', 'ReleaseFast', '-lc', f'{OTHER}/zig/{name}.zig',
                     f'-femit-bin={tmp}/{name}', '--cache-dir', f'{tmp}/zig-cache'], 600)
        if 'java' in langs:
            run(['javac', '-d', f'{tmp}/java'] + glob.glob(f'{OTHER}/java/*.java'))

        def command(lang, k, warm):
            """The command line, or None if there is no such program."""
            if lang in ('pastiche', 'to-zig'):
                return [pst, f'{HERE}/{k}.pstc' if lang == 'pastiche' else f'{HERE}/to-zig/{k}.pstc']
            if lang == 'c':
                return [f'{tmp}/bc', k] + (['warm'] if warm else [])
            if lang == 'zig':
                return [f'{tmp}/bw' if warm else f'{tmp}/b', k]
            if lang == 'java':
                cls = 'C' if k in IN_C_JAVA else 'B'
                return ['java', '-cp', f'{tmp}/java'] + (['W', cls, k] if warm else [cls, k])
            if lang == 'clojure':
                f = clojure_warm(k, tmp) if warm else f'{OTHER}/clojure/{k}.clj'
                return ['java', '-cp', clojure_path(), 'clojure.main', f]
            if lang == 'gforth':
                f = f'{OTHER}/gforth/{k}.fs'
                more = [f'{OTHER}/gforth/warm.fs', '-e', '17 set-precision warm bye'] if warm else ['-e', '17 set-precision run bye']
                return ['gforth-fast', f] + more
            cmd, folder, ext = SCRIPTS[lang]
            f = f'{OTHER}/{folder}/{k}.{ext}'
            if not os.path.exists(f):
                return None
            return cmd + ([f'{OTHER}/{folder}/warm.{ext}', f] if warm else [f])

        for mode in modes:
            print(f'\n{"Cold" if mode == "cold" else "Warmed up"}\n')
            print('  %-23s' % 'benchmark' + ' '.join('%8s' % x for x in langs))
            for k in keys:
                cells, answers = [], {}
                for lang in langs:
                    warm = mode == 'warm'
                    if warm and lang in ('pastiche', 'to-zig'):
                        if lang == 'to-zig':
                            run(command(lang, k, False))  # build its library first
                        t = pastiche_warm(tmp, pst, k, lang)
                    else:
                        cmd = command(lang, k, warm)
                        if cmd is None:
                            cells.append('-')
                            continue
                        if warm:
                            t = timed_inside(cmd, 0.001 if lang == 'gforth' else 1.0)
                        else:
                            if lang == 'to-zig':
                                run(cmd)
                            t, answers[lang] = best(cmd, min(a.runs, 5) if lang == 'clojure' else a.runs)
                    cells.append('%.1f' % t if warm and t < 9.95 else str(round(t)))
                print('  %-23s' % NAMES[k] + ' '.join('%8s' % c for c in cells), flush=True)
                # decimals are written in different ways
                seen = {re.sub(r'\.0*$', '', v) for v in answers.values()}
                if len({s if '/' in s else round(float(s), 6) for s in seen}) > 1:
                    print(f'  ANSWERS DIFFER: {answers}')


if __name__ == '__main__':
    main()
