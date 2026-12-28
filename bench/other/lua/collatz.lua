local floor=math.floor
local function steps(n) local c=0 while n~=1 do if n%2==0 then n=n/2 else n=n*3+1 end c=c+1 end return c end
local b=0 for i=1,999999 do local s=steps(i) if s>b then b=s end end print(b)
