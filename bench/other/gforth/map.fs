\ Gforth has no map for numbers: open addressing, grown at half full, as in the C program
0 value ks 0 value vs 0 value us 0 value cap 0 value len
: fresh ( cap -- ) dup to cap 0 to len
  dup cells allocate throw to ks  dup cells allocate throw to vs
  dup allocate throw to us  us swap erase ;
: slot ( k -- i ) dup $9E3779B97F4A7C15 * 32 rshift cap 1- and
  begin us over + c@ while 2dup cells ks + @ <> while 1+ cap 1- and repeat then nip ;
: put ( v k -- ) dup slot us over + c@ 0= if 1 us third + c! tuck cells ks + ! len 1+ to len else nip then cells vs + ! ;
: grow ks vs us cap {: k v u c :} c 2* fresh
  c 0 do u i + c@ if v i cells + @ k i cells + @ put then loop
  k free throw v free throw u free throw ;
: store ( v k -- ) len 2* cap >= if grow then put ;
: run 8 fresh 500000 0 do i i 1000 mod store loop
  0 500000 0 do i 1000 mod slot cells vs + @ + loop .
  ks free throw vs free throw us free throw ;
