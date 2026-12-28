local function w(n) local a=0 for i=0,n-1 do local p={x=i,y=2} a=a+p.x+p.y end return a end print(w(2000000))
