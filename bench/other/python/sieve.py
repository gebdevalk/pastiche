def work(n):
    b=bytearray(n); c=0
    for i in range(2,n):
        if b[i]==0:
            c+=1
            for j in range(i*i,n,i): b[j]=1
    return c
print(work(5000000))
