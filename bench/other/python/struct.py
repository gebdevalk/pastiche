class P:
    __slots__=('x','y')
    def __init__(s,x,y): s.x=x; s.y=y
def w(n):
    a=0
    for i in range(n):
        p=P(i,2); a+=p.x+p.y
    return a
print(w(2000000))
