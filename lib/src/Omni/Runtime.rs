#![allow(non_snake_case)]

use std::cell::RefCell;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

thread_local! {
    static SHUTDOWN_HOOKS: RefCell<Vec<Box<dyn Fn()>>> = RefCell::new(Vec::new());
}

pub fn registerShutdownHook(hook: impl Fn() + 'static) {
    SHUTDOWN_HOOKS.with(|hooks| hooks.borrow_mut().push(Box::new(hook)));
}

fn run_shutdown_hooks() {
    let hooks: Vec<Box<dyn Fn()>> = SHUTDOWN_HOOKS.with(|h| std::mem::take(&mut *h.borrow_mut()));
    for hook in hooks.into_iter().rev() {
        hook();
    }
}

enum OmniStream {
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl OmniStream {
    fn try_clone(&self) -> std::io::Result<Self> {
        match self {
            OmniStream::Unix(s) => s.try_clone().map(OmniStream::Unix),
            OmniStream::Tcp(s) => s.try_clone().map(OmniStream::Tcp),
        }
    }
}

impl Read for OmniStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            OmniStream::Unix(s) => s.read(buf),
            OmniStream::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for OmniStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            OmniStream::Unix(s) => s.write(buf),
            OmniStream::Tcp(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            OmniStream::Unix(s) => s.flush(),
            OmniStream::Tcp(s) => s.flush(),
        }
    }
}

enum OmniAddr {
    Unix(String),
    Tcp(String),
}

fn parse_omni_addr(primary_env: &str, legacy_env: &str) -> Result<OmniAddr, String> {
    let raw = std::env::var(primary_env)
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var(legacy_env).ok().filter(|s| !s.is_empty()))
        .ok_or_else(|| format!("missing {primary_env}"))?;
    if let Some(addr) = raw.strip_prefix("tcp://") {
        Ok(OmniAddr::Tcp(addr.to_owned()))
    } else if let Some(path) = raw.strip_prefix("unix://") {
        Ok(OmniAddr::Unix(path.to_owned()))
    } else {
        Ok(OmniAddr::Unix(raw))
    }
}

#[derive(Clone)]
pub struct Bytes {
    pub data: Vec<u8>,
}

pub struct Writer {
    buf: Vec<u8>,
}

pub struct Reader {
    buf: Vec<u8>,
    pos: usize,
}

#[derive(Clone)]
pub struct Responder {
    inner: Arc<Mutex<Option<mpsc::Sender<Result<Vec<u8>, String>>>>>,
}

pub fn newWriter() -> Writer {
    Writer {
        buf: Vec::with_capacity(128),
    }
}

pub fn finishWriter(w: &mut Writer) -> Bytes {
    Bytes {
        data: w.buf.clone(),
    }
}

pub fn writeU8(w: &mut Writer, v: i64) {
    w.buf.push((v & 0xff) as u8);
}

pub fn writeI32(w: &mut Writer, v: i64) {
    w.buf.extend_from_slice(&(v as i32).to_le_bytes());
}

pub fn writeF64(w: &mut Writer, v: f64) {
    w.buf.extend_from_slice(&v.to_le_bytes());
}

pub fn writeBool(w: &mut Writer, v: bool) {
    w.buf.push(if v { 1 } else { 0 });
}

pub fn writeString(w: &mut Writer, s: &str) {
    let b = s.as_bytes();
    writeI32(w, b.len() as i64);
    w.buf.extend_from_slice(b);
}

pub fn writeBytes(w: &mut Writer, b: &Bytes) {
    writeI32(w, b.data.len() as i64);
    w.buf.extend_from_slice(&b.data);
}

pub fn newReader(b: &Bytes) -> Reader {
    Reader {
        buf: b.data.clone(),
        pos: 0,
    }
}

fn read_exact_slice<'a>(r: &'a mut Reader, n: usize) -> Result<&'a [u8], String> {
    if r.pos + n > r.buf.len() {
        return Err(format!(
            "omnipurs wire EOF: need {} bytes at {}/{}",
            n,
            r.pos,
            r.buf.len()
        ));
    }
    let start = r.pos;
    r.pos += n;
    Ok(&r.buf[start..start + n])
}

pub fn readU8(r: &mut Reader) -> Result<i64, String> {
    Ok(read_exact_slice(r, 1)?[0] as i64)
}

pub fn readI32(r: &mut Reader) -> Result<i64, String> {
    let s = read_exact_slice(r, 4)?;
    Ok(i32::from_le_bytes([s[0], s[1], s[2], s[3]]) as i64)
}

pub fn readF64(r: &mut Reader) -> Result<f64, String> {
    let s = read_exact_slice(r, 8)?;
    Ok(f64::from_le_bytes([
        s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
    ]))
}

pub fn readBool(r: &mut Reader) -> Result<bool, String> {
    Ok(read_exact_slice(r, 1)?[0] != 0)
}

pub fn readString(r: &mut Reader) -> Result<String, String> {
    let n = readI32(r)?;
    if n < 0 {
        return Err(format!("omnipurs negative string length: {n}"));
    }
    let s = read_exact_slice(r, n as usize)?;
    String::from_utf8(s.to_vec()).map_err(|e| format!("invalid utf-8: {e}"))
}

pub fn readBytes(r: &mut Reader) -> Result<Bytes, String> {
    let n = readI32(r)?;
    if n < 0 {
        return Err(format!("omnipurs negative bytes length: {n}"));
    }
    let s = read_exact_slice(r, n as usize)?;
    Ok(Bytes { data: s.to_vec() })
}

pub fn bytesFromUtf8(s: &str) -> Bytes {
    Bytes {
        data: s.as_bytes().to_vec(),
    }
}

pub fn bytesToUtf8(b: &Bytes) -> String {
    String::from_utf8_lossy(&b.data).into_owned()
}

pub fn bytesFromHex(s: &str) -> Bytes {
    let hex_bytes = s.trim().as_bytes();
    let mut out = Vec::with_capacity(hex_bytes.len() / 2);
    let mut i = 0;
    while i + 1 < hex_bytes.len() {
        let hi = hex_nibble(hex_bytes[i]);
        let lo = hex_nibble(hex_bytes[i + 1]);
        out.push((hi << 4) | lo);
        i += 2;
    }
    Bytes { data: out }
}

fn hex_nibble(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

pub fn bytesToHex(b: &Bytes) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(b.data.len() * 2);
    for &byte in &b.data {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

pub fn bytesLength(b: &Bytes) -> i64 {
    b.data.len() as i64
}

pub fn bytesConcat(a: &Bytes, b: &Bytes) -> Bytes {
    let mut data = Vec::with_capacity(a.data.len() + b.data.len());
    data.extend_from_slice(&a.data);
    data.extend_from_slice(&b.data);
    Bytes { data }
}

pub fn replyOk(r: &Responder, payload: &Bytes) {
    if let Ok(mut guard) = r.inner.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(Ok(payload.data.clone()));
        }
    }
}

pub fn replyErr(r: &Responder, msg: &str) {
    if let Ok(mut guard) = r.inner.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(Err(msg.to_owned()));
        }
    }
}

// --- Framed UDS protocol (v1) ---

fn write_frame(
    stream: &mut OmniStream,
    req_id: u32,
    op_id: u16,
    flags: u8,
    status: u8,
    payload: &[u8],
) -> std::io::Result<()> {
    let mut hdr = [0u8; 12];
    hdr[0..4].copy_from_slice(&(payload.len() as u32).to_le_bytes());
    hdr[4..8].copy_from_slice(&req_id.to_le_bytes());
    hdr[8..10].copy_from_slice(&op_id.to_le_bytes());
    hdr[10] = flags;
    hdr[11] = status;
    stream.write_all(&hdr)?;
    if !payload.is_empty() {
        stream.write_all(payload)?;
    }
    stream.flush()
}

fn read_frame(stream: &mut OmniStream) -> std::io::Result<(u32, u16, u8, u8, Vec<u8>)> {
    let mut hdr = [0u8; 12];
    stream.read_exact(&mut hdr)?;
    let p_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    let req_id = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
    let op_id = u16::from_le_bytes([hdr[8], hdr[9]]);
    let flags = hdr[10];
    let status = hdr[11];
    let mut payload = vec![0u8; p_len];
    if p_len > 0 {
        stream.read_exact(&mut payload)?;
    }
    Ok((req_id, op_id, flags, status, payload))
}

fn client_handshake(stream: &mut OmniStream) -> Result<(), String> {
    let hash = std::env::var("OMNI_SCHEMA_HASH").unwrap_or_default();
    let hb = hash.as_bytes();
    let mut buf = Vec::with_capacity(7 + hb.len());
    buf.extend_from_slice(b"OMNI");
    buf.push(1);
    buf.extend_from_slice(&(hb.len() as u16).to_le_bytes());
    buf.extend_from_slice(hb);
    stream.write_all(&buf).map_err(|e| e.to_string())?;
    stream.flush().map_err(|e| e.to_string())?;

    let mut st = [0u8; 1];
    stream.read_exact(&mut st).map_err(|e| e.to_string())?;
    if st[0] != 0 {
        let mut lbuf = [0u8; 2];
        stream.read_exact(&mut lbuf).map_err(|e| e.to_string())?;
        let mlen = u16::from_le_bytes(lbuf) as usize;
        let mut msg = vec![0u8; mlen];
        stream.read_exact(&mut msg).map_err(|e| e.to_string())?;
        return Err(format!(
            "omnipurs handshake rejected: {}",
            String::from_utf8_lossy(&msg)
        ));
    }
    Ok(())
}

fn server_handshake(stream: &mut OmniStream) -> Result<(), String> {
    let mut hdr = [0u8; 7];
    stream.read_exact(&mut hdr).map_err(|e| e.to_string())?;
    let hlen = u16::from_le_bytes([hdr[5], hdr[6]]) as usize;
    let mut hash_bytes = vec![0u8; hlen];
    if hlen > 0 {
        stream
            .read_exact(&mut hash_bytes)
            .map_err(|e| e.to_string())?;
    }
    if &hdr[0..4] != b"OMNI" || hdr[4] != 1 {
        let msg = b"invalid protocol magic or version";
        let mut resp = Vec::with_capacity(3 + msg.len());
        resp.push(1);
        resp.extend_from_slice(&(msg.len() as u16).to_le_bytes());
        resp.extend_from_slice(msg);
        let _ = stream.write_all(&resp);
        return Err("invalid protocol magic or version".into());
    }
    let expected = std::env::var("OMNI_SCHEMA_HASH").unwrap_or_default();
    let got = String::from_utf8_lossy(&hash_bytes);
    if !expected.is_empty() && got != expected {
        let msg = format!("schema hash mismatch: got {got} expected {expected}");
        let mb = msg.as_bytes();
        let mut resp = Vec::with_capacity(3 + mb.len());
        resp.push(1);
        resp.extend_from_slice(&(mb.len() as u16).to_le_bytes());
        resp.extend_from_slice(mb);
        let _ = stream.write_all(&resp);
        return Err(msg);
    }
    stream.write_all(&[0u8]).map_err(|e| e.to_string())?;
    stream.flush().map_err(|e| e.to_string())
}

fn peer_map() -> &'static Mutex<HashMap<String, OmniStream>> {
    static PEERS: OnceLock<Mutex<HashMap<String, OmniStream>>> = OnceLock::new();
    PEERS.get_or_init(|| Mutex::new(HashMap::new()))
}

static REQ_SEQ: AtomicU32 = AtomicU32::new(1);

fn call_peer_sync(target: &str, op_id: u16, payload: &[u8]) -> Result<Vec<u8>, String> {
    let mut map = peer_map().lock().map_err(|e| e.to_string())?;
    if !map.contains_key(target) {
        let upper = target.to_uppercase();
        let endpoint = parse_omni_addr(
            &format!("OMNI_ADDR_{upper}"),
            &format!("OMNI_SOCK_{upper}"),
        )?;
        let mut last_err = String::new();
        let mut connected = None;
        for _ in 0..50 {
            let attempt = match &endpoint {
                OmniAddr::Unix(p) => UnixStream::connect(p).map(OmniStream::Unix),
                OmniAddr::Tcp(a) => TcpStream::connect(a).map(|s| {
                    let _ = s.set_nodelay(true);
                    OmniStream::Tcp(s)
                }),
            };
            match attempt {
                Ok(mut s) => {
                    client_handshake(&mut s)?;
                    connected = Some(s);
                    break;
                }
                Err(e) => {
                    last_err = e.to_string();
                    thread::sleep(Duration::from_millis(20));
                }
            }
        }
        let stream = connected.ok_or_else(|| format!("connect ({target}): {last_err}"))?;
        map.insert(target.to_owned(), stream);
    }

    let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
    let stream = map.get_mut(target).unwrap();
    if let Err(e) = write_frame(stream, req_id, op_id, 0, 0, payload) {
        map.remove(target);
        return Err(e.to_string());
    }
    match read_frame(stream) {
        Ok((_rid, _op, _flags, status, body)) => {
            if status != 0 {
                Err(String::from_utf8_lossy(&body).into_owned())
            } else {
                Ok(body)
            }
        }
        Err(e) => {
            map.remove(target);
            Err(e.to_string())
        }
    }
}

pub fn callUdsImpl(
    target: &str,
    op_id: i64,
    site: &str,
    payload: &Bytes,
    on_err: impl Fn(String),
    on_ok: impl Fn(Bytes),
) {
    let start = Instant::now();
    match call_peer_sync(target, op_id as u16, &payload.data) {
        Ok(reply) => {
            if std::env::var("OMNI_TRACE").as_deref() == Ok("1") {
                let self_name =
                    std::env::var("OMNI_SELF").unwrap_or_else(|_| "rust".to_owned());
                let ms = start.elapsed().as_secs_f64() * 1000.0;
                eprintln!(
                    "[ipc] {} -> {}#{} ({}) in={}B out={}B {:.2}ms",
                    self_name,
                    target,
                    op_id,
                    site,
                    payload.data.len(),
                    reply.len(),
                    ms
                );
            }
            on_ok(Bytes { data: reply });
        }
        Err(msg) => on_err(msg),
    }
}

struct IncomingReq {
    op_id: u16,
    payload: Vec<u8>,
    reply_tx: mpsc::Sender<Result<Vec<u8>, String>>,
}

fn spawn_conn_handler(mut stream: OmniStream, req_tx_conn: mpsc::Sender<IncomingReq>) {
    thread::spawn(move || {
        if server_handshake(&mut stream).is_err() {
            return;
        }
        let Ok(mut writer) = stream.try_clone() else {
            return;
        };
        let (write_tx, write_rx) = mpsc::channel::<(u32, u16, u8, Vec<u8>)>();
        thread::spawn(move || {
            for (rid, oid, status, body) in write_rx {
                if write_frame(&mut writer, rid, oid, 0, status, &body).is_err() {
                    break;
                }
            }
        });

        loop {
            let Ok((req_id, op_id, _flags, _status, payload)) = read_frame(&mut stream) else {
                break;
            };
            let (reply_tx, reply_rx) = mpsc::channel::<Result<Vec<u8>, String>>();
            if req_tx_conn
                .send(IncomingReq {
                    op_id,
                    payload,
                    reply_tx,
                })
                .is_err()
            {
                break;
            }
            let write_tx_one = write_tx.clone();
            thread::spawn(move || {
                let res = reply_rx
                    .recv()
                    .unwrap_or_else(|_| Err("handler dropped responder".into()));
                match res {
                    Ok(bytes) => {
                        let _ = write_tx_one.send((req_id, op_id, 0, bytes));
                    }
                    Err(msg) => {
                        let _ = write_tx_one.send((req_id, op_id, 1, msg.into_bytes()));
                    }
                }
            });
        }
    });
}

pub fn serveUdsImpl(handler: impl Fn(i64, Bytes, Responder)) -> Result<(), String> {
    let endpoint = parse_omni_addr("OMNI_LISTEN", "OMNI_LISTEN_SOCK")?;
    let (req_tx, req_rx) = mpsc::channel::<IncomingReq>();
    let unix_cleanup = match &endpoint {
        OmniAddr::Unix(p) => Some(p.clone()),
        OmniAddr::Tcp(_) => None,
    };

    match endpoint {
        OmniAddr::Unix(sock_path) => {
            let _ = std::fs::remove_file(&sock_path);
            let listener = UnixListener::bind(&sock_path)
                .map_err(|e| format!("bind unix {sock_path}: {e}"))?;
            thread::spawn(move || {
                for incoming in listener.incoming() {
                    if let Ok(stream) = incoming {
                        spawn_conn_handler(OmniStream::Unix(stream), req_tx.clone());
                    }
                }
            });
        }
        OmniAddr::Tcp(addr) => {
            let listener =
                TcpListener::bind(&addr).map_err(|e| format!("bind tcp {addr}: {e}"))?;
            thread::spawn(move || {
                for incoming in listener.incoming() {
                    if let Ok(stream) = incoming {
                        let _ = stream.set_nodelay(true);
                        spawn_conn_handler(OmniStream::Tcp(stream), req_tx.clone());
                    }
                }
            });
        }
    }

    for req in req_rx {
        let responder = Responder {
            inner: Arc::new(Mutex::new(Some(req.reply_tx))),
        };
        handler(req.op_id as i64, Bytes { data: req.payload }, responder);
    }

    run_shutdown_hooks();
    if let Some(p) = unix_cleanup {
        let _ = std::fs::remove_file(p);
    }
    Ok(())
}
