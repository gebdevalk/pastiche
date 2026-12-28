local ffi_ok,ffi=pcall(require,'ffi')
local n=5000000
local b
if ffi_ok then b=ffi.new('uint8_t[?]',n) else b={} for i=0,n-1 do b[i]=0 end end
local c=0 for i=2,n-1 do if b[i]==0 then c=c+1 for j=i*i,n-1,i do b[j]=1 end end end print(c)
