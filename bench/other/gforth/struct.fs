begin-structure point field: p.x field: p.y end-structure
create p point allot
: run 0 2000000 0 do i p p.x ! 2 p p.y ! p p.x @ + p p.y @ + loop . ;
