def w(n):
    m={}
    for i in range(n): m[i%1000]=i
    a=0
    for i in range(n): a+=m[i%1000]
    return a
print(w(500000))
