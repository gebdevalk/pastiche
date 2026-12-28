\ run after a benchmark file: its `run` again and again, the best time in microseconds
variable best  -1 1 rshift best !
variable spent  variable runs
: once  utime run cr utime 2swap d- drop  dup spent +!  best @ min best !  1 runs +! ;
: warm  begin once runs @ 20 >= runs @ 3 >= spent @ 25000000 > and or until  ." BEST " best @ . cr ;
