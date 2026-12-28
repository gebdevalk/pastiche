const m=new Map();for(let i=0;i<500000;i++)m.set(i%1000,i);let s=0;for(let i=0;i<500000;i++)s+=m.get(i%1000);console.log(s)
