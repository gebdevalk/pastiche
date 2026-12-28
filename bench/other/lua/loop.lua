local function w() local a=0 for i=1,10000000 do a=(a+3)*7%1000003 end return a end print(w())
