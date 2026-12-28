local function w(n) local a=0.0 for i=0,n-1 do a=(a+1.5)*0.999 end return a end print(w(3000000))
