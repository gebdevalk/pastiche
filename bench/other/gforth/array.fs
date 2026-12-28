: work ( -- n ) 0 100000 0 do i 2* dup 3 mod 0= if + else drop then loop ;
: run 10 0 do work drop loop work . ;
