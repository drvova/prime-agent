# What a rendered crawl's browser runs in every document to hide its
# automation (`stealth`) and present a real browser's fingerprint
# (`fingerprint`), from the user's `web.crawl` settings (pa-core's
# identity.rs `apply` over spider's setup_chrome_events and
# spider_fingerprint's `emulate_with_profile`, its Basic tier with
# spider's defaults). The scripts are spider_fingerprint's, verbatim.
#
# Stealth: `window.chrome` made to look like a real Chrome's (removed for
# a user agent that is not Chromium's), the console silenced, a GPU
# profile's WebGL vendor and renderer and its hardware concurrency in the
# page and its workers, `navigator.pdfViewerEnabled`, dialogs dismissed,
# the permission queries answered as a person's browser answers them,
# speech voices, camera labels and a history length; the hardware
# concurrency is also set over DevTools. Fingerprint: canvas and WebGL
# noise for the user agent's system. A user's `:init-script` runs last.
# As in spider, the fingerprint is injected only with stealth or an init
# script.

(def- hide-chrome
  "(()=>{const d=Object.defineProperty,c=window.chrome||{};if(c.csi&&c.loadTimes){return}function np(){return{}}const m={getFieldTrial:function getFieldTrial(){},getHistogram:function getHistogram(){},getVariationParams:function getVariationParams(){},recordBoolean:function recordBoolean(){},recordCount:function recordCount(){}},tt={nowInMicroseconds:function nowInMicroseconds(){}},fns={app:{get:np},csi:function csi(){},loadTimes:function loadTimes(){},getVariableValue:function getVariableValue(){},send:function send(){}};for(const[k,v]of Object.entries(fns))'get'in v?d(c,k,{get:v.get,enumerable:!0,configurable:!0}):(v.toString=()=>`function ${k}() { [native code] }`,d(c,k,{value:v,enumerable:!0,configurable:!0}));d(c,'metricsPrivate',{value:m,enumerable:!0});d(c,'timeTicks',{value:tt,enumerable:!0});d(c,'runtime',{get:np,set:np,enumerable:!0,configurable:!0});d(window,'chrome',{value:c,writable:!0,enumerable:!0})})();")

(def- remove-chrome
  "(()=>{if('chrome' in window){delete window.chrome}; })();")

(def- hide-console
  "['log','warn','error','info','debug','table', 'dir'].forEach((method)=>{console[method]=()=>{}});")

(def- disable-dialogs
  "(()=>{const a=window.alert.toString(),c=window.confirm.toString(),p=window.prompt.toString();window.alert=function alert(){};Object.defineProperty(window.alert,'toString',{value:()=>a,configurable:true});window.confirm=function confirm(){return true};Object.defineProperty(window.confirm,'toString',{value:()=>c,configurable:true});window.prompt=function prompt(){return ''};Object.defineProperty(window.prompt,'toString',{value:()=>p,configurable:true});})();")

(def- navigator-script
  "(()=>{try{if(typeof navigator==='undefined')return;if('pdfViewerEnabled'in navigator)return;const p=Object.getPrototypeOf(navigator);if(!p)return;const g=function(){return!0};try{Object.defineProperty(g,'toString',{value:()=>\"function get pdfViewerEnabled() { [native code] }\",configurable:!0})}catch(_){}try{Object.defineProperty(p,'pdfViewerEnabled',{get:g,configurable:!0})}catch(_){} }catch(_){}})();")

(def- spoof-permissions-query
  "(()=>{const map={accelerometer:\"granted\",\"background-fetch\":\"granted\",\"background-sync\":\"granted\",gyroscope:\"granted\",magnetometer:\"granted\",\"screen-wake-lock\":\"granted\",camera:\"prompt\",\"display-capture\":\"prompt\",geolocation:\"prompt\",microphone:\"prompt\",midi:\"prompt\",notifications:\"prompt\",\"persistent-storage\":\"prompt\"};const native=navigator.permissions.query.bind(navigator.permissions);Object.defineProperty(navigator.permissions,\"query\",{value:function(p){if(p&&p.name&&map.hasOwnProperty(p.name)){return Promise.resolve(Object.setPrototypeOf({state:map[p.name],onchange:null},PermissionStatus.prototype))}return native(p)},configurable:true});const g=new Function('return \"prompt\"');Object.defineProperty(g,\"toString\",{value:()=>`function get permission() { [native code] }`});Object.defineProperty(Notification,\"permission\",{get:g,configurable:true})})();")

(def- patch-speech-synthesis
  "(()=>{const g=globalThis||window;if(!g.speechSynthesis||!g.SpeechSynthesisVoice)return;const S=(f,n=f.name||\"\")=>Object.defineProperty(f,\"toString\",{value:function(){return\"function \"+n+\"() { [native code] }\"},configurable:!0}),D=(o,k,v)=>Object.defineProperty(o,k,{value:v,enumerable:!0});const orig=g.speechSynthesis.getVoices.bind(g.speechSynthesis),mk=(u,n,l,ls,d)=>{const v=Object.create(g.SpeechSynthesisVoice.prototype);D(v,\"voiceURI\",\"\"+u),D(v,\"name\",\"\"+n),D(v,\"lang\",\"\"+l),D(v,\"localService\",!!ls),D(v,\"default\",!!d);return v};const EXTRA=[[\"Google US English\",\"Google US English\",\"en-US\",!1,!1],[\"Google UK English Female\",\"Google UK English Female\",\"en-GB\",!1,!1],[\"Google UK English Male\",\"Google UK English Male\",\"en-GB\",!1,!1],[\"Google espa\\u00f1ol\",\"Google espa\\u00f1ol\",\"es-ES\",!1,!1],[\"Google espa\\u00f1ol de Estados Unidos\",\"Google espa\\u00f1ol de Estados Unidos\",\"es-US\",!1,!1],[\"Google fran\\u00e7ais\",\"Google fran\\u00e7ais\",\"fr-FR\",!1,!1],[\"Google \\u0939\\u093f\\u0902\\u0926\\u0940\",\"Google \\u0939\\u093f\\u0902\\u0926\\u0940\",\"hi-IN\",!1,!1],[\"Google Bahasa Indonesia\",\"Google Bahasa Indonesia\",\"id-ID\",!1,!1],[\"Google Deutsch\",\"Google Deutsch\",\"de-DE\",!1,!1],[\"Google italiano\",\"Google italiano\",\"it-IT\",!1,!1],[\"Google \\u65e5\\u672c\\u8a9e\",\"Google \\u65e5\\u672c\\u8a9e\",\"ja-JP\",!1,!1],[\"Google \\ud55c\\uad6d\\uc5b4\",\"Google \\ud55c\\uad6d\\uc5b4\",\"ko-KR\",!1,!1],[\"Google Nederlands\",\"Google Nederlands\",\"nl-NL\",!1,!1],[\"Google polski\",\"Google polski\",\"pl-PL\",!1,!1],[\"Google portugu\\u00eas do Brasil\",\"Google portugu\\u00eas do Brasil\",\"pt-BR\",!1,!1],[\"Google \\u0440\\u0443\\u0441\\u0441\\u043a\\u0438\\u0439\",\"Google \\u0440\\u0443\\u0441\\u0441\\u043a\\u0438\\u0439\",\"ru-RU\",!1,!1],[\"Google \\u666e\\u901a\\u8bdd\\uff08\\u4e2d\\u56fd\\u5927\\u9646\\uff09\",\"Google \\u666e\\u901a\\u8bdd\\uff08\\u4e2d\\u56fd\\u5927\\u9646\\uff09\",\"zh-CN\",!1,!1],[\"Google \\u7cb5\\u8a9e\\uff08\\u9999\\u6e2f\\uff09\",\"Google \\u7cb5\\u8a9e\\uff08\\u9999\\u6e2f\\uff09\",\"zh-HK\",!1,!1],[\"Google \\u570b\\u8a9e\\uff08\\u81fa\\u7063\\uff09\",\"Google \\u570b\\u8a9e\\uff08\\u81fa\\u7063\\uff09\",\"zh-TW\",!1,!1]].map(a=>mk(...a));let cache=null,shot=!1;const merge=r=>{const seen=new Set,out=[],push=v=>{const k=((v&&v.voiceURI)||\"\")+\"::\"+((v&&v.name)||\"\")+\"::\"+((v&&v.lang)||\"\");if(!seen.has(k)){seen.add(k);out.push(v)}};r.forEach(push),EXTRA.forEach(push);if(!out.some(v=>v.default===!0)){const i=out.findIndex(v=>((v.lang||\"\")+\"\").toLowerCase().indexOf(\"en\")===0);if(i>=0){const x=out[i];out[i]=mk(x.voiceURI,x.name,x.lang,x.localService,!0)}}return out};const patched=function getVoices(){const real=(()=>{try{return orig()||[]}catch(e){return[]}})();if(!cache||cache.__len!==real.length){const m=merge(real);m.forEach(Object.freeze),Object.defineProperty(m,\"__len\",{value:real.length}),cache=Object.freeze(m.slice());if(!shot){shot=!0,queueMicrotask(()=>{try{g.speechSynthesis.dispatchEvent(new Event(\"voiceschanged\"))}catch(e){}})}}return cache};Object.defineProperty(g.speechSynthesis,\"getVoices\",{value:patched,writable:!1,enumerable:!1,configurable:!0}),S(patched,\"getVoices\")})();")

(def- canvas-fp-mac
  "(()=>{const toBlob=HTMLCanvasElement.prototype.toBlob,toDataURL=HTMLCanvasElement.prototype.toDataURL,getImageData=CanvasRenderingContext2D.prototype.getImageData,noisify=function(e,t){const o={r:Math.floor(10*Math.random())-5,g:Math.floor(10*Math.random())-5,b:Math.floor(10*Math.random())-5,a:Math.floor(10*Math.random())-5},r=e.width,n=e.height,a=getImageData.apply(t,[0,0,r,n]);for(let i=0;i<r*n*4;i+=4)a.data[i]+=o.r,a.data[i+1]+=o.g,a.data[i+2]+=o.b,a.data[i+3]+=o.a;t.putImageData(a,0,0)};Object.defineProperty(HTMLCanvasElement.prototype,'toBlob',{value:function(){return noisify(this,this.getContext('2d')),toBlob.apply(this,arguments)}}),Object.defineProperty(HTMLCanvasElement.prototype,'toDataURL',{value:function(){return noisify(this,this.getContext('2d')),toDataURL.apply(this,arguments)}}),Object.defineProperty(CanvasRenderingContext2D.prototype,'getImageData',{value:function(){return noisify(this.canvas,this),getImageData.apply(this,arguments)}}); })();")

(def- canvas-fp-windows
  "(()=>{const toBlob=HTMLCanvasElement.prototype.toBlob,toDataURL=HTMLCanvasElement.prototype.toDataURL,getImageData=CanvasRenderingContext2D.prototype.getImageData,noisify=function(e,t){const o={r:Math.floor(6*Math.random())-3,g:Math.floor(6*Math.random())-3,b:Math.floor(6*Math.random())-3,a:Math.floor(6*Math.random())-3},r=e.width,n=e.height,a=getImageData.apply(t,[0,0,r,n]);for(let i=0;i<r*n*4;i+=4)a.data[i]+=o.r,a.data[i+1]+=o.g,a.data[i+2]+=o.b,a.data[i+3]+=o.a;t.putImageData(a,0,0)};Object.defineProperty(HTMLCanvasElement.prototype,'toBlob',{value:function(){return noisify(this,this.getContext('2d')),toBlob.apply(this,arguments)}}),Object.defineProperty(HTMLCanvasElement.prototype,'toDataURL',{value:function(){return noisify(this,this.getContext('2d')),toDataURL.apply(this,arguments)}}),Object.defineProperty(CanvasRenderingContext2D.prototype,'getImageData',{value:function(){return noisify(this.canvas,this),getImageData.apply(this,arguments)}}); })();")

(def- canvas-fp-linux
  "(()=>{const toBlob=HTMLCanvasElement.prototype.toBlob,toDataURL=HTMLCanvasElement.prototype.toDataURL,getImageData=CanvasRenderingContext2D.prototype.getImageData,noisify=function(e,t){const o={r:Math.floor(10*Math.random())-5,g:Math.floor(10*Math.random())-5,b:Math.floor(10*Math.random())-5,a:Math.floor(10*Math.random())-5},r=e.width,n=e.height,a=t.getImageData(0,0,r,n);for(let i=0;i<r*n*4;i+=4)a.data[i]+=o.r,a.data[i+1]+=o.g,a.data[i+2]+=o.b,a.data[i+3]+=o.a;t.putImageData(a,0,0)};Object.defineProperty(HTMLCanvasElement.prototype,'toBlob',{value:function(){return noisify(this,this.getContext('2d')),toBlob.apply(this,arguments)}}),Object.defineProperty(HTMLCanvasElement.prototype,'toDataURL',{value:function(){return noisify(this,this.getContext('2d')),toDataURL.apply(this,arguments)}}),Object.defineProperty(CanvasRenderingContext2D.prototype,'getImageData',{value:function(){return noisify(this.canvas,this),getImageData.apply(this,arguments)}}); })();")

(def- spoof-fingerprint
  "(()=>{const config={random:{value:()=>Math.random(),item:e=>e[Math.floor(e.length*Math.random())],array:e=>new Int32Array([e[Math.floor(e.length*Math.random())],e[Math.floor(e.length*Math.random())]]),items:(e,t)=>{let r=e.length,a=Array(t),n=Array(r);for(t>r&&(t=r);t--;){let o=Math.floor(Math.random()*r);a[t]=e[o in n?n[o]:o],n[o]=--r in n?n[r]:r}return a}},spoof:{webgl:{buffer:e=>{let t=e.prototype.bufferData;Object.defineProperty(e.prototype,'bufferData',{value:function(){let e=Math.floor(10*Math.random()),r=.1*Math.random()*arguments[1][e];return arguments[1][e]+=r,t.apply(this,arguments)}})},parameter:e=>{Object.defineProperty(e.prototype,'getParameter',{value:function(){let a=new Float32Array([1,8192]);switch(arguments[0]){case 3415:return 0;case 3414:return 24;case 35661:return config.random.items([128,192,256]);case 3386:return config.random.array([8192,16384,32768]);case 36349:case 36347:return config.random.item([4096,8192]);case 34047:case 34921:return config.random.items([2,4,8,16]);case 7937:case 33901:case 33902:return a;case 34930:case 36348:case 35660:return config.random.item([16,32,64]);case 34076:case 34024:case 3379:return config.random.item([16384,32768]);case 3413:case 3412:case 3411:case 3410:case 34852:return config.random.item([2,4,8,16]);default:return config.random.item([0,2,4,8,16,32,64,128,256,512,1024,2048,4096])}}})}}}};config.spoof.webgl.buffer(WebGLRenderingContext);config.spoof.webgl.buffer(WebGL2RenderingContext);config.spoof.webgl.parameter(WebGLRenderingContext);config.spoof.webgl.parameter(WebGL2RenderingContext);const rand={noise:()=>Math.floor(Math.random()+(Math.random()<Math.random()?-1:1)*Math.random()),sign:()=>[-1,-1,-1,-1,-1,-1,1,-1,-1,-1][Math.floor(10*Math.random())]};Object.defineProperty(HTMLElement.prototype,'offsetHeight',{get:function(){let e=Math.floor(this.getBoundingClientRect().height);return e&&1===rand.sign()?e+rand.noise():e}});Object.defineProperty(HTMLElement.prototype,'offsetWidth',{get:function(){let e=Math.floor(this.getBoundingClientRect().width);return e&&1===rand.sign()?e+rand.noise():e}});const ctx={BUFFER:null,getChannelData:e=>{let t=e.prototype.getChannelData;Object.defineProperty(e.prototype,'getChannelData',{value:function(){let d=t.apply(this,arguments);if(ctx.BUFFER!==d){ctx.BUFFER=d;for(let i=0;i<d.length;i+=100){d[Math.floor(Math.random()*i)]+=1e-7*Math.random()}}return d}})},createAnalyser:e=>{let t=e.prototype.__proto__.createAnalyser;Object.defineProperty(e.prototype.__proto__,'createAnalyser',{value:function(){let a=t.apply(this,arguments),r=a.__proto__.getFloatFrequencyData;Object.defineProperty(a.__proto__,'getFloatFrequencyData',{value:function(){let arr=r.apply(this,arguments);for(let i=0;i<arguments[0].length;i+=100){arguments[0][Math.floor(Math.random()*i)]+=.1*Math.random()}return arr}});return a}})} };ctx.getChannelData(AudioBuffer);ctx.createAnalyser(AudioContext);ctx.getChannelData(OfflineAudioContext);ctx.createAnalyser(OfflineAudioContext);window.webkitRTCPeerConnection=void 0;window.RTCPeerConnection=void 0;window.MediaStreamTrack=void 0; })();")

(def- gpu-profiles
  "Each system's GPU profiles: WebGL vendor and renderer, hardware concurrency (spider_fingerprint's)."
  {:linux [["NVIDIA Corporation" "NVIDIA GeForce GTX 1050/PCIe/SSE2" 8]
    ["Intel Open Source Technology Center" "Mesa Intel(R) UHD Graphics 620 (KBL GT2)" 8]
    ["AMD" "AMD Radeon RX 580 Series (POLARIS10, DRM 3.42.0, 6.2.12-arch1-1, LLVM 15.0.7)" 12]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 3060/PCIe/SSE2" 16]
    ["Intel Open Source Technology Center" "Mesa Intel Arc A770 Graphics (DG2)" 16]
    ["Mesa/X.org" "llvmpipe (LLVM 15.0.7, 256 bits)" 4]
    ["Mesa" "llvmpipe (LLVM 15.0.7, 256 bits)" 4]
    ["Intel Open Source Technology Center" "Mesa Intel(R) HD Graphics 520 (SKL GT2)" 4]
    ["AMD" "AMD Radeon Graphics (RENOIR, DRM 3.40.0, 5.10.0-8-amd64, LLVM 11.0.1)" 8]
    ["NVIDIA Corporation" "NVIDIA GeForce GTX 1080/PCIe/SSE2" 8]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 4090/PCIe/SSE2" 32]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 3070/PCIe/SSE2" 16]
    ["NVIDIA Corporation" "NVIDIA Tesla T4/PCIe/SSE2" 8]
    ["NVIDIA Corporation" "NVIDIA A100-PCIE-40GB/PCIe/SSE2" 32]
    ["AMD" "AMD Radeon RX 6600 XT (NAVI23, DRM 3.49.0, 6.4.0-arch1-1, LLVM 16.0.6)" 12]
    ["AMD" "AMD Radeon RX 7900 XTX (GFX1100, DRM 3.52.0, 6.6.0, LLVM 17.0.6)" 24]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 2080 Ti/PCIe/SSE2, OpenGL 4.5.0)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080/PCIe/SSE2, OpenGL 4.5.0)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1070/PCIe/SSE2, OpenGL 4.5.0)" 8]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6700 XT (NAVY_FLOUNDER, DRM 3.49.0, 6.5.0, LLVM 16.0.6), OpenGL 4.6)" 12]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7800 XT (GFX1101, DRM 3.54.0, 6.7.0, LLVM 17.0.6), OpenGL 4.6)" 16]
    ["Google Inc. (Intel)" "ANGLE (Intel, Mesa Intel(R) UHD Graphics 770 (ADL-S GT1), OpenGL 4.6)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Mesa Intel(R) Arc(TM) A770 Graphics (DG2), OpenGL 4.6)" 16]
    ["Google Inc. (Google)" "ANGLE (Google, Vulkan 1.3.0 (SwiftShader Device (Subzero) (0x0000C0DE)), SwiftShader driver)" 4]]
   :mac [["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1, Unspecified Version)" 8]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Pro, Unspecified Version)" 10]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Max, Unspecified Version)" 10]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Ultra, Unspecified Version)" 20]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, Unspecified Version)" 8]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Pro, Unspecified Version)" 12]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Max, Unspecified Version)" 16]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Ultra, Unspecified Version)" 24]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3, Unspecified Version)" 8]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3 Pro, Unspecified Version)" 12]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3 Max, Unspecified Version)" 16]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4, Unspecified Version)" 8]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Pro, Unspecified Version)" 12]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Max, Unspecified Version)" 16]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Ultra, Unspecified Version)" 24]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5, Unspecified Version)" 10]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5 Pro, Unspecified Version)" 12]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5 Max, Unspecified Version)" 16]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) Iris(TM) Plus Graphics 640, OpenGL 4.1)" 4]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) Iris(TM) Plus Graphics 655, OpenGL 4.1)" 4]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) UHD Graphics 630, OpenGL 4.1)" 6]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) UHD Graphics 617, OpenGL 4.1)" 4]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 5500M, OpenGL 4.1)" 12]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 5300M, OpenGL 4.1)" 8]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 560X, OpenGL 4.1)" 6]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro Vega 20, OpenGL 4.1)" 8]]
   :windows [["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4090, D3D11)" 24]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1650, D3D11)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Iris(R) Xe Graphics, D3D11)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 630, D3D11)" 6]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6700 XT, D3D11)" 12]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 5600 XT, D3D11)" 12]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX Vega 10 Graphics, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 2060, D3D11)" 12]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Arc(TM) A750 Graphics, D3D12)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060 Ti, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070 Ti, D3D11)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4080, D3D11)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3050, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3070, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3070 Ti, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080, D3D11)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080 Ti, D3D11)" 16]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1660 SUPER, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1660 Ti, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1080, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1080 Ti, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060 Laptop GPU, D3D11)" 8]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060 Laptop GPU, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070 Laptop GPU, D3D11)" 12]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce MX550, D3D11)" 4]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6600, D3D11)" 12]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6600 XT, D3D11)" 12]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6800 XT, D3D11)" 16]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7600, D3D11)" 8]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7800 XT, D3D11)" 16]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7900 XTX, D3D11)" 24]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 580, D3D11)" 8]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon Graphics, D3D11)" 8]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon(TM) 780M Graphics, D3D11)" 16]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon(TM) 680M, D3D11)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 620, D3D11)" 4]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 730, D3D11)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 770, D3D11)" 8]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Iris(R) Plus Graphics, D3D11)" 4]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) HD Graphics 530, D3D11)" 4]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) HD Graphics 630, D3D11)" 4]
    ["Google Inc. (Qualcomm)" "ANGLE (Qualcomm, Qualcomm(R) Adreno(TM) X1-85, D3D11)" 12]]
   })

(defn agent-os
  ```The system user agent `ua` names (spider_fingerprint's get_agent_os):
  :mac, :windows, :linux, :android, :iphone or :ipad; :unknown for a
  user agent that is not Chrome's (and nil's).```
  [ua]
  (def lower (string/ascii-lower (or ua "")))
  (if (not (or (string/find "chrome" lower) (string/find "crios" lower)))
    :unknown
    # The lowest priority wins, as in spider_fingerprint's OS_MAP.
    (let [hits (seq [[pattern os priority] :in [["iphone" :iphone 0] ["ipad" :ipad 0] ["ios" :iphone 1] ["android" :android 0]
                                                 ["windows nt" :windows 2] ["windows" :windows 3] ["win64" :windows 4]
                                                 ["mac os x" :mac 5] ["macintosh" :mac 6] ["macos" :mac 7]
                                                 ["cros" :linux 8] ["linux" :linux 9]]
                     :when (string/find pattern lower)]
                 [priority os])]
      (if (empty? hits) :unknown ((first (sort hits)) 1)))))

(defn- profile-for [os]
  (def profiles (get gpu-profiles (if (index-of os [:mac :windows]) os :linux)))
  (profiles (math/floor (* (math/random) (length profiles)))))

(defn- quote-sq
  "`s` as a single-quoted JavaScript string."
  [s]
  (string "'" (string/replace-all "'" "\\'" (string/replace-all "\\" "\\\\" s)) "'"))

(defn- webgl-patch [vendor renderer]
  (string "try{const v=" (quote-sq vendor) ",r=" (quote-sq renderer)
          ",f=p=>p===37445?v:p===37446?r:null;for(const k of['WebGLRenderingContext','WebGL2RenderingContext']){const o=self[k]&&self[k].prototype&&self[k].prototype.getParameter;if(o)Object.defineProperty(self[k].prototype,'getParameter',{value:function(p){const s=f(p);return s??o.call(this,p)},configurable:!0})}}catch(_){ }"))

(defn- worker-override
  "spider_fingerprint's unified_worker_override: the WebGL patch and the hardware concurrency in the page and in its workers."
  [concurrency vendor renderer]
  (def pre (string "try{Object.defineProperty(navigator,'hardwareConcurrency',{get:()=>" concurrency
                   ",enumerable:!0,configurable:!0})}catch(e){try{navigator.hardwareConcurrency=" concurrency
                   "}catch(_){}}" ";" (webgl-patch vendor renderer)))
  (string "(()=>{try{" (webgl-patch vendor renderer) ";const P=\""
          (string/replace-all "\"" "\\\"" (string/replace-all "\\" "\\\\" pre))
          "\";const mk=C=>function(u,...a){try{const o=a[0];if(o&&typeof o==\"object\"&&o.type==\"module\")return new C(u,...a)}catch(_){ }let U;try{U=new URL(u,location.href)}catch(_){return new C(u,...a)}if(U.protocol!==\"http:\"&&U.protocol!==\"https:\")return new C(u,...a);if(U.origin!==location.origin)return new C(u,...a);const abs=U.toString(),b=\"(()=>{\"+P+\";try{importScripts(\"+JSON.stringify(abs)+\")}catch(_){}})();\";return new C(URL.createObjectURL(new Blob([b],{type:\"text/javascript\"})),...a)};window.Worker&&(window.Worker=mk(window.Worker));window.SharedWorker&&(window.SharedWorker=mk(window.SharedWorker))}catch(_){}})();"))

(defn- media-labels [os]
  (def label (cond (= os :mac) "FaceTime HD Camera" (= os :windows) "Integrated Webcam"
                    (index-of os [:android :iphone :ipad]) "Front Camera" "Integrated Camera"))
  (string "(()=>{try{if(typeof navigator===\"undefined\")return;const n=navigator,md=n.mediaDevices;if(!md)return;const o=md.enumerateDevices;if(typeof o!==\"function\")return;const e=o.bind(md);const nat=fn=>{try{Object.defineProperty(fn,\"toString\",{value:()=>`function get label() { [native code] }`,configurable:!0})}catch(_ ){}return fn};const wrap=function(){return e().then(d=>d.map(v=>{try{if(!v||typeof v!==\"object\")return v;let l=v.label;if(typeof l===\"string\"){if(l.startsWith(\"Fake \"))l=l.replace(/^Fake\\s+/i,\"\");if(v.kind===\"videoinput\"&&/^fake(_device)?/i.test(l))l=\""
          label "\";const esc=(\"\"+l).replace(/\\\\/g,\"\\\\\\\\\").replace(/\"/g,\"\\\\\\\"\");const g=nat(new Function('return \"'+esc+'\"'));try{Object.defineProperty(v,\"label\",{get:g,configurable:!0})}catch(_ ){}}}catch(_ ){}return v}))};try{Object.defineProperty(md,\"enumerateDevices\",{value:wrap,writable:!0,configurable:!0})}catch(_ ){try{md.enumerateDevices=wrap}catch(_ ){}}}catch(_ ){}})();"))

(defn emulation
  ```What a rendered page runs for the user agent `ua` with `options`
  ({:stealth :fingerprint :init-script}): {:script :concurrency}, the
  script to add to every new document (nil when there is none) and the
  hardware concurrency DevTools is to report (nil without stealth).```
  [ua options]
  (def {:stealth stealth :fingerprint fingerprint :init-script init} options)
  (def os (agent-os ua))
  (def [vendor renderer concurrency] (profile-for os))
  (def chromium (and ua (or (string/find "Chrome/" ua) (string/find "CriOS/" ua) (string/find "Edg/" ua))
                     (not (string/find "Firefox/" ua))))
  (def fp (when fingerprint
            (string (case os :mac canvas-fp-mac :windows canvas-fp-windows canvas-fp-linux) spoof-fingerprint)))
  (def eval-script (when init (string "(()=>{" init "})();")))
  (def stealth-scripts
    (when stealth
      (string (if (= os :unknown) "" patch-speech-synthesis)
              disable-dialogs spoof-permissions-query (media-labels os)
              "(()=>{const h=new Function('return " (inc (math/floor (* 6 (math/random))))
              "');Object.defineProperty(h,'toString',{value:()=>`function get length() { [native code] }`});Object.defineProperty(History.prototype,'length',{get:h,configurable:!0});})();"
              (if chromium hide-chrome remove-chrome) ";" hide-console ";" (worker-override concurrency vendor renderer)
              ";" navigator-script)))
  {:script (cond (or stealth (and fingerprint init)) (string (or fp "") (or stealth-scripts "") (or eval-script ""))
                 eval-script eval-script)
   :concurrency (when stealth concurrency)})
