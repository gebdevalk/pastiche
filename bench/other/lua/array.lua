local function work() local a={} for i=0,99999 do a[#a+1]=i end local b={} for i=1,#a do b[i]=a[i]*2 end local c={} for i=1,#b do if b[i]%3==0 then c[#c+1]=b[i] end end local s=0 for i=1,#c do s=s+c[i] end return s end
for _=1,10 do work() end print(work())
