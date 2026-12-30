// The window owns every Worker, including dedicated threads requested by
// another worker. A WASI thread starts only after its instance is ready.
export const sharedMemoryOptions={initial:256,maximum:32768,shared:true};
export function canThread(){
    return globalThis.crossOriginIsolated===true && typeof Worker==="function" &&
        typeof SharedArrayBuffer==="function" && typeof globalThis.Atomics?.waitAsync==="function";
}
export function workers({module,memory,getExports,post,onFault}){
    const all=new Set(),ready=[],mail=[];
    let nextID=0,closing=false,suspended=false,fault;
    function deliver(message){
        if(closing)return;
        if(suspended)mail.push(message);
        else post(message);
    }
    function hide(){suspended=true;}
    function show(){
        suspended=false;
        for(const message of mail.splice(0))deliver(message);
    }
    window.addEventListener("pagehide",hide);
    window.addEventListener("pageshow",show);
    function remove(item){
        all.delete(item);
        item.worker.terminate();
        item.finish();
    }
    function terminate(){
        for(const item of all){
            if(item.tid)remove(item);
            else item.abort();
        }
    }
    async function create(name){
        const worker=new Worker(new URL("./worker.mjs",import.meta.url),{type:"module",name});
        const item={worker};
        item.done=new Promise(resolve=>{item.finish=resolve;});
        all.add(item);
        return new Promise((resolve,reject)=>{
            const timer=setTimeout(()=>fail(new Error("GPUI worker startup timed out")),15000);
            function fail(error){
                if(!all.has(item))return;
                clearTimeout(timer);
                if(item.tid){
                    // A WASM trap can strand an application lock. Do not
                    // reenter the instance or reclaim a stack in use.
                    fault=error;
                    terminate();
                    onFault(error);
                }else{
                    remove(item);
                    reject(error);
                }
            }
            item.abort=()=>fail(new Error("Worker cancelled"));
            worker.onerror=e=>{e.preventDefault();fail(e.error??new Error(e.message));};
            worker.onmessageerror=()=>fail(new Error("Invalid worker message"));
            worker.onmessage=({data})=>{
                if(!all.has(item))return;
                if(data.error){fail(new Error(data.error));return;}
                if(data.ready){
                    clearTimeout(timer);
                    resolve(item);
                }else if(data.finished){
                    if(data.finished!==item.tid){fail(new Error("Worker ID mismatch"));return;}
                    try{getExports().gpui_worker_completed(item.tid);}finally{remove(item);}
                }else if(data.op===81)request(data.id,data.name);
                else deliver(data);
            };
            try{worker.postMessage({module,memory,origin:performance.timeOrigin});}
            catch(error){fail(error);}
        });
    }
    function request(id,name){
        if(closing)return 0;
        create(name).then(item=>{
            if(closing)return;
            ready.push(item);
            if(!getExports().gpui_worker_prepare(id,1)){
                ready.pop();
                remove(item);
            }
        },()=>{
            if(!closing)getExports().gpui_worker_prepare(id,0);
        });
        return 1;
    }
    function spawn(arg){
        const item=ready.pop();
        if(!item||closing)throw Error("No prepared WebAssembly worker");
        item.tid=++nextID;
        item.worker.postMessage({tid:item.tid,arg});
        return item.tid;
    }
    async function prepare(count){
        const items=await Promise.all(Array.from({length:count},(_,i)=>create("background-worker-"+i)));
        ready.push(...items.reverse());
    }
    async function close(){
        closing=true;
        window.removeEventListener("pagehide",hide);
        window.removeEventListener("pageshow",show);
        ready.length=0;mail.length=0;
        if(fault)throw fault;
        try{getExports()?.gpui_worker_close?.();}
        catch(error){terminate();throw error;}
        for(const item of all)if(!item.tid)item.abort();
        await Promise.all([...all].map(item=>item.done));
        if(fault)throw fault;
    }
    function discardPrepared(){
        for(const item of ready.splice(0))remove(item);
    }
    return {prepare,request,spawn,close,discardPrepared,count:()=>ready.length,live:()=>all.size};
}
