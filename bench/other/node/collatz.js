function steps(n){let c=0;while(n!==1){n=n%2===0?n/2:n*3+1;c++}return c}
let b=0;for(let i=1;i<1000000;i++)b=Math.max(b,steps(i));console.log(b)
