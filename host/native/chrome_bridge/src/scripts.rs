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
    format!("document.querySelectorAll('audio,video').forEach(media=>{{media.muted={muted};}})")
}
