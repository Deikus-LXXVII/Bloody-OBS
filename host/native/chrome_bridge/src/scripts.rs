use serde_json::Value;

pub const OBS_STUDIO_SHIM: &str = "(()=>{if(window.obsstudio)return;window.obsstudio={\
pluginVersion:'2.24.0',\
getControlLevel(callback){if(typeof callback==='function')callback(0);},\
onVisibilityChange:null,\
onActiveChange:null};})()";

pub fn custom_css(css: &str) -> String {
    format!(
        "(()=>{{window.__bobsCustomCss={literal};\
const apply=()=>{{const parent=document.head||document.documentElement;if(!parent)return;\
let style=document.getElementById('__bobs_custom_css');\
if(!style){{style=document.createElement('style');style.id='__bobs_custom_css';}}\
style.textContent=window.__bobsCustomCss;parent.appendChild(style);}};\
apply();document.addEventListener('DOMContentLoaded',apply,{{once:true}});\
window.addEventListener('load',apply,{{once:true}});}})()",
        literal = Value::from(css)
    )
}

pub fn visibility(visible: bool) -> String {
    format!(
        "(()=>{{const visible={visible};const studio=window.obsstudio;\
if(studio&&typeof studio.onVisibilityChange==='function')studio.onVisibilityChange(visible);\
if(studio&&typeof studio.onActiveChange==='function')studio.onActiveChange(visible);\
window.dispatchEvent(new CustomEvent('obsSourceVisibleChanged',{{detail:{{visible}}}}));\
window.dispatchEvent(new CustomEvent('obsSourceActiveChanged',{{detail:{{active:visible}}}}));}})()"
    )
}

pub fn mute(muted: bool) -> String {
    format!("({APPLY_MUTE})(window,{muted})")
}

const APPLY_MUTE: &str = "function applyMute(window,muted){let audio=window.__bobsAudio;\
if(audio||muted){\
if(!audio){\
const {document,HTMLMediaElement,Document,MutationObserver,Node}=window;\
const prototype=HTMLMediaElement.prototype;\
const native=Object.getOwnPropertyDescriptor(prototype,'muted');\
let wanted=new WeakMap();const held=new Set();\
const silence=media=>{if(audio.muted&&media instanceof HTMLMediaElement){\
if(!wanted.has(media)){wanted.set(media,native.get.call(media));held.add(new WeakRef(media));}\
native.set.call(media,true);}return media;};\
const sweep=root=>{silence(root);root.querySelectorAll('audio,video').forEach(silence);};\
Object.defineProperty(prototype,'muted',{configurable:true,enumerable:true,\
get(){return native.get.call(this);},\
set(value){if(!audio.muted){native.set.call(this,value);return;}silence(this);wanted.set(this,Boolean(value));}});\
const play=prototype.play;\
prototype.play=function(...options){silence(this);return play.apply(this,options);};\
const createElement=Document.prototype.createElement;\
Document.prototype.createElement=function(...options){return silence(createElement.apply(this,options));};\
window.Audio=new Proxy(window.Audio,{construct(target,options,derived){return silence(Reflect.construct(target,options,derived));}});\
new MutationObserver(records=>records.forEach(record=>record.addedNodes.forEach(node=>{\
if(audio.muted&&node.nodeType===Node.ELEMENT_NODE)sweep(node);}))).observe(document,{childList:true,subtree:true});\
audio=window.__bobsAudio={muted:false,apply(next){audio.muted=next;\
if(next){document.querySelectorAll('audio,video').forEach(silence);return;}\
held.forEach(reference=>{const media=reference.deref();if(media)native.set.call(media,wanted.get(media));});\
held.clear();wanted=new WeakMap();}};}\
audio.apply(muted);}\
Array.from(window.frames).forEach(child=>{try{applyMute(child,muted);}catch{}});}";
