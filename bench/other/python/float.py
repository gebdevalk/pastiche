def w(n):
    a=0.0
    for i in range(n): a=(a+1.5)*0.999
    return a
print(w(3000000))
