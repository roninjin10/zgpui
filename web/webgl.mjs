// WebGL2 translation of GPUI shaders.wgsl (zed-industries/gpui 8033604).
// Integer attributes keep all bits of the checked scene/paint.zig records,
// including flags, float bit patterns and u32 atlas offsets. A draw consumes
// one contiguous batch. The largest instance is a 160-byte quad (10 slots).
const vertex=`#version 300 es
precision highp float;
precision highp int;
layout(location=0) in vec2 corner;
layout(location=1) in uvec4 r0;
layout(location=2) in uvec4 r1;
layout(location=3) in uvec4 r2;
layout(location=4) in uvec4 r3;
layout(location=5) in uvec4 r4;
layout(location=6) in uvec4 r5;
layout(location=7) in uvec4 r6;
layout(location=8) in uvec4 r7;
layout(location=9) in uvec4 r8;
layout(location=10) in uvec4 r9;
uniform vec2 viewport;
uniform int kind;
uniform vec4 legacyBounds;
uniform uvec4 paint[7];
uniform float depthStep,quadCursor;
flat out uvec4 data[10];
out vec2 uv;
void main(){
    data[0]=r0; data[1]=r1; data[2]=r2; data[3]=r3; data[4]=r4; data[5]=r5; data[6]=r6; data[7]=r7; data[8]=r8; data[9]=r9;
    uv=corner;
    vec2 v;
    if(kind==8){
        // Pre-clipped by the depth pass builder.
        vec4 rect=uintBitsToFloat(r0);
        v=rect.xy+corner*rect.zw;
    }else if(kind==4||kind==6){
        vec4 rect=uintBitsToFloat(uvec4(r2.zw,r3.xy));
        vec4 m=uintBitsToFloat(uvec4(r5.zw,r6.xy));
        vec2 p=rect.xy+corner*rect.zw;
        v=vec2(dot(p,m.xy),dot(p,m.zw))+uintBitsToFloat(r6.zw);
    }else if(kind==7){
        vec4 tileBox=uintBitsToFloat(r1);
        vec4 clip=uintBitsToFloat(paint[1]);
        vec2 lo=clamp(tileBox.xy,clip.xy,clip.xy+clip.zw);
        vec2 hi=clamp(tileBox.zw,lo,clip.xy+clip.zw);
        v=mix(lo,hi,corner);
    }else{
        // Clip in device space before rasterization, retaining the original
        // bounds for gradients, shadows, waves, texture coordinates and SDFs.
        vec4 rect=uintBitsToFloat(uvec4(r0.zw,r1.xy));
        vec4 clip=uintBitsToFloat(uvec4(r1.zw,r2.xy));
        if(kind==1)clip=uintBitsToFloat(uvec4(r2.zw,r3.xy));
        if(kind==3){rect=legacyBounds;clip=uintBitsToFloat(r1);}
        if(kind==5){rect=uintBitsToFloat(r3);clip=uintBitsToFloat(r4);}
        vec2 lo=max(rect.xy,clip.xy);
        vec2 hi=min(rect.xy+rect.zw,clip.xy+clip.zw);
        v=lo+corner*max(hi-lo,vec2(0.));
        if(kind==3||kind==5)uv=(v-rect.xy)/max(rect.zw,vec2(1e-8));
    }
    float depth=0.;
    if(kind==8)depth=uintBitsToFloat(r2.x);
    else if(depthStep>0.){
        // Solids are already present, clipped and in front-to-back order.
        // Each non-quad batch lies just in front of the preceding quad.
        if(kind==0&&r2.z==0u&&uintBitsToFloat(r3.w)>=1.&&
           all(equal(uintBitsToFloat(r8),vec4(0.)))&&all(equal(uintBitsToFloat(r9),vec4(0.)))){
            gl_Position=vec4(0.,0.,0.,1.);
            return;
        }
        depth=(quadCursor+1.+(kind==0?float(gl_InstanceID):0.))*depthStep;
    }
    gl_Position=vec4((v/viewport*2.-1.)*vec2(1.,-1.),2.*depth-1.,1.);
}`;
const fragment=`#version 300 es
precision highp float;
precision highp int;
flat in uvec4 data[10];
in vec2 uv;
out vec4 result;
uniform vec2 viewport;
uniform int kind;
uniform uvec4 paint[7];
uniform vec4 gammaRatios;
uniform highp sampler2D tile;
uniform highp sampler2D curves;
vec2 pos;
int fillType,option,space;
vec4 bounds,shape,radii,innerRadii,edges,color,border,c0,c1;
vec3 params;
uint word(int i){return data[i/4][i%4];}
float scalar(int i){return uintBitsToFloat(word(i));}
vec4 field(int i){return vec4(scalar(i),scalar(i+1),scalar(i+2),scalar(i+3));}
void prepareFill(int i){
    fillType=int(word(i));space=int(word(i+1));
    color=field(i+2);c0=field(i+7);c1=field(i+12);
    params=vec3(scalar(i+6),scalar(i+11),scalar(i+16));
}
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
        float angle=radians(mod(params.x,360.)-90.);
        vec2 axis=vec2(cos(angle),sin(angle));
        float progress=.5+dot(p-.5*shape.zw,axis)/max(.0001,dot(abs(axis),shape.zw));
        float t=params.z<=params.y?step(params.y,progress):sat((progress-params.y)/(params.z-params.y));
        vec4 a=rgba(c0),b=rgba(c1);
        c=mix(a,b,t);
        if(space==1)c.rgb=srgb(mix(lab(a.rgb),lab(b.rgb),t));
        ivec2 cell=ivec2(pos)&ivec2(3);
        int z=cell.x^cell.y;
        int threshold=((z&1)<<3)|((cell.y&1)<<2)|(z&2)|((cell.y&2)>>1);
        float noise=((float(threshold)+.5)/8.-1.)/255.;
        c+=vec4(1.,1.,1.,1.5)*noise;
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
// A period is two local border widths of paint and one of gap.
// On rounded shapes dash phase is continuous along all four sides and arcs.
float velocity(float w){return w<=0.?0.:1./(3.*w);}
float cornerSpeed(float a,float b){return a==0.||b==0.?max(a,b):min(a,b);}
float dash(vec2 p,vec2 side,vec2 arc,float r){
    bool square=all(equal(radii,vec4(0.)));
    bool horizontal=arc.x<arc.y;
    float speed,t,total;
    if(square){
        speed=velocity(horizontal?max(edges.x,edges.z):max(edges.y,edges.w));
        t=(horizontal?p.x:p.y)*speed;
        total=(horizontal?bounds.z:bounds.w)*speed-2./3.;
    }else{
        vec4 v=vec4(velocity(edges.x),velocity(edges.y),velocity(edges.z),velocity(edges.w));
        vec4 lengths=(bounds.zwzw-radii-radii.yzwx)*v;
        vec4 cv=vec4(cornerSpeed(v.x,v.y),cornerSpeed(v.y,v.z),
                     cornerSpeed(v.z,v.w),cornerSpeed(v.w,v.x));
        vec4 arcs=radii.yzwx*1.5707963*cv;
        float right=lengths.x+arcs.x,br=right+lengths.y;
        float bottom=br+arcs.y,bl=bottom+lengths.z;
        float left=bl+arcs.z,tl=left+lengths.w;
        total=tl+arcs.w;
        if(arc.x>=0.&&arc.y>=0.){
            float angle=arc.x==0.?1.5707963:atan(arc.y,arc.x);
            if(side.x>=0.){
                if(side.y<0.){speed=cv.x;t=right-angle*r*speed;}
                else{speed=cv.y;t=br+angle*r*speed;}
            }else if(side.y>=0.){speed=cv.z;t=left-angle*r*speed;}
            else{speed=cv.w;t=tl+angle*r*speed;}
        }else if(horizontal){
            if(side.y<0.){speed=v.x;t=(p.x-radii.x)*speed;}
            else{speed=v.z;t=bl-(p.x-radii.w)*speed;}
        }else if(side.x<0.){speed=v.w;t=tl-(p.y-radii.x)*speed;}
        else{speed=v.y;t=right+(p.y-radii.y)*speed;}
    }
    if(speed<=0.||(total<1.&&(!square||total<=2./3.)))return 1.;
    float period=total/max(1.,floor(total));
    float dist=abs(mod(t+.5*period-1./3.,period)-.5*period)-1./3.;
    return sat(.5-dist/speed);
}
vec4 quad(){
    vec4 c=background();
    if(all(equal(radii,vec4(0.)))&&all(equal(edges,vec4(0.))))return c;
    vec2 p=pos-bounds.xy,side=p-.5*bounds.zw;
    float r=radius(side,radii);
    vec2 widths=vec2(side.x<0.?edges.w:edges.y,side.y<0.?edges.x:edges.z);
    widths=mix(widths,vec2(-.5),equal(widths,vec2(0.)));
    vec2 corner=abs(side)-.5*bounds.zw,arc=corner+r,straight=corner+widths;
    float edge=max(straight.x,straight.y);
    if(edge<-.5&&min(arc.x,arc.y)<0.)return c;
    float outerDist=sdf(bounds,radii),innerDist;
    if(min(arc.x,arc.y)<=0.)innerDist=-edge;
    else if(edge>0.)innerDist=-1.;
    else if(widths.x==widths.y)innerDist=-(outerDist+widths.x);
    else{
        vec2 ellipse=max(vec2(1e-6),r-widths);
        innerDist=(1.-length(arc/ellipse))*.5*(ellipse.x+ellipse.y);
    }
    if(max(innerDist,outerDist)<.5){
        vec4 b=rgba(border);
        if(option==1)b.a*=dash(p,side,arc,r);
        b.a*=sat(.5-innerDist);
        // Source-over in straight alpha. The final output is premultiplied once.
        c.rgb=b.rgb*b.a+c.rgb*c.a*(1.-b.a);
        c.a=b.a+c.a*(1.-b.a);
        if(c.a!=0.)c.rgb/=c.a;
    }
    c.a*=sat(.5-outerDist);
    return c;
}
float erf7(float inputValue){
    float x=clamp(inputValue,-10.,10.)*1.1283792,xx=x*x;
    float y=x+(.24295+(.03395+.0104*xx)*xx)*x*xx;
    return y/sqrt(1.+y*y);
}
float blurred(){
    vec2 size=shape.zw,v=pos-shape.xy-.5*size;
    float r=radius(v,innerRadii),s=max(params.x*sqrt(2.),1e-6);
    float small=min(size.x,size.y);
    if(small<=0.)return 0.;
    float r0=min(sqrt(r*r+1.15*1.15*s*s),.5*small);
    float r1=min(sqrt(r*r+4.*s*s),.5*small);
    vec2 ext=.5*size/s;
    float delta=1.25*s*(exp(-ext.x*ext.x)-exp(-ext.y*ext.y));
    size+=vec2(min(0.,delta),-max(0.,delta));
    float peak=.5*(max(size.x,size.y)-.5*r)/s;
    vec2 p=abs(v)-(.5*size-r1);
    vec2 q=max(p,vec2(0.));
    float power=2.*r1/r0;
    float outside=q.x>0.&&q.y>0.?pow(pow(q.x,power)+pow(q.y,power),1./power):q.x+q.y;
    float d=outside+min(max(p.x,p.y),0.)-r1;
    return .5*erf7(peak)*(erf7((small+d)/s)-erf7(d/s));
}
vec4 shadow(){
    vec4 c=rgba(color);
    float a=params.x==0.?coverage(shape,innerRadii):blurred();
    c.a*=option==0?a:(1.-a)*coverage(bounds,radii);
    return c;
}
vec4 line(){
    vec4 c=rgba(color);
    c.a*=c.a;
    if(option!=0){
        vec2 st=(pos-bounds.xy)/bounds.w-vec2(0.,.5);
        float f=6.2831853*params.y/bounds.w,amp=params.y*.8/bounds.w;
        float y=amp*sin(st.x*f),dy=amp*f*cos(st.x*f);
        c.a*=sat(.5+.5*params.x-abs(st.y-y)*bounds.w/sqrt(1.+dy*dy));
    }
    return c;
}
// Five RG32F texels per PathCurve. This is the same dual-ray winding
// computation and endpoint correction as GPUI's fs_path_tile, derived from
// Eric Lengyel's Slug coverage estimator (2017, MIT).
vec2 curvePair(int i){
    int width=textureSize(curves,0).x;
    return texelFetch(curves,ivec2(i%width,i/width),0).xy;
}
float root(float a,float b,float c,float direction){
    float den=b+direction*sqrt(max(0.,b*b-4.*a*c));
    return den==0.?0.:sat(-2.*c/den);
}
void correct(vec2 endpoint,float amount,vec2 refPoint,vec2 center,inout vec2 winding){
    if(endpoint.x<=refPoint.x)
        winding.x-=amount*(float(endpoint.y<=center.y)-float(endpoint.y<=refPoint.y));
    if(endpoint.y<=refPoint.y&&endpoint.x<=center.x)winding.y+=amount;
}
float pathCoverage(){
    vec2 center=floor(pos)+.5;
    vec4 box=field(10);
    if(fillType==0&&(any(lessThan(center,box.xy))||any(greaterThan(center,box.zw))))return 1.;
    vec2 refPoint=field(8).xy,winding=vec2(float(int(word(3)))),weight=vec2(0.);
    int first=int(word(1)),count=int(word(2));
    for(int i=0;i<count;i++){
        int base=(first+i)*5;
        vec2 p=curvePair(base),q=curvePair(base+1);
        float lo=min(p.x,q.x),hi=max(p.x,q.x);
        if(lo>=center.x+.5)break;
        if(p.y>=center.y+.5)continue;
        vec2 a=curvePair(base+2),b=curvePair(base+3);
        float amount=curvePair(base+4).x;
        if(p.y<=center.y&&center.y<q.y){
            if(hi<=center.x-.5)winding.x+=amount;
            else{
                float t=root(a.y,b.y,p.y-center.y,1.);
                float d=center.x-((a.x*t+b.x)*t+p.x);
                winding.x+=amount*sat(d+.5);
                weight.x=max(weight.x,sat(1.-2.*abs(d)));
            }
        }
        if(lo<=center.x&&center.x<hi){
            float dir=q.x>p.x?1.:-1.;
            if(q.y<=center.y-.5)winding.y-=amount*dir;
            else if(p.y<center.y+.5){
                float t=root(a.x,b.x,p.x-center.x,dir);
                float d=center.y-((a.y*t+b.y)*t+p.y);
                winding.y-=amount*dir*sat(d+.5);
                weight.y=max(weight.y,sat(1.-2.*abs(d)));
            }
        }
        correct(p,amount,refPoint,center,winding);
        correct(q,-amount,refPoint,center,winding);
    }
    float value=max(abs(dot(winding,weight))/max(weight.x+weight.y,1./65536.),min(abs(winding.x),abs(winding.y)));
    return option!=0?1.-abs(1.-mod(value,2.)):sat(value);
}
float alphaCorrection(float alpha,vec3 rgb){
    float brightness=dot(rgb,vec3(.30,.59,.11));
    float k=sat(4.*(.75-brightness));
    float a=alpha*(k+1.)/(alpha*k+1.);
    vec4 g=gammaRatios;
    return a+a*(1.-a)*((g.x*brightness+g.y)*a+g.z*brightness+g.w);
}
void main(){
    if(kind==8){result=vec4(rgba(field(4)).rgb,1.);return;}
    pos=vec2(gl_FragCoord.x,viewport.y-gl_FragCoord.y);
    if(kind==0){
        bounds=field(2);shape=bounds;prepareFill(10);
        border=field(28);radii=field(32);edges=field(36);option=int(word(1));
    }else if(kind==1){
        bounds=field(2);radii=field(6);color=field(14);
        shape=field(18);innerRadii=field(22);option=int(word(26));params.x=scalar(1);
    }else if(kind==2){
        bounds=field(2);color=field(10);
        option=int(word(15));params.xy=vec2(scalar(14),scalar(1));
    }else if(kind==3){
        shape=field(0);prepareFill(8);
    }else if(kind==7){
        shape=uintBitsToFloat(paint[0]);
        fillType=int(paint[2].x);space=int(paint[2].y);
        color=uintBitsToFloat(uvec4(paint[2].zw,paint[3].xy));
        c0=uintBitsToFloat(uvec4(paint[3].w,paint[4].xyz));
        c1=uintBitsToFloat(paint[5]);
        params=uintBitsToFloat(uvec3(paint[3].z,paint[4].w,paint[6].x));
        option=int(paint[6].z);
    }else if(kind==5){
        option=int(word(10));params.x=scalar(11);
        bounds=field(12);radii=field(20);
    }else{
        bounds=field(10);color=field(18);
    }
    if(kind==0)result=quad();
    else if(kind==1)result=shadow();
    else if(kind==2)result=line();
    else if(kind==7){
        result=background();
        result.a*=pathCoverage();
    }else if(kind==3){
        result=background();
        result.a*=texture(tile,uv).r;
    }else{
        vec2 origin=vec2(word(6),word(7)),extent=vec2(word(8),word(9));
        vec2 texel=origin+clamp(uv*extent,vec2(.5),extent-.5);
        vec4 value=texture(tile,texel/vec2(textureSize(tile,0)));
        if(kind==5){
            result=value.bgra;
            if(option!=0)result.rgb=vec3(dot(result.rgb,vec3(.2126,.7152,.0722)));
            result*=params.x;
            if(option!=0||any(notEqual(radii,vec4(0.))))result*=coverage(bounds,radii);
            return;
        }else{
            // Only transformed glyphs still need a fragment clip. Sample
            // first so all pixels contribute derivatives at the mask edge.
            vec4 clip=field(14);
            if(any(lessThan(pos,clip.xy))||any(greaterThan(pos,clip.xy+clip.zw))){
                result=vec4(0.);
                return;
            }
            result=rgba(color);
            // WGPU falls back to the monochrome pipeline without dual-source
            // blending. A BGRA upload stores that logical red channel in B.
            float alpha=kind==4?value.r:value.b;
            result.a*=alphaCorrection(alpha,result.rgb);
        }
    }
    result.rgb*=result.a;
}`;

export function createWebGL(canvas){
    const gl=canvas.getContext("webgl2",{alpha:true,antialias:false,premultipliedAlpha:true,depth:true,stencil:false});
    if(!gl)throw Error("WebGL2 unavailable");
    let program,texture,curveTexture,instances,corners,vao,u,limit,closed=false,invalid=false;
    let depthBits,depthActive,quadCursor;
    const pages=new Map();
    const stats={draws:0,uploads:0,pages:0,depthPasses:0};
    const words=bytes=>new Uint32Array(bytes.buffer,bytes.byteOffset,bytes.length/4);
    const floats=bytes=>new Float32Array(bytes.buffer,bytes.byteOffset,bytes.length/4);
    function newTexture(filter){
        const handle=gl.createTexture();
        if(!handle)throw Error("WebGL texture allocation failed");
        gl.bindTexture(gl.TEXTURE_2D,handle);
        for(const key of [gl.TEXTURE_WRAP_S,gl.TEXTURE_WRAP_T])gl.texParameteri(gl.TEXTURE_2D,key,gl.CLAMP_TO_EDGE);
        for(const key of [gl.TEXTURE_MIN_FILTER,gl.TEXTURE_MAG_FILTER])gl.texParameteri(gl.TEXTURE_2D,key,filter);
        return handle;
    }
    function configure(){
        limit=gl.getParameter(gl.MAX_TEXTURE_SIZE);
        depthBits=gl.getParameter(gl.DEPTH_BITS);
        gl.depthFunc(gl.GREATER);
        gl.clearDepth(0);
        program=gl.createProgram();
        for(const [type,code] of [[gl.VERTEX_SHADER,vertex],[gl.FRAGMENT_SHADER,fragment]]){
            const shader=gl.createShader(type);
            gl.shaderSource(shader,code);gl.compileShader(shader);
            if(!gl.getShaderParameter(shader,gl.COMPILE_STATUS)){
                const message=gl.getShaderInfoLog(shader);
                gl.deleteShader(shader);throw Error(message);
            }
            gl.attachShader(program,shader);gl.deleteShader(shader);
        }
        gl.linkProgram(program);
        if(!gl.getProgramParameter(program,gl.LINK_STATUS))throw Error(gl.getProgramInfoLog(program));
        gl.useProgram(program);
        u={};
        for(const key of ["viewport","kind","depthStep","quadCursor","legacyBounds","gammaRatios","paint[0]","tile","curves"])
            u[key]=gl.getUniformLocation(program,key);
        gl.uniform1i(u.tile,0);gl.uniform1i(u.curves,1);
        gl.enable(gl.BLEND);gl.blendFunc(gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
        gl.disable(gl.DITHER); // Gradient dithering is part of the GPUI shader.
        gl.pixelStorei(gl.UNPACK_ALIGNMENT,1);
        gl.activeTexture(gl.TEXTURE1);
        curveTexture=newTexture(gl.NEAREST);
        gl.texImage2D(gl.TEXTURE_2D,0,gl.RG32F,1,1,0,gl.RG,gl.FLOAT,null);
        gl.activeTexture(gl.TEXTURE0);
        texture=newTexture(gl.LINEAR);
        gl.texImage2D(gl.TEXTURE_2D,0,gl.R8,1,1,0,gl.RED,gl.UNSIGNED_BYTE,null);
        vao=gl.createVertexArray();
        gl.bindVertexArray(vao);
        corners=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,corners);
        gl.bufferData(gl.ARRAY_BUFFER,Float32Array.of(0,0,1,0,0,1,1,1),gl.STATIC_DRAW);
        gl.enableVertexAttribArray(0);gl.vertexAttribPointer(0,2,gl.FLOAT,false,0,0);
        instances=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,instances);
        for(let i=1;i<=10;i++){
            gl.vertexAttribI4ui(i,0,0,0,0);
            gl.vertexAttribDivisor(i,1);
        }
        invalid=false;
    }
    function clearPages(){
        for(const page of pages.values())gl.deleteTexture(page.handle);
        pages.clear();stats.pages=0;
    }
    function release(){
        clearPages();
        gl.deleteBuffer(instances);gl.deleteBuffer(corners);gl.deleteVertexArray(vao);
        gl.deleteTexture(texture);gl.deleteTexture(curveTexture);gl.deleteProgram(program);
    }
    try{configure();}catch(err){release();throw err;}
    function lost(e){e.preventDefault();invalid=true;pages.clear();stats.pages=0;}
    function restored(){
        if(closed)return;
        try{configure();canvas.dispatchEvent(new Event("gpui-redraw"));}
        catch(err){invalid=true;release();console.error(err);}
    }
    canvas.addEventListener("webglcontextlost",lost);canvas.addEventListener("webglcontextrestored",restored);
    function dispose(){
        if(closed)return;
        closed=true;
        canvas.removeEventListener("webglcontextlost",lost);canvas.removeEventListener("webglcontextrestored",restored);
        release();
    }
    function upload(w,h,data,alpha){
        gl.bindTexture(gl.TEXTURE_2D,texture);
        gl.texImage2D(gl.TEXTURE_2D,0,alpha?gl.R8:gl.RGBA8,w,h,0,alpha?gl.RED:gl.RGBA,gl.UNSIGNED_BYTE,data);
    }
    // Atlas indices can be reused after eviction. Match the page generation
    // as well as the immutable tile ID. Keep only the current frame's keys.
    function tile(generation,width,height,t,d){
        const [index,kind,id,,x,y,w,h]=words(t);
        const key=index*3+kind;
        let page=pages.get(key);
        if(!page||page.generation!==generation){
            if(page)gl.deleteTexture(page.handle);
            const handle=newTexture(gl.LINEAR);
            gl.texImage2D(gl.TEXTURE_2D,0,kind===0?gl.R8:gl.RGBA8,width,height,0,
                kind===0?gl.RED:gl.RGBA,gl.UNSIGNED_BYTE,null);
            page={handle,generation,seen:new Set(),resident:new Set()};
            pages.set(key,page);stats.pages=pages.size;
        }
        if(!page.resident.has(id)&&!page.seen.has(id)){
            if(!d.length)return 2;
            if(d.length!==w*h*(kind===0?1:4))return 0;
            gl.bindTexture(gl.TEXTURE_2D,page.handle);
            gl.texSubImage2D(gl.TEXTURE_2D,0,x,y,w,h,kind===0?gl.RED:gl.RGBA,gl.UNSIGNED_BYTE,d);
            stats.uploads++;
        }
        page.seen.add(id);
        return 1;
    }
    function curves(d){
        if(!d.length)return 1;
        if(d.length%40)return 0;
        const pairs=d.length/8;
        if(pairs>limit*limit)return 0;
        const width=Math.min(limit,pairs,Math.max(1024,Math.ceil(pairs/limit)));
        const rows=Math.floor(pairs/width),tail=pairs%width;
        const src=floats(d);
        gl.activeTexture(gl.TEXTURE1);
        try{
            gl.texImage2D(gl.TEXTURE_2D,0,gl.RG32F,width,rows+(tail?1:0),0,gl.RG,gl.FLOAT,null);
            gl.texSubImage2D(gl.TEXTURE_2D,0,0,0,width,rows,gl.RG,gl.FLOAT,src);
            if(tail)gl.texSubImage2D(gl.TEXTURE_2D,0,0,rows,tail,1,gl.RG,gl.FLOAT,src,2*width*rows);
        }finally{gl.activeTexture(gl.TEXTURE0);}
        return 1;
    }
    function draw(kind,stride,records){
        if(!records.length||records.length%stride)return 0;
        gl.uniform1i(u.kind,kind);
        if(depthActive)gl.uniform1f(u.quadCursor,quadCursor);
        gl.bufferData(gl.ARRAY_BUFFER,records,gl.STREAM_DRAW);
        for(let i=0;i<10;i++){
            if(i*16>=stride){gl.disableVertexAttribArray(i+1);continue;}
            gl.enableVertexAttribArray(i+1);
            gl.vertexAttribIPointer(i+1,Math.min(4,stride/4-i*4),gl.UNSIGNED_INT,stride,i*16);
        }
        gl.drawArraysInstanced(gl.TRIANGLE_STRIP,0,4,records.length/stride);
        if(kind===0)quadCursor+=records.length/stride;
        stats.draws++;
        return 1;
    }
    function command(op,flags,x,y,w,h,t,d,out){
        if(closed)return 0;
        if(op===62){
            if(canvas.width!==w)canvas.width=w;
            if(canvas.height!==h)canvas.height=h;
            return 1;
        }
        if(invalid||gl.isContextLost())return 0;
        switch(op){
        case 63:
            for(const page of pages.values())page.seen.clear();
            gl.viewport(0,0,canvas.width,canvas.height);
            gl.uniform2f(u.viewport,canvas.width,canvas.height);
            if(d?.length===16)gl.uniform4fv(u.gammaRatios,floats(d));
            quadCursor=0;depthActive=false;
            gl.uniform1f(u.depthStep,0);
            gl.disable(gl.DEPTH_TEST);
            gl.depthMask(true);
            gl.clearColor(0,0,0,flags&1);
            gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);return 1;
        case 75:
            // A fixed-point depth buffer can store only so many distinct
            // orders. Fall back to the regular ordered pass when necessary.
            if(!depthBits||x<2**(1-Math.min(24,depthBits)))return 1;
            gl.enable(gl.DEPTH_TEST);
            gl.disable(gl.BLEND);
            gl.uniform1f(u.depthStep,x);
            depthActive=true;
            try{
                stats.depthPasses++;
                return draw(8,36,d);
            }finally{
                gl.depthMask(false);
                gl.enable(gl.BLEND);
            }
        case 64:{
            // Keep a complete sampler bound when the last page is retired.
            gl.bindTexture(gl.TEXTURE_2D,texture);
            for(const [key,page] of pages){
                if(!page.seen.size){gl.deleteTexture(page.handle);pages.delete(key);}
                else [page.resident,page.seen]=[page.seen,page.resident];
            }
            stats.pages=pages.size;
            const ok=gl.getError()===gl.NO_ERROR;
            if(!ok)clearPages();
            return +ok;
        }
        case 65:return draw(0,160,d);
        case 68:return draw(1,112,d);
        case 69:return draw(2,64,d);
        case 66:
            if(flags===1){
                gl.uniform4uiv(u["paint[0]"],words(t));
                return draw(7,56,d);
            }
            // Hosts may also supply a pre-rasterized coverage mask.
            gl.uniform4f(u.legacyBounds,x,y,w,h);upload(w,h,d,true);
            return draw(3,112,t);
        case 67:
            if(d.length){
                const record=words(t);
                upload(record[8],record[9],d,flags===0);
            }else{
                const page=pages.get(words(t)[2]*3+flags);
                if(!page)return 0;
                gl.bindTexture(gl.TEXTURE_2D,page.handle);
            }
            return draw(4+flags,flags===1?96:112,t);
        case 72:return curves(d);
        case 73:return tile(x,w,h,t,d);
        case 74:{
            if(!flags)return limit;
            // Respect browser privacy masking. Never request the debug
            // extension to retrieve an unmasked driver or renderer name.
            const info=gl.getParameter(gl.RENDERER)+"\0"+gl.getParameter(gl.VERSION);
            const dst=out.buffer instanceof ArrayBuffer?out:new Uint8Array(out.length);
            const {written}=new TextEncoder().encodeInto(info,dst);
            if(dst!==out)out.set(dst.subarray(0,written));
            return written;
        }
        default:return 0;
        }
    }
    return {command,dispose,stats};
}
