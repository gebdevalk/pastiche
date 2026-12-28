def w(n):
    a=0
    for i in range(n): a+=len("item "+str(i)+" x")
    return a
print(w(500000))
