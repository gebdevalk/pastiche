: steps ( n -- c ) 0 swap begin dup 1 <> while dup 1 and if 3 * 1+ else 2/ then swap 1+ swap repeat drop ;
: run 0 1000000 1 do i steps max loop . ;
