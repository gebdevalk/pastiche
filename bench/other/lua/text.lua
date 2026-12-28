local function w(n) local a=0 for i=0,n-1 do local s="item "..tostring(i).." x" a=a+#s end return a end print(w(500000))
