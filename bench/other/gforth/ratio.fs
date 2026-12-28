\ Gforth has no fractions: a numerator and a denominator on the stack
: gcd ( a b -- g ) begin dup while tuck mod repeat drop ;
: +1/ ( n d q -- n' d' ) >r dup r@ * -rot swap r> * + 2dup swap gcd >r r@ / swap r> / ;
: run 0 1 1000000 1 do i 10 mod 1+ +1/ loop swap 0 .r '/' emit 0 .r ;
