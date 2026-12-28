const n=5000000,b=new Uint8Array(n);let c=0;for(let i=2;i<n;i++)if(!b[i]){c++;for(let j=i*i;j<n;j+=i)b[j]=1}console.log(c)
