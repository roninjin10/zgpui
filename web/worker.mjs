// A worker has its own WebAssembly instance and TLS, sharing only the
// imported memory and immutable module. No DOM handles leave the window.
import {wasiBindings,random,text as decode} from "./host.mjs";
let exports;
self.onmessage=async ({data})=>{
    try{
        if(data.module){
            const {module,memory,origin}=data;
            const view=(p,n)=>new Uint8Array(memory.buffer,n?p>>>0:0,n>>>0);
            const text=(p,n)=>decode(view(p,n));
            function host(op,id,flags,x,y,w,h,time,extra,tp,tn,dp,dn,out,len){
                id>>>=0;
                switch(op){
                case 1:return flags?Date.now():performance.timeOrigin-origin+performance.now();
                case 2:postMessage({op,flags,message:text(tp,tn)});return 1;
                case 3:random(view(out,len));return 1;
                case 20:case 21:postMessage({op,id,flags,x,y});return 1;
                case 22:return -1;
                case 50:case 51:case 52:case 53:case 54:
                    postMessage({op,id,flags,x,url:text(tp,tn),body:view(dp,dn).slice()});return 1;
                case 81:postMessage({op,id,name:text(tp,tn)});return 1;
                default:throw Error("GPUI foreground-only host operation "+op);
                }
            }
            const env={memory};
            for(const entry of WebAssembly.Module.imports(module)){
                if(entry.module==="env"&&entry.kind==="function")
                    env[entry.name]=()=>{throw Error("Graphics requires the document thread");};
            }
            const wasi={"thread-spawn":()=>{throw Error("Only the document can spawn WASI threads");}};
            const instance=await WebAssembly.instantiate(module,{
                wasi_snapshot_preview1:wasiBindings(module,()=>memory),wasi,gpui:{host},env,
            });
            exports=instance.exports;
            postMessage({ready:true});
        }else{
            exports.wasi_thread_start(data.tid,data.arg);
            postMessage({finished:data.tid});
        }
    }catch(error){postMessage({error:error.stack||String(error)});}
};
