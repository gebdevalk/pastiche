"""Table 3 of perf.txt: interpreter, compiler and to-zig. Run `zig build` first."""
import subprocess,time,os,shutil
P=os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),'zig-out/bin/pastiche')
env=dict(os.environ); import tempfile; tmp=tempfile.TemporaryDirectory(); env['XDG_CACHE_HOME']=tmp.name; os.chdir(tmp.name)
B={
 'loop':  (': sq ( num -- num )  dup * ;\n: w ( num -- num )  n =>  0 to s  0 n for i => s i sq + 1000003 mod to s end s ;\n','3000000 w . cr\n'),
 'fib':   (': w ( num -- num )  n => n 2 < if n | n 1- w n 2 - w + end ;\n','28 w . cr\n'),
 'float': (': w ( num -- f64 )  n =>  0.0 to s  0 n for i => s 0.5 + 1.0000001 * to s end s ;\n','3000000 w . cr\n'),
 'map':   (': w ( {str num} num -- num )  n => to m  0 to s  0 n for i => s m "a" get + m "b" 0 at-or + to s end s ;\n','{ "a" 3 "b" 4 } 1000000 w . cr\n'),
 'assoc': (': w ( num -- num )  n =>  { "x" 0 } to m  0 n for i => m "x" m "x" get 1+ assoc to m end m "x" get ;\n','300000 w . cr\n'),
 'str':   (': w ( num -- num )  n =>  0 to s  0 n for i => s "note-" i >str concat upper length + to s end s ;\n','300000 w . cr\n'),
}
def run(src,jit,reps):
    open('b.pstc','w').write(src); best=9e9; out=''
    for _ in range(reps):
        t=time.perf_counter(); r=subprocess.run([P,'b.pstc'],capture_output=True,text=True,env={**env,'PASTICHE_JIT':jit}); best=min(best,time.perf_counter()-t); out=r.stdout.strip()+r.stderr.strip()
    return best,out
print(f'{"":6} {"interp":>8} {"compiler":>9} {"zig":>8} {"build":>7}')
for k,(defs,call) in B.items():
    i=run(defs+call,'0',3); c=run(defs+call,'1',5)
    z=defs+'to-zig: w\n'+call
    first=run(z,'1',1); g=run(z,'1',5)
    ms=lambda x:f'{x*1000:.0f}'
    same = i[1]==c[1]==g[1]
    print(f'{k:6} {ms(i[0]):>8} {ms(c[0]):>9} {ms(g[0]):>8} {ms(first[0]-g[0]):>7}', '' if same else f'DIFFER {i[1][:60]} | {c[1][:60]} | {g[1][:200]}')
