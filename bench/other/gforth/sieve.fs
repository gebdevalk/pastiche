5000000 constant size
0 value marks
: run size allocate throw to marks  marks size erase
  0 size 2 do marks i + c@ 0= if 1+ size i dup * +do 1 marks i + c! j +loop then loop .  marks free throw ;
