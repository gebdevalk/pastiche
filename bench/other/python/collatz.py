def steps(n):
    c=0
    while n!=1:
        n = n//2 if n%2==0 else n*3+1
        c+=1
    return c
def work(l):
    b=0
    for i in range(1,l): b=max(b,steps(i))
    return b
print(work(1000000))
