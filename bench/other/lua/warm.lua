local f=assert(loadfile(arg[1])) local out=print local last
print=function(a) last=a end
local best,spent,runs=1e18,0,0
while runs<20 and (runs<3 or spent<25) do local t=os.clock() f() local d=os.clock()-t if d<best then best=d end spent=spent+d runs=runs+1 end
out('BEST',best*1000,tostring(last))
