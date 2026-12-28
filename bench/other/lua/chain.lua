local t=0.0 for _=1,100 do local s=0.0 for x=0,99999 do local y=x*0.5 s=s+y*y end t=t+s end print(t)
