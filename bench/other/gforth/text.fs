: item ( n -- a u ) >r s" item " r> 0 <# #s #> s+ over >r s"  x" s+ r> free throw ;
: run 0 500000 0 do i item swap free throw + loop . ;
