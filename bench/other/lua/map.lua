local function w(n) local m={} for i=0,n-1 do m[i%1000]=i end local a=0 for i=0,n-1 do a=a+m[i%1000] end return a end print(w(500000))
