// End-to-end test of the example. Read the canvas in the frame callback
// before presentation invalidates the current WebGPU / WebGL surface.
import {createWebGL} from "./webgl.mjs";
import {predicted} from "./events.mjs";
import {start,clipboardEntries} from "./host.mjs";
function assert(ok,reason){if(!ok)throw Error(reason);}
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
    let navy=0,white=0,mint=0,purple=0;
    for(let i=0;i<rgba.length;i+=4){
        const r=rgba[i],g=rgba[i+1],b=rgba[i+2];
        if(r===23&&g===34&&b===56)navy++;
        if(r>220&&g>220&&b>220)white++;
        if(r===131&&g===228&&b===182)mint++;
        if(r===176&&g===181&&b===255)purple++;
    }
    return {navy,white,mint,purple,width:w,height:h,first:rgba.slice(0,4).join()};
}
function checkShape(wasm){
    const encoder=new TextEncoder();
    const ref=document.createElement("canvas");
    ref.width=2048;ref.height=256;
    const ctx=ref.getContext("2d",{willReadFrequently:true});
    function layout(value,scale){
        const bytes=encoder.encode(value);
        const n=bytes.length,outBytes=4*(4+3*n);
        const ptr=wasm.gpui_allocate(n),out=wasm.gpui_allocate(outBytes);
        try{
            new Uint8Array(wasm.memory.buffer,ptr,n).set(bytes);
            const count=wasm.gpui_shape(ptr,n,scale,out);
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
    for(const value of ["AVATAR","office","العربية","שלום","Ág","abc אבג xyz"]){
        for(const scale of [1,1.5,2]){
            const line=layout(value,scale);
            font(1);
            const m=ctx.measureText(value);
            const detail=value+" @"+scale+" "+JSON.stringify(line);
            assert(Math.abs(m.width-line.width)<.05,"wrong contextual advance "+m.width+" "+detail);
            assert(line.ascent>20 && line.descent>2,"bad line metrics "+detail);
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
    const emoji=layout("X👩‍💻Y",1).glyphs;
    assert(emoji.length===3 && emoji[1].color && emoji[2].index===12,"ZWJ fallback grapheme");
}
async function checkFonts(wasm){
    for(const style of ["Regular","Bold"]){
        const bytes=new Uint8Array(await (await fetch("/font/"+style)).arrayBuffer());
        const ptr=wasm.gpui_allocate(bytes.length);
        try{
            new Uint8Array(wasm.memory.buffer,ptr,bytes.length).set(bytes);
            assert(wasm.gpui_add_font(ptr,bytes.length)===0,"font rejected "+style);
        }finally{wasm.gpui_release(ptr,bytes.length);}
    }
    await document.fonts.ready;
    const entries=[...document.fonts].filter(face=>face.family==="GpuiTestFallback");
    await Promise.all(entries.map(face=>face.loaded));
    assert(entries.map(face=>face.weight).sort().join()==="400,700","missing browser font styles");
}
async function run(backend,errors){
    const snapshots=[],events=new Set();
    const canvas=document.createElement("canvas");
    document.querySelector("canvas").replaceWith(canvas);
    const app=await start({backend,canvas,onFrame:surface=>snapshots.push(counts(surface)),
        onEvent:code=>events.add(code),onLog:(level,msg)=>{if(level<=1)errors.push(msg);}});
    const wasm=app.exports;
    app.device?.addEventListener("uncapturederror",e=>errors.push(e.error.message));
    const state=()=>JSON.stringify({backend,events:[...events],renders:wasm.gpui_renders(),clicks:wasm.gpui_count(),frames:snapshots.length,
        first:snapshots[0],last:snapshots.at(-1),errors});
    const {ime}=app;
    try{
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
            const value=len?new TextDecoder().decode(new Uint8Array(wasm.memory.buffer,wasm.gpui_field(0),len)):"";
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
        for(const [mode,status] of [[0,200],[1,408]]){
            const code=wasm.gpui_fetch(mode);assert(code===0,"failed to begin fetch "+code);
            let result;
            await until(()=>!!(result=wasm.gpui_poll()),()=> "pending fetch "+state());
            assert(result===status,"fetch returned "+result+" expected "+status+" "+state());
        }
        // Stop with an active request to cover cancellation and stale callbacks.
        assert(wasm.gpui_fetch(2)===0,"failed to start pending request");
        await tick();
        if(app.device)await app.device.queue.onSubmittedWorkDone();
        assert(!errors.length,errors.join("\n"));
        return backend+" verified "+snapshots.length+" frames, "+snapshots[0].white+" text pixels";
    }finally{
        app.stop();
        assert(app.liveHandles()===0,"leaked GPU handles");
        assert(!ime.isConnected,"IME not released");
        assert(![...document.fonts].some(face=>face.family==="GpuiTestFallback"),"font leak");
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
function glPackets(){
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
        renderer.command(62,0,0,0,32,16);begin();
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
    }finally{renderer.dispose();}
}
export async function check(){
    glPackets();
    await clipboardTest();
    const point=predicted({timeStamp:5,clientX:1,clientY:11},[
        {timeStamp:5,clientX:3,clientY:7},{timeStamp:7,clientX:49,clientY:89},{timeStamp:20,clientX:31,clientY:71}
    ]);
    assert(point.x===21 && point.y===51,"pointer prediction cap");
    const lines=[],errors=[];
    window.addEventListener("error",e=>errors.push(e.message+(e.error?.stack||"")));
    window.addEventListener("unhandledrejection",e=>errors.push(String(e.reason)));
    try{
        for(const backend of ["webgl2","webgpu"])lines.push(await run(backend,errors));
        await tick();
        assert(!errors.length,errors.join("\n"));
    }catch(err){
        throw Error(err.stack+"\n"+errors.join("\n"));
    }
    await fetch("/result",{method:"POST",body:"PASS "+lines.join(", ")+", contextual text at 3 scales, bidi, font loading, pointer, keyboard, UTF-16 composition and selection, resize, clipboard formats, fetch, timeout and shutdown"});
}
