import sys,time,io,contextlib
code=compile(open(sys.argv[1]).read(),sys.argv[1],'exec')
best=1e18;spent=0;runs=0
while runs<20 and (runs<3 or spent<25):
    out=io.StringIO()
    with contextlib.redirect_stdout(out):
        t=time.perf_counter(); exec(code,{'__name__':'__main__'}); d=time.perf_counter()-t
    best=min(best,d);spent+=d;runs+=1
print('BEST',best*1000,out.getvalue().split()[0])
