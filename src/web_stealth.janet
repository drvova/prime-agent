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
# concurrency is also set over DevTools, navigator.userAgentData's client
# hints for a Chrome of 90 or later, the GPU profile's WebGPU adapter
# with its system's limits, and with a `:viewport` the screen a person's
# browser of that size shows. Fingerprint: canvas and WebGL noise for the
# user agent's system. A user's `:init-script` runs last. As in spider,
# the fingerprint is injected only with stealth or an init script. Every
# page's user agent override carries its client hints over DevTools
# (`user-agent-override`, as chromey sets the user agent).

(import ./web_chrome_versions :as versions)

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
  ```Each system's GPU profiles (spider_fingerprint's): WebGL vendor and
  renderer, hardware concurrency, WebGPU vendor and architecture.```
  {:linux [["NVIDIA Corporation" "NVIDIA GeForce GTX 1050/PCIe/SSE2" 8 "nvidia" "vulkan"]
    ["Intel Open Source Technology Center" "Mesa Intel(R) UHD Graphics 620 (KBL GT2)" 8 "intel" "vulkan"]
    ["AMD" "AMD Radeon RX 580 Series (POLARIS10, DRM 3.42.0, 6.2.12-arch1-1, LLVM 15.0.7)" 12 "amd" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 3060/PCIe/SSE2" 16 "nvidia" "vulkan"]
    ["Intel Open Source Technology Center" "Mesa Intel Arc A770 Graphics (DG2)" 16 "intel" "vulkan"]
    ["Mesa/X.org" "llvmpipe (LLVM 15.0.7, 256 bits)" 4 "mesa" "vulkan"]
    ["Mesa" "llvmpipe (LLVM 15.0.7, 256 bits)" 4 "mesa" "vulkan"]
    ["Intel Open Source Technology Center" "Mesa Intel(R) HD Graphics 520 (SKL GT2)" 4 "intel" "vulkan"]
    ["AMD" "AMD Radeon Graphics (RENOIR, DRM 3.40.0, 5.10.0-8-amd64, LLVM 11.0.1)" 8 "amd" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA GeForce GTX 1080/PCIe/SSE2" 8 "nvidia" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 4090/PCIe/SSE2" 32 "nvidia" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA GeForce RTX 3070/PCIe/SSE2" 16 "nvidia" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA Tesla T4/PCIe/SSE2" 8 "nvidia" "vulkan"]
    ["NVIDIA Corporation" "NVIDIA A100-PCIE-40GB/PCIe/SSE2" 32 "nvidia" "vulkan"]
    ["AMD" "AMD Radeon RX 6600 XT (NAVI23, DRM 3.49.0, 6.4.0-arch1-1, LLVM 16.0.6)" 12 "amd" "vulkan"]
    ["AMD" "AMD Radeon RX 7900 XTX (GFX1100, DRM 3.52.0, 6.6.0, LLVM 17.0.6)" 24 "amd" "vulkan"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 2080 Ti/PCIe/SSE2, OpenGL 4.5.0)" 16 "nvidia" "vulkan"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080/PCIe/SSE2, OpenGL 4.5.0)" 16 "nvidia" "vulkan"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1070/PCIe/SSE2, OpenGL 4.5.0)" 8 "nvidia" "vulkan"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6700 XT (NAVY_FLOUNDER, DRM 3.49.0, 6.5.0, LLVM 16.0.6), OpenGL 4.6)" 12 "amd" "vulkan"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7800 XT (GFX1101, DRM 3.54.0, 6.7.0, LLVM 17.0.6), OpenGL 4.6)" 16 "amd" "vulkan"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Mesa Intel(R) UHD Graphics 770 (ADL-S GT1), OpenGL 4.6)" 8 "intel" "vulkan"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Mesa Intel(R) Arc(TM) A770 Graphics (DG2), OpenGL 4.6)" 16 "intel" "vulkan"]
    ["Google Inc. (Google)" "ANGLE (Google, Vulkan 1.3.0 (SwiftShader Device (Subzero) (0x0000C0DE)), SwiftShader driver)" 4 "google" "vulkan"]]
   :mac [["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1, Unspecified Version)" 8 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Pro, Unspecified Version)" 10 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Max, Unspecified Version)" 10 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Ultra, Unspecified Version)" 20 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, Unspecified Version)" 8 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Pro, Unspecified Version)" 12 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Max, Unspecified Version)" 16 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M2 Ultra, Unspecified Version)" 24 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3, Unspecified Version)" 8 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3 Pro, Unspecified Version)" 12 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M3 Max, Unspecified Version)" 16 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4, Unspecified Version)" 8 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Pro, Unspecified Version)" 12 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Max, Unspecified Version)" 16 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M4 Ultra, Unspecified Version)" 24 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5, Unspecified Version)" 10 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5 Pro, Unspecified Version)" 12 "apple" "metal-3"]
    ["Google Inc. (Apple)" "ANGLE (Apple, ANGLE Metal Renderer: Apple M5 Max, Unspecified Version)" 16 "apple" "metal-3"]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) Iris(TM) Plus Graphics 640, OpenGL 4.1)" 4 "intel" ""]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) Iris(TM) Plus Graphics 655, OpenGL 4.1)" 4 "intel" ""]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) UHD Graphics 630, OpenGL 4.1)" 6 "intel" ""]
    ["Google Inc. (Intel Inc.)" "ANGLE (Intel Inc., Intel(R) UHD Graphics 617, OpenGL 4.1)" 4 "intel" ""]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 5500M, OpenGL 4.1)" 12 "amd" ""]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 5300M, OpenGL 4.1)" 8 "amd" ""]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro 560X, OpenGL 4.1)" 6 "amd" ""]
    ["Google Inc. (ATI Technologies Inc.)" "ANGLE (ATI Technologies Inc., AMD Radeon Pro Vega 20, OpenGL 4.1)" 8 "amd" ""]]
   :windows [["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4090, D3D11)" 24 "nvidia" "d3d12"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1650, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Iris(R) Xe Graphics, D3D11)" 8 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 630, D3D11)" 6 "intel" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6700 XT, D3D11)" 12 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 5600 XT, D3D11)" 12 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX Vega 10 Graphics, D3D11)" 8 "amd" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 2060, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Arc(TM) A750 Graphics, D3D12)" 16 "intel" "d3d12"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060 Ti, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070 Ti, D3D11)" 16 "nvidia" "d3d12"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4080, D3D11)" 16 "nvidia" "d3d12"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3050, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3070, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3070 Ti, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080, D3D11)" 16 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3080 Ti, D3D11)" 16 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1660 SUPER, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1660 Ti, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1080, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce GTX 1080 Ti, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060 Laptop GPU, D3D11)" 8 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4060 Laptop GPU, D3D11)" 12 "nvidia" "d3d11"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce RTX 4070 Laptop GPU, D3D11)" 12 "nvidia" "d3d12"]
    ["Google Inc. (NVIDIA Corporation)" "ANGLE (NVIDIA, NVIDIA GeForce MX550, D3D11)" 4 "nvidia" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6600, D3D11)" 12 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6600 XT, D3D11)" 12 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 6800 XT, D3D11)" 16 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7600, D3D11)" 8 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7800 XT, D3D11)" 16 "amd" "d3d12"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 7900 XTX, D3D11)" 24 "amd" "d3d12"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon RX 580, D3D11)" 8 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon Graphics, D3D11)" 8 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon(TM) 780M Graphics, D3D11)" 16 "amd" "d3d11"]
    ["Google Inc. (AMD)" "ANGLE (AMD, AMD Radeon(TM) 680M, D3D11)" 8 "amd" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 620, D3D11)" 4 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 730, D3D11)" 8 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) UHD Graphics 770, D3D11)" 8 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) Iris(R) Plus Graphics, D3D11)" 4 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) HD Graphics 530, D3D11)" 4 "intel" "d3d11"]
    ["Google Inc. (Intel)" "ANGLE (Intel, Intel(R) HD Graphics 630, D3D11)" 4 "intel" "d3d11"]
    ["Google Inc. (Qualcomm)" "ANGLE (Qualcomm, Qualcomm(R) Adreno(TM) X1-85, D3D11)" 12 "qualcomm" "d3d11"]]
   :android [["ARM" "Mali-G78" 8 "arm" "opengl"]
    ["Qualcomm" "Adreno (TM) 730" 8 "qualcomm" "opengl"]
    ["Qualcomm" "Adreno (TM) 618" 8 "qualcomm" "opengl"]
    ["ARM" "Mali-G57" 8 "ARM" "mali-g57"]
    ["Qualcomm" "Adreno (TM) 660" 8 "Qualcomm" "adreno-660"]
    ["Qualcomm" "Adreno (TM) 620" 8 "Qualcomm" "adreno-620"]]
   :iphone [["Apple Inc." "Apple A15 GPU" 6 "apple" "metal-2"]
    ["Apple Inc." "Apple A15 GPU" 6 "apple" "metal-2"]
    ["Apple Inc." "Apple A16 GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A16 GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A17 Pro GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A18 GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A18 Pro GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A19 GPU" 6 "apple" "metal-3"]
    ["Apple Inc." "Apple A19 Pro GPU" 6 "apple" "metal-3"]]})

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

(def- mobile-patterns
  "spider_fingerprint's mobile indicators, in its order."
  ["iphone" "ipad" "ipod" "android" "mobi" "mobile" "touch" "silk" "nexus" "pixel" "huawei" "honor" "xiaomi" "miui"
   "redmi" "oneplus" "samsung" "galaxy" "lenovo" "oppo" "vivo" "realme" "opera mini" "opera mobi" "ucbrowser" "ucweb"
   "baidubrowser" "qqbrowser" "dolfin" "crmo" "fennec" "iemobile" "webos" "blackberry" "bb10" "playbook" "palm" "nokia"])

(defn- profile-for [os]
  (def profiles (get gpu-profiles (case os :mac :mac :windows :windows :android :android :iphone :iphone :ipad :iphone :linux)))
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

(defn- pick [xs] (xs (math/floor (* (math/random) (length xs)))))
(defn- between "A random integer in [lo, hi]." [lo hi] (+ lo (math/floor (* (math/random) (inc (- hi lo))))))

# ------------------------------------------------------------------
# User agent client hints (spider_fingerprint's spoof_user_agent and
# chromey's generate_user_agent_metadata)

(defn- full-version
  ```spider_fingerprint's smart_spoof_chrome_full_version: for the user
  agent's Chrome `version`, a known-good full version of its major (or,
  three times in four when it is the latest major, one near the latest).```
  [version]
  (def latest (get-in versions/versions ["latest" 0]))
  (def major (first (string/split "." version)))
  (def same-major (string/has-prefix? major latest))
  (defn part [s i fallback] (or (scan-number (get (string/split "." s) i "")) fallback))
  (cond
    (and same-major (< (math/random) 0.75))
    (let [build (part latest 2 7000) patch (part latest 3 50) minor (part latest 1 0)
          b (between (max 0 (- build 2000)) (+ build 500))
          patch-upper (if (= (div b 1000) (div build 1000)) (min 30 patch) (min 150 (+ patch 30)))]
      (string/format "%d.%d.%d.%d" (part latest 0 0) (if (zero? minor) 0 (between (max 0 (- minor 2)) (+ minor 2)))
                     b (between 0 patch-upper)))
    (versions/versions major) (pick (versions/versions major))
    same-major latest
    # random_spoofed_version: up to two majors back, each part lowered at random.
    (let [ps (map |(part version $ 0) [0 1 2 3])]
      (string/join (map |(string (- (ps $) (between 0 (if (zero? $) 2 (ps $))))) [0 1 2 3]) "."))))

(defn high-entropy-data
  ```spider_fingerprint's build_high_entropy_data for the user agent `ua`:
  {:architecture :model :bitness :platform :platform-version
  :full-version-list [[brand version] ...] :ua-full-version :mobile}.```
  [ua]
  (def ua (or ua ""))
  (def full (or (get (peg/match '(any (+ (* "Chrome/" (<- (some (if-not (set " \t") 1)))) 1)) ua) 0)
                (get-in versions/versions ["latest" 0])))
  (var chrome-major 0)
  (def [architecture model platform platform-version bitness]
    (cond
      (string/find "Android" ua)
      (let [version (or (some |(when (string/has-prefix? "Android " (string/trim $)) (string/slice (string/trim $) 8))
                              (string/split ";" ua))
                        "13")]
        (set chrome-major (or (scan-number version) 0))
        ["arm" (string/trim (get (string/split ";" ua) 2 "")) "Android" version
         (if (or (string/find "arm64" ua) (string/find "aarch64" ua)) "64" "32")])
      (string/find "Windows NT" ua)
      (let [version (first (string/split ";" (get (string/split "Windows NT " ua) 1 "10.0")))]
        # As spider parses "10.0" for its major: not digits alone, so 0.
        (set chrome-major (if (peg/match '(* (some (range "09")) -1) version) (scan-number version) 0))
        ["x86" "" "Windows" version (if (or (string/find "Win64" ua) (string/find "x64" ua) (string/find "WOW64" ua)) "64" "32")])
      (string/find "Mac OS X" ua)
      (do (set chrome-major (or (scan-number (first (string/split "." full))) 0))
        ["arm" "" "macOS" (if (<= chrome-major 138) "14.6.1" "15.5.0") "64"])
      (string/find "Linux" ua)
      (let [version (string/join (take 3 (string/split "." full)) ".")]
        (set chrome-major (if (peg/match '(* (some (range "09")) -1) version) (scan-number version) 0))
        ["x86" "" "Linux" version (if (or (string/find "x86_64" ua) (string/find "amd64" ua) (string/find "arm64" ua)) "64" "32")])
      ["x86" "" "Unknown" "1.0.0" "64"]))
  (def version (full-version full))
  (def brands (case chrome-major
                143 [["Google Chrome" version] ["Chromium" version] ["Not A(Brand" "24.0.0.0"]]
                142 [["Chromium" version] ["Google Chrome" version] ["Not_A Brand" "99.0.0.0"]]
                141 [["Google Chrome" version] ["Chromium" version] ["Not?A_Brand" "8.0.0.0"]]
                [["Chromium" version] ["Google Chrome" version] ["Not-A.Brand" "8.0.0.0"]]))
  (def lower (string/ascii-lower ua))
  # The first mobile indicator the user agent names is its model.
  (def mobile (get (sort (seq [p :in mobile-patterns :let [at (string/find p lower)] :when at] [at p])) 0))
  {:architecture architecture :model (if mobile (mobile 1) model) :bitness bitness :platform platform
   :platform-version platform-version :full-version-list brands :ua-full-version version :mobile (truthy? mobile)})

(defn- allows-high-entropy?
  "spider_fingerprint's ua_allows_gethighentropy: an Edge or Chrome of 90 or later, an Opera of 76 (64 on Android) or later."
  [ua]
  (def lower (string/ascii-lower (or ua "")))
  (defn major-after [token]
    (when-let [at (string/find token lower)] (scan-number (or (get (peg/match '(<- (some (range "09"))) lower (+ at (length token))) 0) ""))))
  (def android (string/find "android" lower))
  (cond
    (string/find "edg/" lower) (and (not android) (>= (or (major-after "edg/") 0) 90))
    (string/find "opr/" lower) (>= (or (major-after "opr/") 0) (if android 64 76))
    (string/find "chrome/" lower) (>= (or (major-after "chrome/") 0) 90)
    false))

(defn- ua-data-script
  "spider_fingerprint's spoof_user_agent_data_high_entropy_values: navigator.userAgentData as `data` says."
  [data]
  (def brands (string/join (map (fn [[b v]] (string "{brand:'" b "',version:'" (first (string/split "." v)) "'}")) (data :full-version-list)) ","))
  (def full (string/join (map (fn [[b v]] (string "{brand:'" b "',version:'" v "'}")) (data :full-version-list)) ","))
  (string "(()=>{if(typeof NavigatorUAData==='undefined')window.NavigatorUAData=function NavigatorUAData(){};const p=NavigatorUAData.prototype,v=Object.create(p),d={architecture:'"
          (data :architecture) "',bitness:'" (data :bitness) "',model:'" (data :model) "',platformVersion:'" (data :platform-version)
          "',fullVersionList:[" full "],brands:[" brands "],mobile:!1,platform:'" (data :platform)
          "'};Object.defineProperties(v,{brands:{value:d.brands,enumerable:true},mobile:{value:d.mobile,enumerable:true},platform:{value:d.platform,enumerable:true}});Object.defineProperties(p,{brands:{get:function brands(){return this.brands}},mobile:{get:function mobile(){return this.mobile}},platform:{get:function platform(){return this.platform}}});function getHighEntropyValues(keys){keys=Array.isArray(keys)?keys:[];var out={};for(var i=0;i<keys.length;i++){var k=keys[i];if(k==='architecture'||k==='bitness'||k==='model'||k==='platformVersion'||k==='uaFullVersion'||k==='fullVersionList'){out[k]=(k==='uaFullVersion'?'"
          (data :ua-full-version)
          "':d[k]);}}return Promise.resolve(Object.assign({brands:d.brands,mobile:d.mobile,platform:d.platform},out))};Object.defineProperty(p,'getHighEntropyValues',{value:getHighEntropyValues});function toJSON(){return{brands:this.brands,mobile:this.mobile,platform:this.platform}}Object.defineProperty(p,'toJSON',{value:toJSON});const f=()=>v;Object.defineProperty(f,'toString',{value:()=>`function get userAgentData() { [native code] }`});Object.defineProperty(Navigator.prototype,'userAgentData',{get:f,configurable:!0});})();"))

(defn user-agent-override
  ```The DevTools user agent override chromey sends for `ua` (to
  Network.setUserAgentOverride and Emulation.setUserAgentOverride): the
  user agent, the platform its system names, and its client hints
  (userAgentMetadata, from a high-entropy-data of its own).```
  [ua]
  (def lower (string/ascii-lower ua))
  # The leftmost of chromey's platform patterns, the first listed on a tie.
  (def platform (get (first (sort (seq [[i [p name]] :pairs [["ipad" "iPad"] ["ipod" "iPod"] ["iphone" "iPhone"] ["android" "Linux armv8l"]
                                                              ["macintosh" "MacIntel"] ["mac os x" "MacIntel"] ["windows" "Win32"] ["linux" "Linux x86_64"]]
                                         :let [at (string/find p lower)] :when at]
                                     [at i name])))
                     2))
  (def d (high-entropy-data ua))
  (def brands (map (fn [[b v]] {:brand b :version v}) (d :full-version-list)))
  (def metadata (merge {:brands brands :fullVersionList brands :platform (d :platform) :platformVersion (d :platform-version)
                        :architecture (d :architecture) :model (d :model) :mobile (d :mobile) :bitness (d :bitness)}
                       (if (= (d :platform) "Windows") {:wow64 false} {})))
  (merge {:userAgent ua :userAgentMetadata metadata} (if platform {:platform platform} {})))

# ------------------------------------------------------------------
# WebGPU and the screen

(def- gpu-limits
  ```spider_fingerprint's GpuLimits for a Mac and for every other system,
  each name with its value and the jitter with_variation adds (scaled by
  the hardware concurrency), in the order the script lists them.```
  (let [names ["maxTextureDimension1D" "maxTextureDimension2D" "maxTextureDimension3D" "maxTextureArrayLayers" "maxBindGroups"
               "maxBindGroupsPlusVertexBuffers" "maxBindingsPerBindGroup" "maxDynamicUniformBuffersPerPipelineLayout"
               "maxDynamicStorageBuffersPerPipelineLayout" "maxSampledTexturesPerShaderStage" "maxSamplersPerShaderStage"
               "maxStorageBuffersPerShaderStage" "maxStorageTexturesPerShaderStage" "maxUniformBuffersPerShaderStage"
               "maxUniformBufferBindingSize" "maxStorageBufferBindingSize" "minUniformBufferOffsetAlignment"
               "minStorageBufferOffsetAlignment" "maxVertexBuffers" "maxBufferSize" "maxVertexAttributes"
               "maxVertexBufferArrayStride" "maxInterStageShaderVariables" "maxColorAttachments"
               "maxColorAttachmentBytesPerSample" "maxComputeWorkgroupStorageSize" "maxComputeInvocationsPerWorkgroup"
               "maxComputeWorkgroupSizeX" "maxComputeWorkgroupSizeY" "maxComputeWorkgroupSizeZ" "maxComputeWorkgroupsPerDimension"]
        jitter [0 0 0 0 0 2 20 2 2 4 4 2 2 2 4096 65536 0 0 0 0 4 0 2 0 16 4096 128 32 32 8 1024]
        mac [16384 16384 2048 2048 4 24 1000 10 8 16 16 10 8 12 65536 4294967292 256 256 8 4294967296 30 2048 28 8 128 32768 1024 1024 1024 64 65535]
        other [16384 16384 2048 2048 4 32 1000 12 16 32 32 12 12 16 131072 1073741824 256 256 16 4294967296 16 2048 32 8 256 65536 2048 256 256 64 131072]]
    {:mac (map tuple names mac jitter) :other (map tuple names other jitter)}))

(defn- gpu-adapter-script
  "spider_fingerprint's build_gpu_request_adapter_script_from_limits: navigator.gpu's adapter shows `vendor` and `architecture` and the system's limits, varied."
  [os vendor architecture concurrency]
  (def scale (min 1.5 (max 0.5 (/ concurrency 8))))
  (def limits (string/join (seq [[name base jitter] :in (gpu-limits (if (= os :mac) :mac :other))]
                             (string name ":" (string/format "%d" (+ base (between 0 (math/floor (* jitter scale)))))))
                           ","))
  (string "(()=>{try{const g=navigator&&navigator.gpu;if(!g||typeof g.requestAdapter!==\"function\")return;const def=(o,m)=>Object.defineProperties(o,Object.fromEntries(Object.entries(m).map(([k,v])=>[k,{value:v,enumerable:!0,configurable:!0}]))),orig=g.requestAdapter.bind(g),I={vendor:'"
          vendor "',architecture:'" architecture "',device:'',description:''},M={" limits
          "};g.requestAdapter=async opts=>{const a=await orig(opts);if(!a||!a.limits)return a;const lim=a.limits;try{a.info&&def(a.info,I)}catch(_){}try{for(const k of Object.getOwnPropertyNames(lim))if(!(k in M))delete lim[k];def(lim,M)}catch(_){}return a}}catch(_){}})();"))

(defn- screen-script
  ```spider_fingerprint's spoof_screen_script_rng for a desktop viewport
  [`width` `height`] on `os`: the window's and the screen's sizes,
  position, colour depth and pixel ratio as a person's browser shows them.```
  [width height os]
  (def dpr (if (index-of os [:android :iphone :ipad]) 2 1))
  (def iw (between (math/floor (* width 0.7)) (min width 1920)))
  (def ih (between (math/floor (* height 0.75)) height))
  (def oh (+ ih (between 70 90)))
  (def ow (+ iw (between 0 20)))
  (def ah (- height (between 30 60)))
  (def sx (between -200 (+ width 200)))
  (def sy (between -100 (+ height 100)))
  (def cd (if (and (>= width 2560) (>= dpr 2) (not (index-of os [:android :iphone :ipad]))) 30 24))
  (string "(()=>{const iw=new Function('return " iw "'),ih=new Function('return " ih "'),ow=new Function('return " ow
          "'),oh=new Function('return " oh "'),sw=new Function('return " width "'),sh=new Function('return " height
          "'),aw=new Function('return " width "'),ah=new Function('return " ah "'),sx=new Function('return " sx
          "'),sy=new Function('return " sy "'),cd=new Function('return " cd "'),pd=new Function('return " cd
          "'),dpr=new Function('return " dpr "');"
          "[iw,ih,ow,oh,sw,sh,aw,ah,sx,sy,cd,pd,dpr].forEach((f,i)=>Object.defineProperty(f,'toString',{value:()=>`function get ${['innerWidth','innerHeight','outerWidth','outerHeight','width','height','availWidth','availHeight','screenX','screenY','colorDepth','pixelDepth','devicePixelRatio'][i]}() { [native code] }`}));"
          "Object.defineProperty(window,'innerWidth',{get:iw,configurable:!0});"
          "Object.defineProperty(window,'innerHeight',{get:ih,configurable:!0});"
          "Object.defineProperty(window,'outerWidth',{get:ow,configurable:!0});"
          "Object.defineProperty(window,'outerHeight',{get:oh,configurable:!0});"
          "Object.defineProperty(window,'screenX',{get:sx,configurable:!0});"
          "Object.defineProperty(window,'screenY',{get:sy,configurable:!0});"
          "Object.defineProperty(window,'devicePixelRatio',{get:dpr,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'width',{get:sw,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'height',{get:sh,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'availWidth',{get:aw,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'availHeight',{get:ah,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'colorDepth',{get:cd,configurable:!0});"
          "Object.defineProperty(Screen.prototype,'pixelDepth',{get:pd,configurable:!0});"
          "})();"))

# ------------------------------------------------------------------

(defn emulation
  ```What a rendered page runs for the user agent `ua` with `options`
  ({:stealth :fingerprint :init-script :viewport}): {:script :concurrency},
  the script to add to every new document (nil when there is none) and
  the hardware concurrency DevTools is to report (nil without stealth).```
  [ua options]
  (def {:stealth stealth :fingerprint fingerprint :init-script init :viewport viewport} options)
  (def os (agent-os ua))
  (def [vendor renderer concurrency gpu-vendor gpu-architecture] (profile-for os))
  (def chromium (and ua (or (string/find "Chrome/" ua) (string/find "CriOS/" ua) (string/find "Edg/" ua))
                     (not (string/find "Firefox/" ua))))
  (def fp (when fingerprint
            (string (case os :mac canvas-fp-mac :windows canvas-fp-windows canvas-fp-linux) spoof-fingerprint)))
  (def eval-script (when init (string "(()=>{" init "})();")))
  (def stealth-scripts
    (when stealth
      (string (if (= os :unknown) "" patch-speech-synthesis)
              (if (and ua (not= ua "") (allows-high-entropy? ua)) (ua-data-script (high-entropy-data ua)) "")
              disable-dialogs
              (if-let [[w h] viewport] (screen-script w h os) "")
              spoof-permissions-query (media-labels os)
              "(()=>{const h=new Function('return " (inc (math/floor (* 6 (math/random))))
              "');Object.defineProperty(h,'toString',{value:()=>`function get length() { [native code] }`});Object.defineProperty(History.prototype,'length',{get:h,configurable:!0});})();"
              (if chromium hide-chrome remove-chrome) ";" hide-console ";" (worker-override concurrency vendor renderer)
              ";" (gpu-adapter-script os gpu-vendor gpu-architecture concurrency) ";" navigator-script)))
  {:script (cond (or stealth (and fingerprint init)) (string (or fp "") (or stealth-scripts "") (or eval-script ""))
                 eval-script eval-script)
   :concurrency (when stealth concurrency)})
