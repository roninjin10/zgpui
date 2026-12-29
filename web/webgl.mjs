// WebGL2 fallback. All records match the asserted offsets in scene/paint.zig.
// A single program and a reusable tile texture serve every batch.
const vertex=`#version 300 es
precision highp float;
uniform vec2 viewport;
uniform vec4 bounds,linear;
uniform vec2 offset;
out vec2 pos,uv;
void main(){
    uv=vec2(gl_VertexID&1,gl_VertexID>>1);
    vec2 v=bounds.xy+uv*bounds.zw;
    pos=vec2(dot(v,linear.xy),dot(v,linear.zw))+offset;
    gl_Position=vec4((pos/viewport*2.-1.)*vec2(1.,-1.),0.,1.);
}`;
const fragment=`#version 300 es
precision highp float;
precision highp int;
in vec2 pos,uv;
out vec4 result;
uniform int kind,fillType,option,space;
uniform vec4 bounds,mask,shape,radii,innerRadii,edges,color,border,c0,c1;
uniform vec3 params;
uniform sampler2D tile;
float sat(float x){return clamp(x,0.,1.);}
vec4 rgba(vec4 h){
    vec3 s=clamp(abs(mod(6.*h.x+vec3(0.,4.,2.),6.)-3.)-1.,0.,1.);
    return vec4(h.z+(s-.5)*(1.-abs(2.*h.z-1.))*h.y,h.a);
}
float radius(vec2 v,vec4 r){return v.y<0.?(v.x<0.?r.x:r.y):(v.x<0.?r.w:r.z);}
float sdf(vec4 b,vec4 r){
    vec2 q=b.zw*.5,v=pos-b.xy-q;
    float rad=radius(v,r);
    vec2 d=abs(v)-q+rad;
    return length(max(d,vec2(0.)))+min(0.,max(d.x,d.y))-rad;
}
float coverage(vec4 b,vec4 r){return sat(.5-sdf(b,r));}
vec3 lab(vec3 c){
    c=mix(c/12.92,pow((c+.055)/1.055,vec3(2.4)),greaterThan(c,vec3(.04045)));
    vec3 lms=pow(max(vec3(0.),c*mat3(.41222147,.53633254,.05144599,.2119035,.68069955,.10739696,.08830246,.28171884,.6299787)),vec3(1./3.));
    return lms*mat3(.21045426,.79361779,-.00407205,1.9779985,-2.4285922,.4505937,.02590404,.78277177,-.80867577);
}
vec3 srgb(vec3 c){
    vec3 lms=c*mat3(1.,.39633778,.21580376,1.,-.10556135,-.06385417,1.,-.08948418,-1.29148555);
    vec3 v=max(vec3(0.),lms*lms*lms*mat3(4.0767417,-3.3077116,.23096994,-1.268438,2.6097574,-.3413194,-.00419609,-.70341861,1.7076147));
    return mix(v*12.92,1.055*pow(v,vec3(1./2.4))-.055,greaterThan(v,vec3(.0031308)));
}
vec4 background(){
    vec2 p=pos-shape.xy;
    vec4 c=rgba(color);
    if(fillType==1){
        float angle=radians(params.x-90.);
        vec2 axis=vec2(cos(angle),sin(angle));
        float progress=.5+dot(p-.5*shape.zw,axis)/max(.0001,dot(abs(axis),shape.zw));
        float t=params.z<=params.y?step(params.y,progress):sat((progress-params.y)/(params.z-params.y));
        vec4 a=rgba(c0),b=rgba(c1);
        c=mix(a,b,t);
        if(space==1)c.rgb=srgb(mix(lab(a.rgb),lab(b.rgb),t));
    }else if(fillType==2){
        float thick=params.x/65535./255.,period=thick+mod(params.x,65535.)/255.;
        float stripe=mod(p.x+p.y,max(period,.0001));
        c.a*=sat(.5+(.5*thick-min(stripe,period-stripe))*.70710678);
    }else if(fillType==3){
        vec2 cell=floor(p/max(.0001,params.x));
        c.a*=mod(cell.x+cell.y,2.);
    }
    return c;
}
vec4 quad(){
    vec4 c=background();
    if(any(greaterThan(edges,vec4(0.)))){
        vec4 inner=vec4(bounds.xy+edges.wx,bounds.zw-edges.wy-edges.xz);
        vec4 r=max(vec4(0.),radii-.5*(edges+edges.wxyz));
        float a=1.-coverage(inner,r);
        if(option!=0){
            vec2 v=pos-bounds.xy;
            vec2 e=min(v,bounds.zw-v);
            float width=e.x<e.y?(v.x<.5*bounds.z?edges.w:edges.y):(v.y<.5*bounds.w?edges.x:edges.z);
            float t=e.x<e.y?v.y:v.x;
            a*=sat(.5+1.5*width-abs(mod(t,max(.01,6.*width))-3.*width));
        }
        c=mix(c,rgba(border),a);
    }
    c.a*=coverage(bounds,radii);
    return c;
}
vec4 shadow(){
    vec4 c=rgba(color);
    float d=sdf(shape,innerRadii);
    float a=params.x==0.?sat(.5-d):.5-.5*tanh(1.6*d/params.x);
    c.a*=option==0?a:(1.-a)*coverage(bounds,radii);
    return c;
}
vec4 line(){
    vec4 c=rgba(color);
    if(option!=0){
        vec2 st=(pos-bounds.xy)/bounds.w-vec2(0.,.5);
        float f=6.2831853*params.y/bounds.w,amp=params.y*.8/bounds.w;
        float y=amp*sin(st.x*f),dy=amp*f*cos(st.x*f);
        c.a*=sat(.5+.5*params.x-abs(st.y-y)*bounds.w/sqrt(1.+dy*dy));
    }
    return c;
}
void main(){
    if(any(lessThan(pos,mask.xy))||any(greaterThanEqual(pos,mask.xy+mask.zw)))discard;
    if(kind==0)result=quad();
    else if(kind==1)result=shadow();
    else if(kind==2)result=line();
    else{
        vec4 value=texture(tile,uv);
        if(kind==3){
            result=background();
            result.a*=value.r;
        }else if(kind==4){
            result=rgba(color);
            result.a*=value.r;
        }else if(kind==5){
            result=value.bgra;
            if(option!=0)result.rgb=vec3(dot(result.rgb,vec3(.2126,.7152,.0722)));
            result.a*=params.x*coverage(bounds,radii);
        }else{
            result=rgba(color);
            result.a*=dot(value.rgb,vec3(1./3.));
        }
    }
    result.rgb*=result.a;
}`;

export function createWebGL(canvas){
    const gl=canvas.getContext("webgl2",{alpha:true,antialias:false,premultipliedAlpha:true,depth:false,stencil:false});
    if(!gl)throw Error("WebGL2 unavailable");
    let program,texture,locations,closed=false;
    function configure(){
        program=gl.createProgram();
        for(const [type,code] of [[gl.VERTEX_SHADER,vertex],[gl.FRAGMENT_SHADER,fragment]]){
            const shader=gl.createShader(type);
            gl.shaderSource(shader,code);gl.compileShader(shader);
            if(!gl.getShaderParameter(shader,gl.COMPILE_STATUS)){
                const message=gl.getShaderInfoLog(shader);
                gl.deleteShader(shader);gl.deleteProgram(program);throw Error(message);
            }
            gl.attachShader(program,shader);gl.deleteShader(shader);
        }
        gl.linkProgram(program);
        if(!gl.getProgramParameter(program,gl.LINK_STATUS)){
            const message=gl.getProgramInfoLog(program);
            gl.deleteProgram(program);throw Error(message);
        }
        gl.useProgram(program);
        locations={};
        for(const key of ["viewport","linear","offset","kind","fillType","option","space","bounds","mask","shape","radii","innerRadii","edges","color","border","c0","c1","params"]){
            locations[key]=gl.getUniformLocation(program,key);
        }
        gl.enable(gl.BLEND);gl.blendFunc(gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
        gl.pixelStorei(gl.UNPACK_ALIGNMENT,1);
        texture=gl.createTexture();gl.bindTexture(gl.TEXTURE_2D,texture);
        for(const key of [gl.TEXTURE_WRAP_S,gl.TEXTURE_WRAP_T])gl.texParameteri(gl.TEXTURE_2D,key,gl.CLAMP_TO_EDGE);
        for(const key of [gl.TEXTURE_MIN_FILTER,gl.TEXTURE_MAG_FILTER])gl.texParameteri(gl.TEXTURE_2D,key,gl.LINEAR);
        gl.texImage2D(gl.TEXTURE_2D,0,gl.R8,1,1,0,gl.RED,gl.UNSIGNED_BYTE,null);
    }
    configure();
    function lost(e){e.preventDefault();}
    function restored(){if(!closed){configure();canvas.dispatchEvent(new Event("gpui-redraw"));}}
    canvas.addEventListener("webglcontextlost",lost);canvas.addEventListener("webglcontextrestored",restored);
    function dispose(){
        if(closed)return;
        closed=true;
        canvas.removeEventListener("webglcontextlost",lost);canvas.removeEventListener("webglcontextrestored",restored);
        gl.deleteTexture(texture);gl.deleteProgram(program);
    }
    function upload(w,h,data,alpha){
        gl.texImage2D(gl.TEXTURE_2D,0,alpha?gl.R8:gl.RGBA8,w,h,0,alpha?gl.RED:gl.RGBA,gl.UNSIGNED_BYTE,data);
    }
    function command(op,flags,x,y,w,h,t,d){
        const u=locations;
        if(op===62){
            if(canvas.width!==w)canvas.width=w;
            if(canvas.height!==h)canvas.height=h;
            return 1;
        }
        if(gl.isContextLost())return 0;
        if(op===63){
            gl.viewport(0,0,canvas.width,canvas.height);
            gl.uniform2f(u.viewport,canvas.width,canvas.height);
            gl.clearColor(0,0,0,0);gl.clear(gl.COLOR_BUFFER_BIT);return 1;
        }
        if(op===64)return +(gl.getError()===gl.NO_ERROR);
        const record=t.length?t:d;
        const f=new Float32Array(record.buffer,record.byteOffset,record.length/4);
        const words=new Uint32Array(record.buffer,record.byteOffset,record.length/4);
        let start=0;
        const put=(name,i)=>gl.uniform4fv(u[name],f,start+i,4);
        function fill(i){
            gl.uniform1i(u.fillType,words[start+i]);gl.uniform1i(u.space,words[start+i+1]);
            put("color",i+2);put("c0",i+7);put("c1",i+12);
            gl.uniform3f(u.params,f[start+i+6],f[start+i+11],f[start+i+16]);
        }
        const stride=op===65?40:op===68?28:op===69?16:f.length;
        gl.uniform4f(u.linear,1,0,0,1);gl.uniform2f(u.offset,0,0);
        for(;start<f.length;start+=stride){
            switch(op){
            case 65:
                gl.uniform1i(u.kind,0);put("bounds",2);put("mask",6);put("shape",2);
                fill(10);put("border",28);put("radii",32);put("edges",36);gl.uniform1i(u.option,words[start+1]);
                break;
            case 68:
                gl.uniform1i(u.kind,1);put("bounds",2);put("radii",6);put("mask",10);
                put("color",14);put("shape",18);put("innerRadii",22);
                gl.uniform1i(u.option,words[start+26]);gl.uniform3f(u.params,f[start+1],0,0);break;
            case 69:
                gl.uniform1i(u.kind,2);put("bounds",2);put("mask",6);put("color",10);
                gl.uniform1i(u.option,words[start+15]);gl.uniform3f(u.params,f[start+14],f[start+1],0);break;
            case 66:
                gl.uniform1i(u.kind,3);gl.uniform4f(u.bounds,x,y,w,h);put("shape",0);put("mask",4);
                fill(8);upload(w,h,d,true);break;
            case 67:
                gl.uniform1i(u.kind,4+flags);
                if(flags===1){
                    gl.uniform1i(u.option,words[10]);gl.uniform3f(u.params,f[11],0,0);
                    put("bounds",12);put("mask",16);put("radii",20);
                }else{
                    put("bounds",10);put("mask",14);put("color",18);put("linear",22);
                    gl.uniform2f(u.offset,f[26],f[27]);
                }
                upload(words[8],words[9],d,flags===0);break;
            default:return 0;
            }
            gl.drawArrays(gl.TRIANGLE_STRIP,0,4);
        }
        return 1;
    }
    return {command,dispose};
}
