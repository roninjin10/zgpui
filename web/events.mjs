// DOM bindings for the packet types in src/web/host.zig. Editor and
// pointer state are kept by Zig. Event strings never outlive dispatch.
const coarse = () => matchMedia("(pointer: coarse)").matches;
const dark = () => matchMedia("(prefers-color-scheme: dark)").matches;
const mods = e => +e.ctrlKey | (+e.altKey<<1) | (+e.shiftKey<<2) | (+e.metaKey<<3);
const active = () => !document.hidden && document.hasFocus();
// Preserve the text in event.key for input. Shortcuts use the key before
// Option/Alt composition, with layout-aware letters and US symbol pairs.
const symbols = {
    Backquote:"`~",Minus:"-_",Equal:"=+",BracketLeft:"[{",BracketRight:"]}",
    Backslash:"\\|",Semicolon:";:",Quote:["'",'"'],Comma:",<",Period:".>",Slash:"/?"
};
export function shortcutKey(e, mac) {
    const lower=e.key.toLowerCase();
    if(!e.altKey || (e.key!=="Dead" && ([...e.key].length!==1 || (!mac && e.key.codePointAt(0)<128))))return lower;
    if(e.keyCode>=65 && e.keyCode<=90)return String.fromCharCode(e.keyCode+32);
    if(/^Key[A-Z]$/.test(e.code) && (!e.keyCode || e.keyCode===229))return e.code.slice(3).toLowerCase();
    if(/^Digit[0-9]$/.test(e.code))return e.shiftKey?")!@#$%^&*("[Number(e.code[5])]:e.code[5];
    if(e.code==="Space")return "space";
    return Object.hasOwn(symbols,e.code)?symbols[e.code][+!!e.shiftKey]:lower;
}
export function keyboardPacket(e,apple) {
    const data=shortcutKey(e,apple);
    const flags=mods(e)|(+e.getModifierState("CapsLock")<<4)|(+e.repeat<<5)|(+e.isComposing<<6)
        |(+(data!==data.toUpperCase())<<7)|(+e.getModifierState("AltGraph")<<8);
    return {text:e.key,data,flags};
}
export function predicted(event,candidates){
    let closest=Infinity,best;
    for(const p of candidates){
        const lead=p.timeStamp-event.timeStamp;
        if(lead<=0 || Math.abs(lead-10)>=closest)continue;
        closest=Math.abs(lead-10);
        const scale=Math.min(1,10/lead);
        best={x:event.clientX+(p.clientX-event.clientX)*scale,y:event.clientY+(p.clientY-event.clientY)*scale};
    }
    return best;
}

// WebKit can restart a dismissed input session by refocusing the active
// element. Other engines require a blur first. Suppress activation events
// around the whole operation in the caller.
export function restartInput(element,ios){
    if(!ios && document.activeElement===element)element.blur();
    element.focus({preventScroll:true});
}

export function bindDOM(canvas,send) {
    const controller = new AbortController();
    const {signal} = controller;
    const listen = (target,type,fn,opts={}) => target?.addEventListener(type,fn,{...opts,signal});
    const initial = {height:canvas.style.height,width:canvas.style.width,cursor:document.body.style.cursor,
        touchAction:canvas.style.touchAction,tabindex:canvas.getAttribute("tabindex")};
    const ime = document.createElement("textarea");
    ime.setAttribute("aria-label","GPUI text input");
    ime.setAttribute("autocorrect","off");
    ime.setAttribute("autocapitalize","none");
    ime.setAttribute("autocomplete","off");
    ime.spellcheck = false;
    ime.inputMode = coarse() ? "none" : "text";
    ime.tabIndex = -1;
    ime.style.cssText = "pointer-events:none;position:fixed;opacity:0;left:0;top:0;width:1px;height:1px;padding:0;border:0;font:16px sans-serif;resize:none;overflow:hidden;";
    const probes = ["top","right","bottom","left"].map(edge => {
        const node=document.createElement("div");
        node.style.cssText="position:fixed;visibility:hidden;pointer-events:none;width:0;left:0;top:0;height:env(safe-area-inset-"+edge+",0px)";
        return node;
    });
    let heldLayout, suppressFocus=false, resizeObserver, savedHeight, syncTimer, restoreTimer, focusTimer, frame, attached=false;
    let deviceSize=null, dprQuery, lastDPR=0;
    const focus = () => { if (attached && document.activeElement!==ime) ime.focus({preventScroll:true}); };
    function dismissed(){
        const viewport=window.visualViewport;
        const config=document.querySelector('meta[name="viewport"]')?.content;
        if(!viewport || Math.abs(viewport.scale-1)>=.001 || /(?:^|,)\s*interactive-widget\s*=\s*overlays-content\s*(?:,|$)/i.test(config))return false;
        return (heldLayout??document.documentElement.clientHeight)-viewport.height<1;
    }
    function snapshot(out) {
        const rect=canvas.getBoundingClientRect(), viewport=window.visualViewport;
        const root=document.documentElement, dpr=devicePixelRatio || 1;
        const measured=deviceSize && lastDPR===dpr && deviceSize.cssW===rect.width && deviceSize.cssH===rect.height;
        new Float32Array(out.buffer,out.byteOffset,21).set([
            rect.left,rect.top,rect.width,rect.height,dpr,
            viewport?.offsetLeft||0,viewport?.offsetTop||0,viewport?.width??root.clientWidth,viewport?.height??root.clientHeight,
            root.clientWidth,root.clientHeight,...probes.map(n=>n.getBoundingClientRect().height),
            measured?deviceSize.width:Math.round(rect.width*dpr),measured?deviceSize.height:Math.round(rect.height*dpr),
            screen.width||1920,screen.height||1080,innerWidth,innerHeight
        ]);
        new DataView(out.buffer,out.byteOffset).setUint32(84,+active()|(+document.hidden<<1)|(+dark()<<2)|(+coarse()<<3)|(+!!document.fullscreenElement<<4)|(+!!measured<<5),true);
    }
    const dirty = () => { if (attached) send(3); };
    const sendMirror = (event,packet={}) => send(event,{...packet,text:ime.value,x:ime.selectionStart,y:ime.selectionEnd});
    function watchDpr() {
        dprQuery?.removeEventListener("change",watchDpr);
        dprQuery=matchMedia("(resolution: "+devicePixelRatio+"dppx)");
        listen(dprQuery,"change",watchDpr,{once:true});
        dirty();
    }
    function attach(apple) {
        if (attached) return 0;
        attached=true;
        document.body.append(ime,...probes);
        canvas.style.touchAction="none";
        canvas.tabIndex=0;
        const viewport=window.visualViewport;
        for(const target of [window,viewport]) for(const name of ["resize","scroll"]) listen(target,name,dirty,{passive:true});
        resizeObserver=new ResizeObserver(entries => {
            let resized=false;
            for(const entry of entries) if(entry.target===canvas){
                resized=true;
                const d=entry.devicePixelContentBoxSize?.[0];
                lastDPR=devicePixelRatio;
                deviceSize=d && {width:d.inlineSize,height:d.blockSize,cssW:entry.contentRect.width,cssH:entry.contentRect.height};
            }
            if(attached)send(3,{flags:+resized});
        });
        try { resizeObserver.observe(canvas,{box:"device-pixel-content-box"}); }
        catch { resizeObserver.observe(canvas); }
        for(const probe of probes)resizeObserver.observe(probe);
        watchDpr();
        listen(matchMedia("(prefers-color-scheme: dark)"),"change",()=>send(6,{flags:+dark()}));
        listen(document,"fullscreenchange",()=>send(7,{flags:+!!document.fullscreenElement}));
        const activation=()=>{if(!suppressFocus)send(4,{flags:+active()});};
        for(const name of ["focus","blur"])listen(window,name,activation);
        listen(document,"visibilitychange",()=>{send(5,{flags:+!document.hidden});activation();});
        for(const name of ["pointermove","pointerdown","wheel"])listen(window,name,()=>send(10),{passive:true,capture:true});
        for (const [name,code] of Object.entries({pointerdown:20,pointerup:21,pointermove:22,pointerleave:23,pointercancel:24,pointerenter:28})) {
            listen(canvas,name,e=>{
                if(code===20)try{canvas.setPointerCapture(e.pointerId);}catch{}
                const r=canvas.getBoundingClientRect();
                const touch=e.pointerType==="touch";
                let flags=mods(e)|(touch?32:0)|((Math.max(0,e.button)&255)<<8);
                let w=0,h=0;
                if(touch && code===20 && dismissed())flags|=128;
                if(touch && code===22){
                    try{
                        const prediction=predicted(e,e.getPredictedEvents?.()??[]);
                        if(prediction){w=prediction.x-r.left;h=prediction.y-r.top;flags|=64;}
                    }catch{/* Prediction is optional. */}
                }
                const handled=send(code,{id:e.pointerId,flags,x:e.clientX-r.left,y:e.clientY-r.top,w,h,time:e.timeStamp,
                    extra:viewport?viewport.height*viewport.scale:0});
                if(handled && e.cancelable)e.preventDefault();
            },{passive:false});
        }
        listen(canvas,"gpui-redraw",()=>send(11));
        listen(canvas,"touchend",e=>{if(e.cancelable)e.preventDefault();send(29);},{passive:false});
        listen(canvas,"wheel",e=>{
            e.preventDefault();
            const r=canvas.getBoundingClientRect();
            send(25,{id:e.deltaMode,flags:mods(e),x:e.clientX-r.left,y:e.clientY-r.top,w:e.deltaX,h:e.deltaY});
        },{passive:false});
        for(const name of ["contextmenu","dragover","drop"])listen(canvas,name,e=>e.preventDefault());
        for(const name of ["keydown","keyup"])listen(ime,name,e=>{
            if(send(name==="keydown"?26:27,keyboardPacket(e,apple)))e.preventDefault();
        });
        listen(canvas,"focus",focus);
        listen(ime,"compositionstart",()=>send(43));
        listen(ime,"compositionupdate",e=>send(44,{text:e.data??""}));
        listen(ime,"compositionend",e=>sendMirror(45,{data:e.data??""}));
        listen(ime,"input",e=>sendMirror(40,{flags:e.isComposing?64:0}));
        listen(ime,"beforeinput",e=>{if(!e.isComposing && send(41,{text:e.inputType}))e.preventDefault();});
        listen(document,"selectionchange",()=>{if(document.activeElement===ime)sendMirror(42);});
        listen(ime,"paste",e=>{
            const data=e.clipboardData;
            if(!data)return;
            const text=data.getData("text/plain");
            const files=Array.from(data.files).filter(file=>file.type.startsWith("image/"));
            if(!files.length && !text)return;
            e.preventDefault();
            const apply=images=>{
                if(!attached)return;
                if(text)send(46,{text:"text/plain",data:text});
                for(const result of images)if(result.status==="fulfilled")send(46,result.value);
                send(46,{flags:1});
            };
            if(!files.length)apply([]);
            else Promise.allSettled(files.map(async file=>({text:file.type,data:new Uint8Array(await file.arrayBuffer())}))).then(apply);
        });
        focus();
        return 1;
    }
    function dispose() {
        if(!attached)return;
        attached=false;
        controller.abort();
        resizeObserver?.disconnect();
        clearTimeout(syncTimer);clearTimeout(restoreTimer);clearTimeout(focusTimer);cancelAnimationFrame(frame);
        ime.remove();for(const probe of probes)probe.remove();
        canvas.style.height=initial.height;canvas.style.width=initial.width;
        canvas.style.touchAction=initial.touchAction;document.body.style.cursor=initial.cursor;
        if(initial.tabindex===null)canvas.removeAttribute("tabindex");else canvas.setAttribute("tabindex",initial.tabindex);
    }
    function command(op,{flags,x,y,w,h,text,data,out}) {
        switch(op) {
        case 5: snapshot(out);break;
        case 6:return attach(!!(flags&1));
        case 7:dispose();break;
        case 8:frame=requestAnimationFrame(time=>{if(attached)send(2,{time});});break;
        case 9:
            canvas.style.width=w+"px";
            if(savedHeight===undefined)canvas.style.height=h+"px";else savedHeight=h+"px";
            break;
        case 10:focus();break;
        case 12:
            if(document.fullscreenElement)document.exitFullscreen().catch(console.warn);
            else if(canvas.requestFullscreen)canvas.requestFullscreen().catch(console.warn);
            else return 0;
            break;
        case 14:document.body.style.cursor=text;break;
        case 23:
            if(savedHeight===undefined){savedHeight=canvas.style.height;heldLayout=document.documentElement.clientHeight;}
            canvas.style.height=h+"px";break;
        case 24:
            clearTimeout(restoreTimer);
            if(flags)restoreTimer=setTimeout(dirty,1000);
            else if(savedHeight!==undefined){canvas.style.height=savedHeight;savedHeight=heldLayout=undefined;}
            break;
        case 30:
            if(flags===1){
                const restart=ime.inputMode!=="text" || document.activeElement!==ime || dismissed();
                ime.readOnly=false;ime.inputMode="text";
                if(restart){
                    const ios=/iPhone|iPad|iPod/.test(navigator.userAgent) || (/Mac/.test(navigator.platform) && navigator.maxTouchPoints>1);
                    suppressFocus=true;
                    try{restartInput(ime,ios);}finally{suppressFocus=false;}
                    clearTimeout(focusTimer);
                    focusTimer=setTimeout(()=>{if(attached)send(4,{flags:+active()});},0);
                }
            }else if(flags===2){
                ime.inputMode="none";clearTimeout(focusTimer);
                suppressFocus=true;
                try{ime.blur();}finally{suppressFocus=false;}
                focusTimer=setTimeout(()=>{
                    if(!attached||!active()||ime.inputMode!=="none")return;
                    suppressFocus=true;
                    try{focus();}finally{suppressFocus=false;}
                },0);
            }else if(flags===3){ime.readOnly=false;focus();}
            else if(flags===4)ime.readOnly=true;
            else if(flags===6)ime.inputMode="none";
            else if(flags===5){
                const r=canvas.getBoundingClientRect();
                ime.style.left=Math.min(innerWidth-1,Math.max(0,x+r.left))+"px";
                ime.style.top=Math.min(innerHeight-1,Math.max(0,y+r.top))+"px";
            }
            break;
        case 31:
            ime.setAttribute("autocorrect",flags&1?"on":"off");
            ime.autocapitalize=text==="none"?"off":text;ime.spellcheck=!!(flags&2);
            ime.autocomplete=flags&2?"on":"off";
            if(data)ime.setAttribute("enterkeyhint",data);else ime.removeAttribute("enterkeyhint");
            break;
        case 32:
            if(!flags && ime.value!==text)ime.value=text;
            if(ime.selectionStart!==x||ime.selectionEnd!==y)ime.setSelectionRange(x,y);
            if(out.byteLength===8)new Uint32Array(out.buffer,out.byteOffset,2).set([ime.selectionStart,ime.selectionEnd]);
            break;
        case 33:
            if(syncTimer===undefined)syncTimer=setTimeout(()=>{syncTimer=undefined;if(attached)sendMirror(47);},0);
            break;
        default:return 0;
        }
        return 1;
    }
    return {ime,command,dispose};
}
