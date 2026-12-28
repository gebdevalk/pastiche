def it(cr,ci):
    x=y=0.0; n=0
    while n<100 and x*x+y*y<4.0:
        t=x*x-y*y+cr; y=2.0*x*y+ci; x=t; n+=1
    return n
def work(s):
    t=0
    for j in range(s):
        for i in range(s): t+=it(i*2.5/s-2.0, j*2.5/s-1.25)
    return t
print(work(300))
