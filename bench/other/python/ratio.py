from fractions import Fraction
def w(n):
    a=Fraction(0)
    for i in range(1,n): a+=Fraction(1,i%10+1)
    return a
print(w(1000000))
