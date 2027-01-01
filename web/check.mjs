// End-to-end test of the example. Read the canvas in the frame callback
// before presentation invalidates the current WebGPU / WebGL surface.
import {createWebGL} from "./webgl.mjs";
import {predicted,restartInput,keyboardPacket} from "./events.mjs";
import {start,clipboardEntries} from "./host.mjs";
function assert(ok,reason){if(!ok)throw Error(reason);}
// Option can compose text while the shortcut still follows the active layout.
for(const [mac,key,code,keyCode,shiftKey,expected] of [
    [true,"@","KeyL",76,false,"l"],
    [true,"Ω","KeyZ",89,true,"y"],
    [true,"Dead","KeyE",229,false,"e"],
    [false,"@","Digit2",50,false,"@"],
    [false,"€","Digit5",53,true,"%"],
    [true,"–","Minus",189,true,"_"],
    [true,"Enter","Enter",13,false,"enter"],
]){
    const event={key,code,keyCode,shiftKey,altKey:true,getModifierState:name=>name==="AltGraph"};
    const packet=keyboardPacket(event,mac);
    assert((packet.flags&258)===258,"AltGraph "+code);
    event.getModifierState=name=>name==="CapsLock";
    assert((keyboardPacket(event,mac).flags&274)===18,"ordinary Alt "+code);
    assert(packet.data===expected && packet.text===key,"Alt shortcut "+code);
}
const tick=()=>new Promise(resolve=>setTimeout(resolve,16));
async function until(condition,message){
    const expiry=performance.now()+4000;
    while(!condition()){if(performance.now()>expiry)throw Error(message());await tick();}
}
function counts(canvas){
    const copy=document.createElement("canvas");
    const w=copy.width=canvas.width,h=copy.height=canvas.height;
    const ctx=copy.getContext("2d");
    ctx.drawImage(canvas,0,0);
    const rgba=ctx.getImageData(0,0,w,h).data;
    let navy=0,white=0,mint=0,purple=0,orange=0;
    for(let i=0;i<rgba.length;i+=4){
        const r=rgba[i],g=rgba[i+1],b=rgba[i+2];
        if(r===23&&g===34&&b===56)navy++;
        if(r>220&&g>220&&b>220)white++;
        if(r===131&&g===228&&b===182)mint++;
        if(r===176&&g===181&&b===255)purple++;
        if(r===241&&g===93&&b===37)orange++;
    }
    // Sample the ends of each orthogonal crop and the full image. The
    // centers alone would pass with just the intersecting texels uploaded.
    const badges=[[16,14],[16,50],[38,16],[74,16],[94,14],[130,50]].map(([x,y])=>{
        const i=4*(Math.floor(y*devicePixelRatio)*w+Math.floor(x*devicePixelRatio));
        return rgba[i]===241&&rgba[i+1]===93&&rgba[i+2]===37;
    });
    return {navy,white,mint,purple,orange,badges,width:w,height:h,first:rgba.slice(0,4).join()};
}
function checkShape(wasm){
    const encoder=new TextEncoder();
    const ref=document.createElement("canvas");
    ref.width=4096;ref.height=256;
    const ctx=ref.getContext("2d",{willReadFrequently:true});
    function layout(value,scale,kern=true){
        const bytes=encoder.encode(value);
        const n=bytes.length,outBytes=4*(4+3*n);
        const ptr=wasm.gpui_allocate(n),out=wasm.gpui_allocate(outBytes);
        try{
            new Uint8Array(wasm.memory.buffer,ptr,n).set(bytes);
            const count=(kern?wasm.gpui_shape:wasm.gpui_shape_no_kern)(ptr,n,scale,out);
            assert(count>0,"no shaped glyphs for "+value);
            const f=new Float32Array(wasm.memory.buffer,out,4+count*3);
            const glyphs=[];
            for(let i=4;i<f.length;i+=3)glyphs.push({index:f[i],x:f[i+1],color:!!f[i+2]});
            for(let i=1;i<count;i++)assert(glyphs[i].x>=glyphs[i-1].x,"nonvisual order "+value);
            return {width:f[0],ascent:f[1],descent:f[2],coverage:f[3],glyphs};
        }finally{wasm.gpui_release(ptr,n);wasm.gpui_release(out,outBytes);}
    }
    function font(scale){
        ctx.font="normal 400 "+(scale*32)+"px serif, sans-serif";
        ctx.direction="ltr";ctx.textAlign="left";ctx.textBaseline="alphabetic";
        ctx.fontKerning="normal";ctx.textRendering="geometricPrecision";
    }
    const joined="ب".repeat(76);
    for(const value of ["AVATAR","office","العربية","שלום","Ág","abc אבג xyz",joined]){
        for(const scale of [1,1.5,2]){
            const line=layout(value,scale);
            font(1);
            const m=ctx.measureText(value);
            const detail=value+" @"+scale+" "+JSON.stringify(line);
            assert(Math.abs(m.width-line.width)<.05,"wrong contextual advance "+m.width+" "+detail);
            assert(line.ascent>20 && line.descent>2,"bad line metrics "+detail);
            if(value===joined)assert(line.glyphs.length===76 && line.glyphs.every((g,i)=>g.index===(75-i)*2),"long joining sequence lost byte positions");
            if(value==="שלום")assert(line.glyphs.map(g=>g.index).join()==="6,4,2,0","Hebrew byte indices "+detail);
            if(value==="Ág")assert(line.glyphs.map(g=>g.index).join()==="0,3","combining mark split "+detail);
            if(value==="abc אבג xyz")assert(line.glyphs.map(g=>g.index).join()==="0,1,2,3,8,6,4,10,11,12,13","mixed bidi "+detail);
            font(scale);
            ctx.clearRect(0,0,ref.width,ref.height);
            ctx.fillText(value,10,150);
            const rgba=ctx.getImageData(0,0,Math.ceil(m.width*scale+30),200).data;
            let expected=0;
            for(let i=3;i<rgba.length;i+=4)expected+=rgba[i];
            assert(Math.abs(expected-line.coverage)<expected*.12,"wrong mask coverage "+expected+" "+detail);
        }
    }
    const pair="AVATAR To WA";
    const noKern=layout(pair,1,false);
    font(1);ctx.fontKerning="none";
    assert(Math.abs(noKern.width-ctx.measureText(pair).width)<.05,"kern=0 contextual advance");
    font(1);
    assert(Math.abs(layout(pair,1).width-ctx.measureText(pair).width)<.05,"kerning state leaked across descriptors");
    const emoji=layout("X👩‍💻Y",1).glyphs;
    assert(emoji.length===3 && emoji[1].color && emoji[2].index===12,"ZWJ fallback grapheme");
}
async function checkFonts(wasm){
    async function install(style){
        const response=await fetch("/font/"+style);
        assert(response.ok,"font fixture unavailable "+style);
        const bytes=new Uint8Array(await response.arrayBuffer());
        const ptr=wasm.gpui_allocate(bytes.length);
        try{
            new Uint8Array(wasm.memory.buffer,ptr,bytes.length).set(bytes);
            assert(wasm.gpui_add_font(ptr,bytes.length)===0,"font rejected "+style);
        }finally{wasm.gpui_release(ptr,bytes.length);}
        await document.fonts.ready;
    }
    await install("Lilex");
    const reports=()=>wasm.gpui_missing_glyph_probe(1);
    assert(wasm.gpui_missing_glyph_probe(0)===0,"Lilex fallback selection");
    await until(()=>reports()>=4,()=>"missing glyph callback stalled at "+reports());
    assert(reports()===4,"wrong missing graphemes or spacing class");
    await install("Devanagari");
    assert(wasm.gpui_missing_glyph_probe(2)===0,"dynamic Devanagari fallback");
    await until(()=>reports()>=5,()=>"no callback after font registration");
    assert(reports()===5,"unexpected missing graphemes after loading a fallback");
    for(const style of ["Regular","Bold"])await install(style);
    const entries=[...document.fonts].filter(face=>face.family==="GpuiTestFallback");
    await Promise.all(entries.map(face=>face.loaded));
    assert(entries.map(face=>face.weight).sort().join()==="400,700","missing browser font styles");
    const probe=wasm.gpui_font_probe();
    assert(probe===0,"registered family metrics or fallback failed at "+probe);
    if("featureSettings" in FontFace.prototype){
        const alternates=[...document.fonts].filter(face=>face.family.startsWith("gpui-feature-"));
        assert(alternates.length===2,"feature aliases must share a family across weights");
        await Promise.all(alternates.map(face=>face.loaded));
        assert(wasm.gpui_font_probe()===0,"font fallback changed after loading feature aliases");
    }
}
async function workerFailure(){
    // Deny the second Worker after the first has begun initialization.
    // Its pending startup must be cancelled before the ordinary module runs.
    const Native=window.Worker;
    let created=0,terminated=0,app;
    window.Worker=class extends Native{
        constructor(...args){
            if(++created===2)throw new DOMException("denied by test policy","SecurityError");
            super(...args);
        }
        terminate(){++terminated;super.terminate();}
    };
    try{
        const canvas=document.createElement("canvas");
        document.querySelector("canvas").replaceWith(canvas);
        app=await start({backend:"webgl2",canvas,threads:true,workerCount:2});
        assert(!app.threaded&&!app.liveWorkers()&&created===2&&terminated===1,"worker startup fallback failed");
        assert(app.exports.memory.buffer instanceof ArrayBuffer,"fallback did not load the single-thread module");
    }finally{
        window.Worker=Native;
        await app?.stop();
    }
}
async function workerChecks(app){
    const wasm=app.exports,read=wasm.gpui_worker_read;
    const state=()=>JSON.stringify(Array.from({length:14},(_,i)=>read(i)));
    const wait=condition=>until(()=>{
        assert(read(0)===0,"worker check failed "+state());
        return condition();
    },()=>"worker check timed out "+state());
    const submit=stage=>assert(wasm.gpui_worker_test(stage)===0,"worker submission failed "+stage);
    // Model a suspended tab. Timers, foreground and idle callbacks posted
    // from the workers must wait for restoration, then run exactly once.
    window.dispatchEvent(new PageTransitionEvent("pagehide",{persisted:true}));
    try{
        submit(0);
        await wait(()=>read(2)===32&&read(11)===1);
        await tick();
        assert(read(1)===2&&read(3)===0&&read(4)===0&&read(10)===0,"suspended mailbox "+state());
    }finally{
        window.dispatchEvent(new PageTransitionEvent("pageshow",{persisted:true}));
    }
    await wait(()=>read(3)===32&&read(4)===32&&read(5)===1&&read(10)===1&&app.liveWorkers()===2);
    submit(1);
    await wait(()=>read(6)===8);
    const signals=new Map(),fetch=window.fetch;
    window.fetch=function(url,options){
        if(typeof url==="string")signals.set(url,options.signal);
        return fetch.call(window,url,options);
    };
    try{
        submit(4);
        await wait(()=>read(12)===4);
        await wait(()=>["/slow","/stalled-body","/dropped"].every(path=>signals.get(path)?.aborted));
        const immediate=signals.get("/dropped-before-fetch");
        assert(!immediate||immediate.aborted,"worker drop failed to cancel fetch");
    }finally{
        window.fetch=fetch;
    }
    submit(2);
    await wait(()=>read(7)===4&&app.liveWorkers()===3);
    assert(read(8)===0,"shutdown probe dropped before stop");
    submit(5);
}
async function run(backend,errors,threads){
    const snapshots=[],events=new Set(),observed=[];
    let losingDevice=false,lossReports=0,frameEvents=0;
    const canvas=document.createElement("canvas");
    document.querySelector("canvas").replaceWith(canvas);
    document.title="Before GPUI startup";
    const requestThreads=threads||(!crossOriginIsolated&&backend==="webgl2");
    const app=await start({backend,canvas,threads:requestThreads,workerCount:2,onFrame:surface=>snapshots.push(counts(surface)),
        onEvent:(code,result,flags)=>{
            events.add(code);
            if(code===2)frameEvents++;
            if(code===3&&(flags&1))observed.push({css:canvas.getBoundingClientRect().width,pixels:canvas.width});
        },onLog:(level,msg)=>{
            if(losingDevice&&level===1&&msg.includes("WebGPU device lost"))lossReports++;
            else if(level<=1)errors.push(msg);
        }});
    const wasm=app.exports;
    let active=false;
    app.device?.addEventListener("uncapturederror",e=>errors.push(e.error.message));
    const state=()=>JSON.stringify({backend,events:[...events],renders:wasm.gpui_renders(),clicks:wasm.gpui_count(),frames:snapshots.length,
        first:snapshots[0],last:snapshots.at(-1),errors});
    const {ime}=app;
    try{
        assert(document.title==="GPUI browser","opening title was not applied");
        assert(app.threaded===threads,"unexpected worker fallback");
        assert(app.liveWorkers()===(threads?2:0),"incorrect worker count");
        if(threads)assert(wasm.memory.buffer instanceof SharedArrayBuffer,"expected shared memory");
        await until(()=>snapshots.some(s=>s.navy>10000 && s.mint>250 && s.white>50),()=> "no rendered application "+state());
        checkShape(wasm);
        await checkFonts(wasm);
        await until(()=>events.has(12),()=> "no async font invalidation "+state());
        const rect=canvas.getBoundingClientRect();
        const pointer={bubbles:true,cancelable:true,clientX:rect.left+rect.width/2,clientY:rect.top+rect.height/2,
            pointerId:1,pointerType:"mouse",button:0};
        for(const name of ["pointerenter","pointermove","pointerdown","pointerup"]){
            canvas.dispatchEvent(new PointerEvent(name,{...pointer,buttons:+(name==="pointerdown")}));
        }
        await until(()=>wasm.gpui_count()===1 && snapshots.some(s=>s.purple>250),()=> "click did not invalidate the view "+state());
        canvas.dispatchEvent(new WheelEvent("wheel",{...pointer,deltaY:2}));
        ime.dispatchEvent(new KeyboardEvent("keydown",{key:"ArrowLeft",bubbles:true,cancelable:true}));
        ime.dispatchEvent(new KeyboardEvent("keyup",{key:"ArrowLeft",bubbles:true,cancelable:true}));
        function field(expected,start,end=start,marked=false){
            const len=wasm.gpui_field(1);
            const value=len?new TextDecoder().decode(new Uint8Array(wasm.memory.buffer,wasm.gpui_field(0),len).slice()):"";
            const actual=[value,wasm.gpui_field(2),wasm.gpui_field(3),!!wasm.gpui_field(4)];
            assert(JSON.stringify(actual)===JSON.stringify([expected,start,end,marked]),"editor "+JSON.stringify(actual)+" "+state());
        }
        ime.dispatchEvent(new CompositionEvent("compositionstart"));
        ime.dispatchEvent(new CompositionEvent("compositionupdate",{data:"か"}));
        field("か",1,1,true);
        ime.dispatchEvent(new CompositionEvent("compositionupdate",{data:"かな"}));
        ime.value="かな";
        ime.dispatchEvent(new InputEvent("input",{data:"かな",isComposing:true}));
        field("かな",2,2,true);
        ime.value="仮名";
        ime.dispatchEvent(new CompositionEvent("compositionend",{data:"仮名"}));
        field("仮名",2);
        ime.dispatchEvent(new InputEvent("input",{data:"仮名"}));
        field("仮名",2);
        ime.value="仮名👩‍💻";
        ime.dispatchEvent(new InputEvent("input",{inputType:"insertText",data:"👩‍💻"}));
        field("仮名👩‍💻",7);
        ime.setSelectionRange(2,7);
        document.dispatchEvent(new Event("selectionchange"));
        field("仮名👩‍💻",2,7);
        ime.value="仮名ب";
        ime.dispatchEvent(new InputEvent("input",{inputType:"insertReplacementText",data:"ب"}));
        field("仮名ب",3);
        ime.dispatchEvent(new CompositionEvent("compositionstart"));
        ime.dispatchEvent(new CompositionEvent("compositionupdate",{data:"a"}));
        field("仮名بa",4,4,true);
        ime.dispatchEvent(new CompositionEvent("compositionend",{data:""}));
        field("仮名ب",3);
        await tick();
        assert(ime.value==="仮名ب" && ime.selectionStart===3,"mirror diverged after composition");
        assert(events.has(40)&&events.has(42)&&events.has(47),"IME protocol was not exercised");
        for(const code of [20,21,22,25,26,27,43,44,45])assert(events.has(code),"missing event "+code+" "+state());
        for(const name of ["pointerdown","pointermove","pointercancel"]){
            canvas.dispatchEvent(new PointerEvent(name,{...pointer,pointerType:"touch",pointerId:2}));
        }
        assert(events.has(24),"missing touch cancellation");
        assert(!canvas.dispatchEvent(new Event("touchend",{cancelable:true})),"touchend must suppress browser activation");
        const reduced=Math.floor(rect.width*.75);
        canvas.style.width=reduced+"px";
        await until(()=>snapshots.some(s=>Math.abs(s.width-reduced*devicePixelRatio)<=1 && s.purple>250),()=> "no resized frame "+state());
        await until(()=>observed.some(s=>s.css===reduced&&Math.abs(s.pixels-reduced*devicePixelRatio)<=1),
            ()=>"resize did not update the backing store before paint "+JSON.stringify(observed));
        const width=canvas.width,height=canvas.height;
        canvas.style.display="none";
        await until(()=>observed.at(-1)?.css===0,()=>"hidden canvas size was not observed");
        assert(canvas.width===width&&canvas.height===height,"zero size reconfigured the backing store");
        const before=snapshots.length;
        canvas.style.display="block";
        await until(()=>snapshots.length>before&&snapshots.at(-1).purple>250,()=>"canvas not redrawn on reveal "+state());
        for(const [mode,status] of [[0,200],[1,408]]){
            const code=wasm.gpui_fetch(mode);assert(code===0,"failed to begin fetch "+code);
            let result;
            await until(()=>!!(result=wasm.gpui_poll()),()=> "pending fetch "+state());
            assert(result===status,"fetch returned "+result+" expected "+status+" "+state());
        }
        assert(snapshots.at(-1).orange===0,"unexpected image before request");
        assert(wasm.gpui_fetch_image()===0,"failed to show image");
        await until(()=>snapshots.at(-1).orange>400,()=>"missing decoded URI image "+state());
        await until(()=>snapshots.at(-1).badges.every(Boolean),()=>"incomplete shared atlas tile "+state());
        // Stop with an active request to cover cancellation and stale callbacks.
        assert(wasm.gpui_fetch(2)===0,"failed to start pending request");
        await tick();
        if(app.device){
            await app.device.queue.onSubmittedWorkDone();
            losingDevice=true;
            app.device.destroy();
            await app.device.lost;
            canvas.dispatchEvent(new Event("gpui-redraw"));
            await until(()=>lossReports>0,()=>"missing WebGPU device loss "+state());
            const count=frameEvents;
            canvas.dispatchEvent(new Event("gpui-redraw"));
            for(let i=0;i<3;i++)await new Promise(resolve=>requestAnimationFrame(resolve));
            assert(lossReports===1&&frameEvents===count,"WebGPU loss restarted the frame loop "+state());
        }
        // The observer runs once across two shutdown calls. Its cleanup
        // future must yield, resume and be dropped before instance disposal.
        const shutdown=wasm.gpui_shutdown();
        assert(shutdown===0,"explicit shutdown failed at step "+shutdown);
        const quitCounts=()=>wasm.gpui_shutdown_counts();
        assert(quitCounts()===1,"shutdown blocked or observer count changed "+quitCounts());
        await until(()=>quitCounts()===0x010201,()=>"expected one observer, two polls and one drop, got 0x"+quitCounts().toString(16));
        if(threads){await workerChecks(app);active=true;}
        assert(!errors.length,errors.join("\n"));
        return backend+(threads?" threaded":"")+" verified "+snapshots.length+" frames, "+snapshots[0].white+" text pixels";
    }finally{
        const stopping=app.stop();
        // Two running polls cannot return until after stop() returns to JS.
        // The other background task and a dedicated root are parked.
        if(active)assert(wasm.gpui_worker_test(3)===0,"failed to release in-flight poll");
        await Promise.all([stopping,app.stop()]);
        if(active){
            const read=wasm.gpui_worker_read;
            assert(read(8)===4&&read(13)===33&&!read(0),"worker cleanup "+[read(0),read(8),read(13)]);
        }
        assert(!app.liveWorkers(),"worker leak");
        assert(app.liveHandles()===0,"leaked GPU handles");
        assert(!ime.isConnected,"IME not released");
        assert(![...document.fonts].some(face=>face.family==="GpuiTestFallback"||face.family.startsWith("gpui-feature-")),"font leak");
    }
}
async function clipboardTest(){
    const custom="web Image/JXL; example=value";
    const keys=["image/png","text/plain",custom,"text/html"];
    const visited=[];
    let bytes=[9];
    const item={types:keys,async getType(key){
        visited.push(key);
        return new Blob([key==="text/plain"?"text":new Uint8Array(key===custom?bytes:[42])]);
    }};
    async function read(){
        const result=[];
        const status=await clipboardEntries([item],["image/jxl","image/png"],()=>true,(_,entry)=>result.push(entry));
        assert(status===0 && result.length===2,"unexpected clipboard read");
        return result;
    }
    const [text,customImage]=await read();
    assert(text.text==="text" && customImage.text===custom && customImage.data[0]===9,"custom key or image order");
    assert(visited.join("|")==="text/plain|"+custom,"read unrequested clipboard formats");
    bytes=[];
    const [png]=await read();
    assert(png.text==="image/png" && png.data[0]===42,"empty clipboard image fallback");
}
// Probe each WebGL2 packet type independently of the demo layout.
async function glPackets(){
    const canvas=document.createElement("canvas");
    const renderer=createWebGL(canvas),gl=canvas.getContext("webgl2");
    const empty=new Uint8Array(),data=new Uint8Array(160);
    const f=new Float32Array(data.buffer),u=new Uint32Array(data.buffer);
    const rect=[0,0,32,16],red=[0,1,.5,1],blue=[2/3,1,.5,1];
    const packet=(op,n)=>renderer.command(op,0,0,0,0,0,empty,data.subarray(0,n));
    const begin=()=>{data.fill(0);assert(packet(63,0),"WebGL begin");};
    const end=()=>assert(packet(64,0),"WebGL error");
    function pixel(x,y){
        const out=new Uint8Array(4);
        gl.readPixels(x,15-y,1,1,gl.RGBA,gl.UNSIGNED_BYTE,out);
        return out;
    }
    try{
        renderer.command(62,0,0,0,32,16);
        assert(renderer.command(74,0)===gl.getParameter(gl.MAX_TEXTURE_SIZE),"WebGL texture limits");
        const adapterBytes=new Uint8Array(2048);
        const n=renderer.command(74,1,0,0,0,0,empty,empty,adapterBytes);
        assert(new TextDecoder().decode(adapterBytes.subarray(0,n))===gl.getParameter(gl.RENDERER)+"\0"+gl.getParameter(gl.VERSION),
            "WebGL adapter metadata");
        begin();
        f.set(rect,2);f.set(rect,6);
        u[10]=1;f[16]=90;f.set(red,17);f.set(blue,22);f[26]=1;
        packet(65,160);end();
        assert(pixel(1,8)[0]>230 && pixel(30,8)[2]>230,"gradient direction");
        begin();
        f.set(rect,2);f.set([0,0,16,16],10);f.set(red,14);f.set([0,0,24,16],18);
        packet(68,112);end();
        assert(pixel(4,4)[0]===255 && pixel(20,4)[3]===0,"shadow clipping");
        begin();
        f.set([0,7,32,2],2);f.set(rect,6);f.set(blue,10);
        packet(69,64);end();
        assert(pixel(10,7)[2]===255 && pixel(10,9)[3]===0,"underline geometry");
        begin();
        f.set(rect);f.set(rect,4);f.set(red,10);
        renderer.command(66,0,2,2,2,2,data.subarray(0,112),Uint8Array.of(0,255,255,0));end();
        assert(pixel(2,2)[3]===0 && pixel(2,3)[0]===255,"path tile coverage");
        begin();
        u[8]=1;u[9]=1;f[11]=.5;f.set(rect,12);f.set(rect,16);
        renderer.command(67,1,0,0,0,0,data.subarray(0,96),Uint8Array.of(60,100,240,255));end();
        const image=pixel(4,4);
        assert(image[0]===120 && image[1]===50 && image[2]===30 && Math.abs(image[3]-128)<2,"BGRA and opacity");

        // The mask removes the left half. The right half of the source
        // must stay in place, including interpolation at the new left edge.
        begin();
        u[8]=2;u[9]=1;f[11]=1;f.set(rect,12);f.set([16,2,16,12],16);
        renderer.command(67,1,0,0,0,0,data.subarray(0,96),Uint8Array.of(0,0,255,255,255,0,0,255));end();
        const crop=pixel(16,8);
        assert(pixel(15,8)[3]===0&&pixel(18,1)[3]===0&&pixel(30,8)[2]===255&&
            Math.abs(crop[0]-120)<=1&&Math.abs(crop[2]-135)<=1,"clipping changed image coordinates");
        // Quarter-turn a glyph. Both endpoints of the mask are at sample
        // centers and the right edge is outside the untransformed glyph.
        begin();
        u[8]=1;u[9]=1;f.set([0,0,16,12],10);f.set([15.5,4.5,3,9],14);
        f.set(red,18);f.set([0,-1,1,0,20,0],22);
        renderer.command(67,0,0,0,0,0,data.subarray(0,112),Uint8Array.of(255));end();
        assert(pixel(15,4)[0]===255&&pixel(18,13)[0]===255&&pixel(14,4)[3]===0&&
            pixel(19,8)[3]===0&&pixel(16,14)[3]===0,"transformed glyph clip distances");

        renderer.command(63,1,0,0,0,0,empty,empty);end();
        assert(pixel(12,6)[3]===255,"opaque window clears alpha");
        begin();
        f.set(rect,2);f.set(rect,6);f.set([0,1,.5,.5],12);f.set([2/3,1,.5,.5],28);
        f.fill(2,36,40);packet(65,160);end();
        const border=pixel(8,0);
        assert(Math.abs(border[0]-64)<=1&&Math.abs(border[2]-128)<=1&&Math.abs(border[3]-191)<=1,
            "translucent border composites over background");
        begin();
        u[1]=1;f.set(rect,2);f.set(rect,6);f.set(red,28);f.fill(2,36,40);
        packet(65,160);end();
        assert(pixel(2,0)[0]>250&&pixel(5,0)[3]===0&&pixel(9,0)[0]>250,"fitted dashed border period");
        begin();
        f[1]=2;f.set(rect,2);f.set(rect,10);f.set(red,14);f.set([8,2,16,12],18);
        packet(68,112);end();
        const penumbra=pixel(7,8)[3];
        assert(Math.abs(penumbra-102)<5&&pixel(4,8)[3]>5&&pixel(15,8)[3]>247,"Gaussian shadow profile");
        renderer.command(63,0,0,0,0,0,empty,empty);
        u[26]=1;packet(68,112);end();
        assert(Math.abs(pixel(7,8)[3]+penumbra-255)<=1&&pixel(15,8)[3]<8,"inset shadow complement");
        begin();
        f.set(rect,2);f.set(rect,6);f.set([0,0,1,.5],10);
        packet(69,64);end();
        assert(Math.abs(pixel(8,3)[3]-64)<=1,"underline shader opacity");
        begin();
        f.set(rect);f.set(rect,4);f.set(red,10);
        const paint=data.subarray(0,112),tiles=new Uint8Array(56);
        const info=new Uint32Array(tiles.buffer),coords=new Float32Array(tiles.buffer);
        info[2]=1;coords.set(rect,4);coords.set(rect,10);
        const curve=new Uint8Array(Float32Array.of(4.25,0,4.25,16,0,0,0,16,1,0).buffer);
        const paths=()=>{
            assert(renderer.command(72,0,0,0,0,0,empty,curve),"curve texture");
            assert(renderer.command(66,1,0,0,0,0,paint,tiles),"tile stream");end();
        };
        paths();
        assert(pixel(3,8)[3]===0&&Math.abs(pixel(4,8)[3]-191)<=1&&pixel(6,8)[3]===255,
            "dual-ray fractional path edge");
        renderer.command(63,0,0,0,0,0,empty,empty);info[3]=1;u[26]=1;paths();
        assert(pixel(3,8)[3]===255&&Math.abs(pixel(4,8)[3]-64)<=1&&pixel(6,8)[3]===0,
            "even-odd path with nonzero backdrop");
        renderer.command(63,0,0,0,0,0,empty,empty);info[3]=0;u[26]=0;f.set([6,2,20,10],4);paths();
        assert(pixel(5,8)[3]===0&&pixel(6,8)[3]===255&&pixel(25,11)[3]===255&&pixel(25,12)[3]===0,
            "path tile clip bounds");

        // Compare all pixels with ordered drawing. A translucent shadow is
        // between opaque rectangles, then a translucent foreground quad.
        // The closer opaque rectangle is clipped on every side.
        function overlap(scale){
            begin();
            if(scale){
                const depth=new Uint8Array(Float32Array.of(
                    13.5,1.5,8,13,...blue,2*scale,...rect,...red,scale
                ).buffer);
                assert(renderer.command(75,0,scale,0,0,0,empty,depth),"opaque depth pass");
            }
            f.set(rect,2);f.set(rect,6);f.set(red,12);
            assert(packet(65,160),"back rectangle");
            data.fill(0);
            f.set(rect,2);f.set(rect,10);f.set([1/3,1,.5,.5],14);f.set(rect,18);
            assert(packet(68,112),"between rectangles");
            const foreground=new Uint8Array(320);
            const records=new Float32Array(foreground.buffer);
            records.set([10,0,14,16],2);records.set([13.5,1.5,8,13],6);records.set(blue,12);
            records.set([6,0,24,16],42);records.set(rect,46);records.set([0,0,1,.5],52);
            assert(renderer.command(65,0,0,0,0,0,empty,foreground),"front rectangles");end();
            const pixels=new Uint8Array(32*16*4);
            gl.readPixels(0,0,32,16,gl.RGBA,gl.UNSIGNED_BYTE,pixels);
            return pixels;
        }
        const ordered=overlap(0),withDepth=overlap(.25);
        assert(renderer.stats.depthPasses===1,"depth pass did not execute");
        assert(withDepth.every((v,i)=>v===ordered[i]),"opaque pass changed ordered compositing");
        const front=pixel(14,8),clipped=pixel(11,8);
        assert(front[2]===255&&Math.abs(front[1]-128)<=1&&front[3]===255,"earlier shadow leaked through closer solid");
        assert(Math.abs(clipped[1]-192)<=1&&Math.abs(clipped[2]-128)<=1,"masked solid hid an earlier shadow");
        const lowPrecision=overlap(2**-24);
        assert(renderer.stats.depthPasses===1&&lowPrecision.every((v,i)=>v===ordered[i]),"depth precision fallback");
        begin();
        u[8]=1;u[9]=1;
        f.set(rect,10);f.set(rect,14);f.set(red,18);f.set([1,0,0,1,0,0],22);
        renderer.command(67,2,0,0,0,0,data.subarray(0,112),Uint8Array.of(0,0,255,0));end();
        assert(pixel(10,8)[0]===255,"subpixel fallback must use logical red coverage");

        // Two instances share a one-pixel atlas tile with transparent
        // neighbors. Magnification must clamp to the tile's texel centers.
        const gamma=new Uint8Array(Float32Array.of(.148,-.8946,1.476,-.3247).buffer);
        const header=new Uint8Array(Uint32Array.of(4,0,16,0,1,1,1,1).buffer);
        const sprites=new Uint8Array(224);
        for(let i=0;i<2;i++){
            const record=new Float32Array(sprites.buffer,i*112,28);
            sprites.set(header,i*112+8);
            record.set([i*16,0,16,16],10);record.set(rect,14);
            record.set([0,0,i,1],18);record.set([1,0,0,1,0,0],22);
        }
        function glyphs(generation,miss){
            assert(renderer.command(63,0,0,0,0,0,empty,gamma),"glyph begin");
            const update=bytes=>renderer.command(73,0,generation,0,4,4,header,bytes);
            assert(update(empty)===(miss?2:1),"atlas generation and residency");
            if(miss)assert(update(Uint8Array.of(128))===1,"glyph upload");
            const before=renderer.stats.draws;
            assert(renderer.command(67,0,0,0,0,0,sprites,empty),"sprite batch");end();
            assert(renderer.stats.draws===before+1,"one draw per shared texture");
            assert(Math.abs(pixel(0,0)[3]-119)<3&&Math.abs(pixel(31,15)[3]-177)<3,
                "dark and light glyph contrast, gamma and tile clamping");
        }
        glyphs(7,true);glyphs(7,false);glyphs(8,true);
        assert(renderer.stats.uploads===2&&renderer.stats.pages===1,"atlas upload count");
        const loss=gl.getExtension("WEBGL_lose_context");
        if(loss){
            let lost=false,restored=false;
            canvas.addEventListener("webglcontextlost",()=>{lost=true;},{once:true});
            canvas.addEventListener("gpui-redraw",()=>{restored=true;},{once:true});
            loss.loseContext();
            await until(()=>lost,()=>"WebGL context loss event missing");
            assert(packet(63,0)===0&&renderer.stats.pages===0,"lost context retained an atlas page");
            loss.restoreContext();
            await until(()=>restored,()=>"WebGL restore did not request redraw");
            glyphs(8,true);
            assert(renderer.stats.uploads===3,"restored atlas did not reupload tile");
        }
        begin();end();
        assert(renderer.stats.pages===0,"unused atlas retired");
    }finally{renderer.dispose();}
}
export async function check(){
    await glPackets();
    await clipboardTest();
    const receiver=document.createElement("textarea");
    document.body.append(receiver);
    try{
        receiver.focus();
        const focus=receiver.focus.bind(receiver);
        let focuses=0,blurs=0;
        receiver.focus=options=>{assert(options.preventScroll,"IME refocus could scroll");focuses++;focus(options);};
        receiver.addEventListener("blur",()=>blurs++);
        restartInput(receiver,true);
        assert(focuses===1&&blurs===0,"WebKit needs a direct refocus even on the active textarea");
        restartInput(receiver,false);
        assert(focuses===2&&blurs===1&&document.activeElement===receiver,"missing input restart");
    }finally{receiver.remove();}
    const point=predicted({timeStamp:5,clientX:1,clientY:11},[
        {timeStamp:5,clientX:3,clientY:7},{timeStamp:7,clientX:49,clientY:89},{timeStamp:20,clientX:31,clientY:71}
    ]);
    assert(point.x===21 && point.y===51,"pointer prediction cap");
    const lines=[],errors=[];
    window.addEventListener("error",e=>errors.push(e.message+(e.error?.stack||"")));
    window.addEventListener("unhandledrejection",e=>errors.push(String(e.reason)));
    try{
        const variants=new URLSearchParams(location.search).has("threads")?[false,true]:[false];
        if(variants.length===2)await workerFailure();
        for(const threads of variants){
            for(const backend of ["webgl2","webgpu"])lines.push(await run(backend,errors,threads));
        }
        if(variants.length===2)lines.push("worker TLS, timers, mailbox, dedicated tasks, 8 concurrent streams, abort, startup fallback and shutdown");
        await tick();
        assert(!errors.length,errors.join("\n"));
    }catch(err){
        throw Error(err.stack+"\n"+errors.join("\n"));
    }
    await fetch("/result",{method:"POST",body:"PASS "+lines.join(", ")+", contextual text at 3 scales, bidi, font loading, pointer, keyboard, UTF-16 composition and selection, resize, clipboard formats, fetch, URI image, timeout and shutdown"});
}
