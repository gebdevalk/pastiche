def work():
    t=0.0
    for _ in range(100):
        t+=sum(y*y for y in (x*0.5 for x in range(100000)))
    return t
print(work())
