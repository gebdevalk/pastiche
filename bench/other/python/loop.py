def w():
    a=0
    for _ in range(10000000): a=(a+3)*7%1000003
    return a
print(w())
