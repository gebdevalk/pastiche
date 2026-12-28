def work(): return sum(filter(lambda x:x%3==0, map(lambda x:x*2, range(100000))))
for _ in range(10): work()
print(work())
