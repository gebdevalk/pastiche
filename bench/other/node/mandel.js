function it(cr,ci){let x=0,y=0,n=0;while(n<100&&x*x+y*y<4){const t=x*x-y*y+cr;y=2*x*y+ci;x=t;n++}return n}
const s=300;let t=0;for(let j=0;j<s;j++)for(let i=0;i<s;i++)t+=it(i*2.5/s-2,j*2.5/s-1.25);console.log(t)
