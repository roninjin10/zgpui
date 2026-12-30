// Small browser adapter for the synchronous ABI in src/web/host.zig.
// A Uint8Array borrowed from WASM cannot survive reentry or an await.
import {canThread,sharedMemoryOptions,workers} from "./threads.mjs";
import {bindDOM} from "./events.mjs";
import {createImports} from "./wgpu.mjs";
import {createWebGL} from "./webgl.mjs";

const encoder=new TextEncoder(), decoder=new TextDecoder();
const bytes=value=>typeof value==="string"?encoder.encode(value):value;
export const text=value=>decoder.decode(value.buffer instanceof ArrayBuffer?value:value.slice());
// Chrome's TextEncoder.encodeInto and Web Crypto require unshared output.
function encode(value,out){
    const target=out.buffer instanceof ArrayBuffer?out:new Uint8Array(out.length);
    const {written}=encoder.encodeInto(value,target);
    if(out!==target)out.set(target.subarray(0,written));
    return written;
}
export function random(out){
    if(!(out.buffer instanceof ArrayBuffer)){
        const tmp=new Uint8Array(Math.min(65536,out.length));
        for(let i=0;i<out.length;i+=65536){
            const chunk=tmp.subarray(0,out.length-i);
            crypto.getRandomValues(chunk);out.set(chunk,i);
        }
        return;
    }
    for(let i=0;i<out.length;i+=65536)crypto.getRandomValues(out.subarray(i,i+65536));
}
function bindings(getMemory) {
    // No real files, command-line arguments, network sockets or host environment.
    const view=()=>new DataView(getMemory().buffer);
    return {
        clock_time_get(id,precision,pointer){
            view().setBigUint64(pointer,BigInt(Math.trunc((id===0?Date.now():performance.now())*1e6)),true);
            return 0;
        },
        random_get(addr,len){random(new Uint8Array(getMemory().buffer,addr,len));return 0;},
        fd_write(fd,addr,n,count){
            if(fd!==1 && fd!==2)return 8;
            const mem=view();
            let output="",size=0;
            for(let i=0;i<n;++i){
                const p=mem.getUint32(addr+8*i,true),len=mem.getUint32(addr+8*i+4,true);
                output+=text(new Uint8Array(mem.buffer,p,len));size+=len;
            }
            (fd===1?console.info:console.error)(output);
            mem.setUint32(count,size,true);
            return 0;
        },
        proc_exit(status){throw new Error("GPUI exited with status "+status);},
    };
}
export function wasiBindings(module,memory){
    const wasi=bindings(memory);
    wasi.clock_res_get=(clock,p)=>{new DataView(memory().buffer).setBigUint64(p,1000000n,true);return 0;};
    wasi.environ_sizes_get=(p,s)=>{const v=new DataView(memory().buffer);v.setUint32(p,0,true);v.setUint32(s,0,true);return 0;};
    wasi.environ_get=()=>0;
    for(const entry of WebAssembly.Module.imports(module)){
        if(entry.module==="wasi_snapshot_preview1" && !Object.hasOwn(wasi,entry.name)){
            // Browser has no preopened descriptors or blocking wait.
            if(/^(fd_|path_|poll_oneoff$)/.test(entry.name))wasi[entry.name]=()=>52;
        }
    }
    return wasi;
}
function timers(send){
    const jobs=new Map();
    let deadline;
    function cancel(id){jobs.get(id)?.();jobs.delete(id);}
    function schedule(id,mode,ms,priority){
        function run(limit){
            if(!jobs.delete(id))return;
            deadline=limit;
            try{send(1,{id});}finally{deadline=undefined;}
        }
        if(mode===2 && globalThis.requestIdleCallback){
            const handle=requestIdleCallback(run,ms<0?undefined:{timeout:ms});
            jobs.set(id,()=>cancelIdleCallback(handle));
        }else if(mode===0 && globalThis.scheduler?.postTask){
            const ctrl=new AbortController();
            jobs.set(id,()=>ctrl.abort());
            scheduler.postTask(()=>run(),{signal:ctrl.signal,priority:priority<=1?"user-blocking":priority===2?"user-visible":"background"})
                .catch(err=>{if(!ctrl.signal.aborted)globalThis.reportError(err);});
        }else{
            const handle=setTimeout(()=>run(),mode===1?ms:0);
            jobs.set(id,()=>clearTimeout(handle));
        }
        return 1;
    }
    return {schedule,cancel,remaining:()=>deadline?.timeRemaining()??-1,
        stop(){for(const id of jobs.keys())cancel(id);}};
}
function requests(send){
    const pending=new Map();
    function resume(id){
        const job=pending.get(id);
        if(job?.resume){job.resume();job.resume=null;}
    }
    function cancel(id){
        const job=pending.get(id);
        if(!job)return;
        clearTimeout(job.timer);resume(id);
        pending.delete(id);
        job.ctrl.abort();
    }
    async function run(id,job){
        let failed=0;
        const live=()=>pending.get(id)===job;
        if(job.ms>=0)job.timer=setTimeout(()=>{
            failed=2;job.ctrl.abort();resume(id);
        },Math.min(2147483647,job.ms));
        try{
            const result=await fetch(job.url,job.opts);
            if(!live())return;
            const headers=Array.from(result.headers,entry=>entry.join(":")).join("\n");
            if(!send(60,{id,flags:result.status,text:headers}))throw Error("Invalid response headers");
            if(result.body){
                const reader=result.body.getReader();
                while(live() && !failed){
                    const {done,value}=await reader.read();
                    if(done || !live())break;
                    if(!send(61,{id,data:value}) && live())await new Promise(resolve=>{job.resume=resolve;});
                }
            }
        }catch(err){
            failed||=1;
        }finally{
            clearTimeout(job.timer);
            if(live()){pending.delete(id);send(62,{id,flags:failed});}
        }
    }
    function command(op,id,flags,ms,url,data){
        const job=pending.get(id);
        try{
            switch(op){
            case 50:{
                const ctrl=new AbortController();
                const opts={method:text(data),credentials:["omit","same-origin","include"][flags&3],
                    redirect:flags&4?"manual":"follow",headers:new Headers(),signal:ctrl.signal};
                pending.set(id,{ctrl,url,ms,opts});
                break;
            }
            case 51:job.opts.headers.append(url,text(data));break;
            case 52:
                if(data.length)job.opts.body=data.slice();
                run(id,job);
                break;
            case 53:resume(id);break;
            case 54:cancel(id);break;
            }
        }catch{cancel(id);return 0;}
        return 1;
    }
    return {command,stop(){for(const id of pending.keys())cancel(id);}};
}
// Rank representations using the normalized MIME essence. getType must
// receive the exact key from the browser, including "web " and parameters.
export async function clipboardEntries(items,preference,live,emit){
    const rank=new Map(preference.map((key,index)=>[key,index]));
    let emitted=false,unsupported=false;
    for(const item of items){
        if(!live())return;
        const images=[],entries=[];
        for(const key of item.types){
            if(typeof key!=="string")continue;
            if(key==="text/plain"){
                try{
                    const value=await (await item.getType(key)).text();
                    if(value)entries.push([50,{text:value}]);
                }catch{/* Keep supported sibling entries. */}
            }else{
                const mime=key.replace(/^web /,"").split(";",1)[0].trim().toLowerCase();
                if(/^image\/[a-z0-9][a-z0-9!#$&^_.+-]{0,126}$/.test(mime)){
                    images.push({key,rank:rank.get(mime)??Infinity,index:entries.length});
                }else unsupported=true;
            }
        }
        images.sort((a,b)=>a.rank-b.rank);
        for(const {key,index} of images){
            if(!live())return;
            try{
                const data=new Uint8Array(await (await item.getType(key)).arrayBuffer());
                if(!data.length)continue;
                entries.splice(index,0,[51,{text:key,data}]);break;
            }catch{/* Try the next representation. */}
        }
        if(!live())return;
        for(const [code,entry] of entries){emit(code,entry);emitted=true;}
    }
    return !emitted && unsupported?3:0;
}
function clipboard(send){
    const pending=new Map();
    async function read(id,preference){
        const token={};
        pending.set(id,token);
        const live=()=>pending.get(id)===token;
        let status=0,message="";
        try{
            const api=navigator.clipboard;
            if(api?.read){
                // Start the read before yielding the transient activation.
                const items=await api.read();
                status=await clipboardEntries(items,preference,live,(code,entry)=>send(code,{...entry,id}));
            }else if(api?.readText){
                const value=await api.readText();
                if(live())send(50,{id,text:value});
            }else status=1;
        }catch(err){
            status=err.name==="NotAllowedError"||err.name==="SecurityError"?2:3;
            message=err.message??String(err);
        }
        // Even unsupported/denied synchronous reads must complete after begin.
        await Promise.resolve();
        if(live()){pending.delete(id);send(52,{id,flags:status,text:message});}
    }
    return {read,cancel:id=>pending.delete(id),stop:()=>pending.clear()};
}
function textSystem(send){
    const canvas=document.createElement("canvas");
    canvas.width=canvas.height=1;
    const ctx=canvas.getContext("2d",{willReadFrequently:true});
    const fonts=new Map();
    const aliases=new Map();
    let aliasId=0;
    function clearAliases(){
        for(const entry of aliases.values())for(const face of entry.faces)document.fonts.delete(face);
        aliases.clear();
    }
    // Canvas has no general font-feature-settings property. For application
    // fonts, apply the settings on a private FontFace for the same font bytes.
    // Keep the family shared by all weights and across CSS sizes.
    function alternate(name,features){
        if(!("featureSettings" in FontFace.prototype))return null;
        const key=JSON.stringify([name.toLowerCase(),features]);
        if(aliases.has(key))return aliases.get(key).family;
        const family="gpui-feature-"+(++aliasId);
        const faces=[];
        for(const entry of fonts.values()){
            if(entry.name.toLowerCase()!==name.toLowerCase())continue;
            let face;
            try{
                face=new FontFace(family,entry.bytes,{weight:entry.face.weight,style:entry.face.style,featureSettings:features});
            }catch{continue;}
            if(face.status==="error"){face.loaded.catch(()=>{});continue;}
            faces.push(face);
            document.fonts.add(face);
            face.loaded.then(()=>{if(aliases.get(key)?.faces===faces)send(12);}).catch(console.warn);
        }
        if(!faces.length)return null;
        aliases.set(key,{family,faces});
        return family;
    }
    function descriptor(css){
        const tab=css.indexOf("\t");
        if(tab<0)return {font:css,kerning:"normal",caps:"normal",features:"normal"};
        const features=css.slice(tab+1);
        const tags=new Map([...features.matchAll(/"([a-zA-Z0-9]{4})" (\d+)/g)].map(m=>[m[1],Number(m[2])]));
        const kerning=tags.get("kern")===0?"none":"normal";
        let caps="normal";
        if(tags.get("smcp"))caps=tags.get("c2sc")?"all-small-caps":"small-caps";
        else if(tags.get("pcap"))caps=tags.get("c2pc")?"all-petite-caps":"petite-caps";
        else if(tags.get("unic"))caps="unicase";
        else if(tags.get("titl"))caps="titling-caps";
        const font=css.slice(0,tab).replace(/"(?:[^"\\]|\\.)*"/g,quoted=>{
            const name=quoted.slice(1,-1).replace(/\\(.)/g,"$1");
            const alias=alternate(name,features);
            return alias?'"'+alias+'", '+quoted:quoted;
        });
        return {font,kerning,caps,features};
    }
    // Range offsets use UTF-16, just like selectionStart. Isolate the
    // measurement spans from author styles and keep them out of the a11y tree.
    const probe=document.createElement("div");
    probe.setAttribute("aria-hidden","true");
    probe.inert=true;
    probe.style.cssText="all:initial;position:fixed;left:0;top:0;visibility:hidden;pointer-events:none;width:max-content;contain:layout style paint";
    const row=document.createElement("span");
    row.style.cssText="display:inline-block;white-space:pre;direction:ltr;unicode-bidi:isolate;font-kerning:normal;text-rendering:geometricPrecision";
    probe.attachShadow({mode:"closed"}).append(row);
    function shape(value,data,out){
        if(!document.body)return 0;
        if(!probe.isConnected)document.body.append(probe);
        const faces=text(data).split("\n").map(descriptor);
        const u=new Uint32Array(out.buffer,out.byteOffset,out.byteLength/4);
        const coord=new Float32Array(out.buffer,out.byteOffset,u.length);
        const spans=[];
        // Match Canvas's HTML whitespace handling for single-line text.
        value=value.replace(/[\t\r\n\f]/g," ");
        try{
            for(let i=0,start=0;i<u.length;){
                const face=u[i+1],first=i;
                while(i<u.length && u[i+1]===face)i+=4;
                const end=u[i-4];
                const span=document.createElement("span");
                const style=faces[face];
                span.style.font=style.font;
                span.style.fontKerning=style.kerning;
                span.style.fontVariantCaps=style.caps;
                span.style.fontFeatureSettings=style.features;
                span.textContent=value.slice(start,end);
                row.append(span);
                spans.push({node:span.firstChild,first,limit:i,start});
                start=end;
            }
            const box=row.getBoundingClientRect();
            let scale=1;
            if(faces.length===1 && box.width>0){
                // Layout rounds to CSS subpixels. Use Canvas's exact advance
                // so the masks and the trailing caret agree.
                configure(faces[0]);
                scale=ctx.measureText(value).width/box.width;
            }
            const range=document.createRange();
            for(const {node,first,limit,start} of spans){
                for(let i=first,prev=0;i<limit;i+=4){
                    const end=u[i]-start;
                    range.setStart(node,prev);
                    range.setEnd(node,end);
                    const rect=range.getBoundingClientRect();
                    coord[i+2]=Math.max(0,rect.left-box.left)*scale;
                    coord[i+3]=Math.max(0,rect.right-box.left)*scale;
                    prev=end;
                }
            }
            return 1;
        }finally{row.replaceChildren();}
    }
    function configure(style,flags=0){
        ctx.font="10px sans-serif";ctx.font=style.font;
        ctx.fontKerning=style.kerning;ctx.fontVariantCaps=style.caps;ctx.textRendering="geometricPrecision";
        ctx.direction=(flags&4)?"rtl":"ltr";ctx.textAlign="left";ctx.textBaseline="alphabetic";
        ctx.fillStyle="#fff";
    }
    function remove(name){const entry=fonts.get(name);if(entry){document.fonts.delete(entry.face);fonts.delete(name);}}
    const loaded=()=>send(12);
    document.fonts.addEventListener("loadingdone",loaded);
    function command(op,flags,x,y,w,h,value,data,out){
        switch(op){
        case 34:{
            configure(descriptor(text(data)),flags);
            const m=ctx.measureText(value);
            new Float32Array(out.buffer,out.byteOffset,7).set([m.width,-m.actualBoundingBoxLeft,m.actualBoundingBoxRight,
                m.actualBoundingBoxAscent,m.actualBoundingBoxDescent,m.fontBoundingBoxAscent??0,m.fontBoundingBoxDescent??0]);
            break;
        }
        case 35:{
            if(h<canvas.height)canvas.height=h;
            if(canvas.width!==w)canvas.width=w;
            if(canvas.height!==h)canvas.height=h;
            configure(descriptor(text(data)),flags);
            flags&=3;
            ctx.clearRect(0,0,w,h);ctx.fillText(value,x,y);
            const rgba=ctx.getImageData(0,0,w,h).data;
            for(let i=0;i<rgba.length;i+=4){
                if(!flags)out[i/4]=rgba[i+3];
                else if(flags===1){out[i]=rgba[i+2];out[i+1]=rgba[i+1];out[i+2]=rgba[i];out[i+3]=rgba[i+3];}
                else out[i]=out[i+1]=out[i+2]=out[i+3]=rgba[i+3];
            }
            break;
        }
        case 36:{
            const style=["normal","italic","oblique"][flags]??"normal";
            const key=JSON.stringify([value,x,style]);
            const bytes=data.slice().buffer;
            const face=new FontFace(value,bytes,{weight:String(x),style});
            if(face.status==="error"){face.loaded.catch(()=>{});return 0;}
            clearAliases();remove(key);
            fonts.set(key,{name:value,face,bytes});document.fonts.add(face);
            face.loaded.then(()=>{if(fonts.get(key)?.face===face)send(12);}).catch(console.warn);
            break;
        }
        case 37:clearAliases();for(const [key,entry] of fonts)if(entry.name===value)remove(key);break;
        case 38:return shape(value,data,out);
        }
        return 1;
    }
    return {command,stop(){document.fonts.removeEventListener("loadingdone",loaded);probe.remove();clearAliases();for(const name of fonts.keys())remove(name);}};
}

/**
 * Mount one Zig application. Its gpui_start receives 1 for WebGPU or 2
 * for WebGL2. The module must export gpui_stop and web.entry.exportHost().
 * Stop the old application before replacing a canvas.
 */
export async function start({canvas=document.querySelector("canvas"),wasm=new URL("./hello_web.wasm",import.meta.url),
    backend="auto",onFrame,onLog,onEvent,threads=false,workerCount=Math.min(256,Math.max(2,navigator.hardwareConcurrency||2)),
    threadedWasm=new URL("./hello_web_threads.wasm",import.meta.url)}={}){
    if(!canvas)throw Error("GPUI needs a canvas element");
    if(!["webgpu","webgl2","auto"].includes(backend))throw Error("Unknown graphics backend");
    let exports,gl,device,pool,completion,stopped=false,started=false,presented=false;
    const memory=()=>exports.memory;
    // Zero-length Zig slices may have an undefined pointer.
    const view=(ptr,len)=>new Uint8Array(memory().buffer,len?ptr>>>0:0,len>>>0);
    const gpu=createImports({getMemory:memory,getCanvas:id=>id===1?canvas:null});
    function send(code,{id=0,flags=0,x=0,y=0,w=0,h=0,time=performance.now(),extra=0,text="",data=""}={}){
        if(!exports || stopped)return 0;
        const a=bytes(text),b=bytes(data);
        const size=a.length+b.length;
        if(size>0x7fffffff)throw RangeError("Event payload too large");
        const ptr=exports.gpui_allocate(size);
        if(size && !ptr)throw RangeError("Cannot allocate GPUI event");
        let result;
        try{
            if(size){view(ptr,size).set(a);view(ptr,size).set(b,a.length);}
            result=exports.gpui_event(code,id,flags,x,y,w,h,time,extra,ptr,a.length,b.length);
        }finally{
            if(size)exports.gpui_release(ptr,size);
        }
        onEvent?.(code,result,flags);
        if(presented){presented=false;onFrame?.(canvas);}
        return result;
    }
    const dom=bindDOM(canvas,send),clock=timers(send),fetches=requests(send),clip=clipboard(send),fonts=textSystem(send);
    function log(flags,message){
        onLog?.(flags,message);
        [console.error,console.warn,console.info,console.debug][flags]?.(message);
    }
    function post({op,id,flags,x,y,message,url,body}){
        if(stopped)return;
        switch(op){
        case 2:log(flags,message);break;
        case 20:clock.schedule(id,flags,x,y);break;
        case 21:clock.cancel(id);break;
        case 50:case 51:case 52:case 53:case 54:
            // A worker can drop a stream before the document receives
            // its init packet. Also handle cancellation from another worker.
            if(op!==54&&!exports.gpui_request_live(id)){
                fetches.command(54,id);break;
            }
            if(!fetches.command(op,id,flags,x,url,body))send(62,{id,flags:1});
            break;
        }
    }
    function host(op,id,flags,x,y,w,h,time,extra,tp,tn,dp,dn,optr,on){
        id>>>=0;
        const t=view(tp,tn),d=view(dp,dn),out=view(optr,on);
        switch(op){
        case 1:return flags?Date.now():performance.now();
        case 2:log(flags,text(t));return 1;
        case 80:return pool?.count()??0;
        case 81:return pool?.request(id,text(t))??0;
        case 3:random(out);return 1;
        case 4:
            encode(navigator.userAgent+"\0"+navigator.platform+"\0",out);
            return navigator.maxTouchPoints;
        case 5:case 6:case 7:case 8:case 9:case 10:case 12:case 14:case 23:case 24:case 30:case 31:case 32:case 33:
            return dom.command(op,{flags,x,y,w,h,text:text(t),data:text(d),out});
        case 11:
            if(flags===1)return bytes(document.title).length;
            if(flags===2)return encode(document.title,out);
            document.title=text(t);return 1;
        case 13:window.open(text(t),"_blank","noopener,noreferrer");return 1;
        case 15:{
            const error=document.createElement("p");
            error.setAttribute("role","alert");error.textContent=text(t);canvas.after(error);
            return 1;
        }
        case 20:return clock.schedule(id,flags,x,y);
        case 21:clock.cancel(id);return 1;
        case 22:return clock.remaining();
        case 34:case 35:case 36:case 37:case 38:
            try{return fonts.command(op,flags,x,y,w,h,text(t),d,out);}catch(err){console.warn(err);return 0;}
        case 40:clip.read(id,text(t).split("\n"));return 1;
        case 41:navigator.clipboard?.writeText(text(t)).catch(console.warn);return 1;
        case 42:clip.cancel(id);return 1;
        case 50:case 51:case 52:case 53:case 54:return fetches.command(op,id,flags,x,text(t),d);
        case 60:
            try{gl=createWebGL(canvas);return 1;}catch(err){console.warn(err);return 0;}
        case 61:gl?.dispose();gl=undefined;return 1;
        case 71:presented=true;return 1;
        case 74:
            if(!gl)return flags?0:(device?.limits.maxTextureDimension2D??0);
            return gl.command(op,flags,x,y,w,h,t,d,out);
        default:
            if((op>=62 && op<=73)||op===75){
                try{return gl.command(op,flags,x,y,w,h,t,d,out);}catch(err){console.warn(err);return 0;}
            }
            return 0;
        }
    }
    function disposeBindings(){
        gl?.dispose();gpu.discard(1);dom.dispose();clock.stop();fetches.stop();clip.stop();fonts.stop();
    }
    function disposeGuest(){if(started)exports.gpui_stop();}
    function stop(){
        if(stopped)return completion;
        stopped=true;
        if(pool)completion=pool.close().then(disposeGuest).finally(disposeBindings);
        else try{disposeGuest();}finally{disposeBindings();}
        return completion;
    }
    async function load(source){
        if(source instanceof WebAssembly.Module)return source;
        const response=await fetch(source);
        if(!response.ok)throw Error("WebAssembly download failed ("+response.status+")");
        return WebAssembly.compile(await response.arrayBuffer());
    }
    try{
        if(threads && canThread()){
            if(!Number.isInteger(workerCount)||workerCount<1||workerCount>256)throw RangeError("Invalid worker count");
            try{
                const module=await load(threadedWasm);
                const shared=new WebAssembly.Memory(sharedMemoryOptions);
                pool=workers({module,memory:shared,getExports:()=>exports,post,onFault:()=>{
                    // A trapped worker may have held a lock. Release browser
                    // bindings without reentering the affected Wasm instance.
                    stop().catch(error=>globalThis.reportError(error));
                }});
                const instance=await WebAssembly.instantiate(module,{
                    wasi_snapshot_preview1:wasiBindings(module,()=>shared),wasi:{"thread-spawn":pool.spawn},
                    gpui:{host},env:{...gpu.imports,memory:shared},
                });
                exports=instance.exports;
                if(exports.memory!==shared || !exports.wasi_thread_start)throw Error("Missing WASI threads support");
                await pool.prepare(workerCount);
            }catch(err){
                await pool?.close();
                exports=pool=undefined;
                console.warn("GPUI worker startup failed, using the single-thread module",err);
            }
        }
        if(!exports){
            const module=await load(wasm);
            const instance=await WebAssembly.instantiate(module,{
                wasi_snapshot_preview1:wasiBindings(module,memory),gpui:{host},env:gpu.imports,
            });
            exports=instance.exports;
        }
        if(backend!=="webgl2"){
            try{device=await gpu.prepare(1);}
            catch(err){if(backend==="webgpu")throw err;}
        }
        const result=exports.gpui_start(device?1:2);
        started=true;
        if(result!==0)throw Error("GPUI startup failed");
        // The guest can opt out via Options.allow_threads.
        pool?.discardPrepared();
        if(presented){presented=false;onFrame?.(canvas);}
        return {stop,canvas,ime:dom.ime,exports,backend:device?"webgpu":"webgl2",device,liveHandles:gpu.liveHandles,
            threaded:!!pool?.live(),liveWorkers:pool?.live??(()=>0)};
    }catch(err){await stop();throw err;}
}
