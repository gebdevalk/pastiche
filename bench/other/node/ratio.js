function gcd(a,b){while(b){[a,b]=[b,a%b]}return a}
let n=0,d=1;for(let i=1;i<1000000;i++){const q=i%10+1,nn=n*q+d,nd=d*q,g=gcd(nn,nd);n=nn/g;d=nd/g}console.log(n+'/'+d)
