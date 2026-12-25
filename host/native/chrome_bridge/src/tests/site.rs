use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

const OVERLAY: &str = r#"<!doctype html><meta charset="utf-8"><style>
html,body{margin:0;padding:0;background:transparent;overflow:hidden}
div,button,input{position:absolute;box-sizing:border-box;margin:0;padding:0;border:0;border-radius:0;outline:none;appearance:none;width:40px;height:40px}
</style><body>
<div id="opaque" style="left:10px;top:10px;background:rgb(255,0,0)"></div>
<div id="translucent" style="left:70px;top:10px;background:rgba(0,0,255,0.5)"></div>
<div id="mixed" style="left:130px;top:10px;background:rgba(200,100,50,0.25)"></div>
<div id="script" style="left:190px;top:10px"></div>
<div id="studio" style="left:250px;top:10px"></div>
<button id="click" style="left:10px;top:70px;background:rgb(255,0,0)"></button>
<input id="keys" style="left:70px;top:70px;background:rgb(255,0,0);color:transparent;caret-color:transparent">
<div id="wheel" style="left:130px;top:70px;background:rgb(255,0,0)"></div>
<div id="evaluated" style="left:190px;top:70px;background:rgb(255,0,0)"></div>
<div id="visibility" style="left:250px;top:70px;background:rgb(255,0,0)"></div>
<script>
const paint=(id,color)=>{document.getElementById(id).style.background=color};
paint('script','rgb(0,255,0)');
if(window.obsstudio&&window.obsstudio.pluginVersion)paint('studio','rgb(0,255,0)');
document.getElementById('click').addEventListener('click',()=>paint('click','rgb(0,255,0)'));
document.getElementById('keys').addEventListener('input',event=>{if(event.target.value==='q')paint('keys','rgb(0,255,0)')});
document.getElementById('keys').addEventListener('keydown',event=>{if(event.key==='Enter')paint('keys','rgb(0,0,255)')});
document.getElementById('wheel').addEventListener('wheel',event=>{if(event.deltaY>0)paint('wheel','rgb(0,255,0)')});
window.obsstudio.onVisibilityChange=visible=>paint('visibility',visible?'rgb(0,255,0)':'rgb(0,0,255)');
</script>"#;

const SECOND: &str = r#"<!doctype html><style>html,body{margin:0;background:transparent}
div{position:absolute;left:10px;top:10px;width:40px;height:40px;background:rgb(0,255,255)}</style><div id="opaque"></div>"#;

const MEDIA: &str = r#"<!doctype html><style>html,body{margin:0;background:transparent}
div{position:absolute;left:10px;top:10px;width:40px;height:40px;background:rgb(255,0,0)}</style>
<div id="report"></div><video id="preset" muted></video><audio id="plain"></audio>
<iframe srcdoc="<audio id=inner></audio>" style="position:absolute;left:100px;top:100px;width:10px;height:10px;border:0"></iframe>
<script>window.early=new Audio();window.mutedAtLoad=new Audio().muted;</script>"#;

pub struct Site {
    port: u16,
    stopping: Arc<AtomicBool>,
    server: Option<JoinHandle<()>>,
}

fn serve(stream: TcpStream) {
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .and_then(|()| stream.set_write_timeout(Some(Duration::from_secs(5))))
        .expect("socket timeouts");
    let mut reader = BufReader::new(stream);
    let mut request = String::new();
    if reader.read_line(&mut request).is_err() || request.is_empty() {
        return;
    }
    let mut header = String::new();
    while reader.read_line(&mut header).is_ok_and(|length| length > 2) {
        header.clear();
    }
    let body = match request.split_whitespace().nth(1) {
        Some("/second") => SECOND,
        Some("/media") => MEDIA,
        _ => OVERLAY,
    };
    let _browser_went_away = write!(
        reader.get_mut(),
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
}

impl Site {
    pub fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("address").port();
        let stopping = Arc::new(AtomicBool::new(false));
        let stop = Arc::clone(&stopping);
        let server = thread::spawn(move || {
            for stream in listener.incoming() {
                if stop.load(Ordering::Acquire) {
                    break;
                }
                if let Ok(stream) = stream {
                    thread::spawn(move || serve(stream));
                }
            }
        });
        Self {
            port,
            stopping,
            server: Some(server),
        }
    }

    pub fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }
}

impl Drop for Site {
    fn drop(&mut self) {
        self.stopping.store(true, Ordering::Release);
        let _wake = TcpStream::connect(("127.0.0.1", self.port));
        if let Some(server) = self.server.take() {
            server.join().expect("server thread");
        }
    }
}
