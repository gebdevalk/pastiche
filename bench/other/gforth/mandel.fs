: iter {: F: cr F: ci -- n :}
  0e 0e 0 begin dup 100 < while
    fover fdup f* fover fdup f* fover fover f+ 4e f< while
    f- cr f+ frot frot f* 2e f* ci f+ 1+
  repeat fdrop fdrop then fdrop fdrop ;
: run 0 300 0 do 300 0 do
    i s>f 2.5e f* 300e f/ 2e f-  j s>f 2.5e f* 300e f/ 1.25e f-  iter +
  loop loop . ;
