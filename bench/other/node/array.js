function work(){let s=0;for(const x of Array.from({length:100000},(_,i)=>i).map(x=>x*2).filter(x=>x%3===0))s+=x;return s}for(let i=0;i<10;i++)work();console.log(work())
