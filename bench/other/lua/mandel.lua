local function it(cr,ci) local x,y,n=0.0,0.0,0 while n<100 and x*x+y*y<4.0 do local t=x*x-y*y+cr y=2.0*x*y+ci x=t n=n+1 end return n end
local s,t=300,0 for j=0,s-1 do for i=0,s-1 do t=t+it(i*2.5/s-2.0, j*2.5/s-1.25) end end print(t)
