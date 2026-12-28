const src=require('fs').readFileSync(process.argv[2],'utf8');let last='';const log=console.log;console.log=(...a)=>{last=a.join(' ')};
const f=new Function(src);let best=1e18,spent=0,runs=0;
while(runs<20&&(runs<3||spent<25000)){const t=performance.now();f();const d=performance.now()-t;best=Math.min(best,d);spent+=d;runs++}
log('BEST',best,last.split(/\s+/)[0])
