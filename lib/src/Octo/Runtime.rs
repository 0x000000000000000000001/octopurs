#![allow(non_snake_case)]

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

#[derive(Clone, Default)]
pub struct HttpContextRaw {
    pub method: String,
    pub path: String,
    pub authBearer: String,
    pub sessionCookie: String,
    pub userAgent: String,
    pub remoteAddr: String,
    pub traceId: String,
    pub clientId: String,
}

#[derive(Clone)]
pub struct ParLatch {
    rem: Arc<std::sync::atomic::AtomicI64>,
}

pub fn newParLatch(n: i64) -> ParLatch {
    ParLatch {
        rem: Arc::new(std::sync::atomic::AtomicI64::new(n)),
    }
}

pub fn countDownParLatch(l: &ParLatch) -> bool {
    l.rem.fetch_sub(1, Ordering::SeqCst) == 1
}

pub fn parRunTwo(a: impl Fn() + Send + Sync, b: impl Fn() + Send + Sync) {
    let parent_timeout = CURRENT_TIMEOUT_MS.with(|c| *c.borrow());
    let parent_cancel = CURRENT_CANCEL_CTRL.with(|c| c.borrow().clone());
    let parent_ctx = CURRENT_HTTP_CTX.with(|c| c.borrow().clone());
    thread::scope(|s| {
        let pc1 = parent_cancel.clone();
        let hx1 = parent_ctx.clone();
        s.spawn(move || {
            CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = parent_timeout);
            CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = pc1);
            CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = hx1);
            a();
            CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
            CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
            CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
        });
        s.spawn(move || {
            CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = parent_timeout);
            CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = parent_cancel);
            CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = parent_ctx);
            b();
            CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
            CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
            CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
        });
    });
}

struct ReqCtrl {
    cancelled: AtomicBool,
    credits: Mutex<i64>,
    credit_cv: Condvar,
}

fn stream_window_size() -> i64 {
    std::env::var("OCTO_STREAM_WINDOW")
        .ok()
        .and_then(|s| s.parse::<i64>().ok())
        .filter(|&n| n > 0)
        .unwrap_or(64)
}

impl ReqCtrl {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: AtomicBool::new(false),
            credits: Mutex::new(stream_window_size()),
            credit_cv: Condvar::new(),
        })
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.credit_cv.notify_all();
    }

    fn add_credits(&self, n: i64) {
        if n <= 0 {
            return;
        }
        if let Ok(mut g) = self.credits.lock() {
            *g += n;
            self.credit_cv.notify_all();
        }
    }

    fn acquire_credit(&self) -> bool {
        if let Ok(mut g) = self.credits.lock() {
            while *g <= 0 {
                if self.cancelled.load(Ordering::SeqCst) {
                    return false;
                }
                g = match self.credit_cv.wait(g) {
                    Ok(guard) => guard,
                    Err(_) => return false,
                };
            }
            if self.cancelled.load(Ordering::SeqCst) {
                return false;
            }
            *g -= 1;
            return true;
        }
        false
    }
}

thread_local! {
    static SHUTDOWN_HOOKS: RefCell<Vec<Box<dyn Fn()>>> = RefCell::new(Vec::new());
    static CURRENT_HTTP_CTX: RefCell<HttpContextRaw> = RefCell::new(HttpContextRaw::default());
    static CURRENT_CANCEL_CTRL: RefCell<Option<Arc<ReqCtrl>>> = RefCell::new(None);
    static CURRENT_TIMEOUT_MS: RefCell<i64> = RefCell::new(0);
}

pub fn isCancelledImpl() -> bool {
    CURRENT_CANCEL_CTRL.with(|c| {
        c.borrow()
            .as_ref()
            .map(|ctrl| ctrl.cancelled.load(Ordering::SeqCst))
            .unwrap_or(false)
    })
}

pub fn pushTimeoutMs(ms: i64) -> i64 {
    CURRENT_TIMEOUT_MS.with(|c| {
        let prev = *c.borrow();
        *c.borrow_mut() = ms;
        prev
    })
}

pub fn popTimeoutMs(prev: i64) {
    CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = prev);
}

pub fn getHttpContextImpl() -> HttpContextRaw {
    CURRENT_HTTP_CTX.with(|c| c.borrow().clone())
}

pub fn setBrowserAuthTokenImpl(_tok: &str) {}

pub fn registerBrowserPushImpl(_push_id: i64, _handler: impl Fn(Vec<u8>)) {}

pub fn subscribeChannelImpl(_chan_name: &str, _handler: impl Fn(Vec<u8>)) -> i64 {
    0
}

pub fn unsubscribeChannelImpl(_sub_id: i64) {}

// --- Gateway Push Hub (WS + SSE) & Cross-Worker UDS Push Relay ---

enum PushSinkKind {
    Sse(Arc<Mutex<TcpStream>>),
    Ws(Arc<Mutex<TcpStream>>),
}

struct PushSink {
    client_id: String,
    kind: PushSinkKind,
}

#[derive(Default)]
struct PushHubState {
    sinks: HashMap<u64, PushSink>,
    user_by_cid: HashMap<String, String>,
    topics_by_cid: HashMap<String, HashSet<String>>,
}

static PUSH_HUB_ACTIVE: AtomicBool = AtomicBool::new(false);
static PUSH_SINK_SEQ: AtomicU64 = AtomicU64::new(1);

fn push_hub() -> &'static Mutex<PushHubState> {
    static HUB: OnceLock<Mutex<PushHubState>> = OnceLock::new();
    HUB.get_or_init(|| Mutex::new(PushHubState::default()))
}

fn b64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i] as u32;
        let b1 = if i + 1 < input.len() { input[i + 1] as u32 } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if i + 1 < input.len() {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if i + 2 < input.len() {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        i += 3;
    }
    out
}

fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h: [u32; 5] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0];
    let bit_len = (data.len() as u64) * 8;
    let mut msg = data.to_vec();
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());
    for chunk in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([chunk[4 * i], chunk[4 * i + 1], chunk[4 * i + 2], chunk[4 * i + 3]]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let [mut a, mut b, mut c, mut d, mut e] = h;
        for i in 0..80 {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A827999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1BBCDCu32),
                _ => (b ^ c ^ d, 0xCA62C1D6u32),
            };
            let temp = a.rotate_left(5).wrapping_add(f).wrapping_add(e).wrapping_add(k).wrapping_add(w[i]);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
    }
    let mut out = [0u8; 20];
    for (i, word) in h.iter().enumerate() {
        out[4 * i..4 * i + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

fn write_ws_binary(stream: &mut TcpStream, payload: &[u8]) -> std::io::Result<()> {
    let mut hdr = Vec::with_capacity(10);
    hdr.push(0x82);
    let n = payload.len();
    if n < 126 {
        hdr.push(n as u8);
    } else if n <= 65535 {
        hdr.push(126);
        hdr.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        hdr.push(127);
        hdr.extend_from_slice(&(n as u64).to_be_bytes());
    }
    stream.write_all(&hdr)?;
    if !payload.is_empty() {
        stream.write_all(payload)?;
    }
    stream.flush()
}

fn read_ws_message(stream: &mut TcpStream, max_bytes: usize) -> std::io::Result<(u8, Vec<u8>)> {
    let mut h2 = [0u8; 2];
    stream.read_exact(&mut h2)?;
    let opcode = h2[0] & 0x0f;
    let masked = (h2[1] & 0x80) != 0;
    let mut len = (h2[1] & 0x7f) as usize;
    if len == 126 {
        let mut ext = [0u8; 2];
        stream.read_exact(&mut ext)?;
        len = u16::from_be_bytes(ext) as usize;
    } else if len == 127 {
        let mut ext = [0u8; 8];
        stream.read_exact(&mut ext)?;
        len = u64::from_be_bytes(ext) as usize;
    }
    if len > max_bytes {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "ws frame too large"));
    }
    let mut mask = [0u8; 4];
    if masked {
        stream.read_exact(&mut mask)?;
    }
    let mut body = vec![0u8; len];
    if len > 0 {
        stream.read_exact(&mut body)?;
        if masked {
            for (i, b) in body.iter_mut().enumerate() {
                *b ^= mask[i & 3];
            }
        }
    }
    Ok((opcode, body))
}

fn register_push_sink(client_id: String, kind: PushSinkKind) -> u64 {
    let id = PUSH_SINK_SEQ.fetch_add(1, Ordering::Relaxed);
    if let Ok(mut hub) = push_hub().lock() {
        hub.sinks.insert(id, PushSink { client_id, kind });
    }
    id
}

fn unregister_push_sink(id: u64) {
    if let Ok(mut hub) = push_hub().lock() {
        if let Some(removed) = hub.sinks.remove(&id) {
            if !removed.client_id.is_empty() {
                let cid = removed.client_id;
                let has_other = hub.sinks.values().any(|s| s.client_id == cid);
                if !has_other {
                    hub.user_by_cid.remove(&cid);
                    hub.topics_by_cid.remove(&cid);
                }
            }
        }
    }
}

pub fn bindClientUserImpl(uid: &str) {
    let cid = CURRENT_HTTP_CTX.with(|c| c.borrow().clientId.clone());
    if cid.is_empty() {
        return;
    }
    if let Ok(mut hub) = push_hub().lock() {
        if uid.is_empty() {
            hub.user_by_cid.remove(&cid);
        } else {
            hub.user_by_cid.insert(cid, uid.to_owned());
        }
    }
}

pub fn joinClientTopicImpl(topic: &str) {
    let cid = CURRENT_HTTP_CTX.with(|c| c.borrow().clientId.clone());
    if cid.is_empty() || topic.is_empty() {
        return;
    }
    if let Ok(mut hub) = push_hub().lock() {
        hub.topics_by_cid.entry(cid).or_default().insert(topic.to_owned());
    }
}

pub fn leaveClientTopicImpl(topic: &str) {
    let cid = CURRENT_HTTP_CTX.with(|c| c.borrow().clientId.clone());
    if cid.is_empty() || topic.is_empty() {
        return;
    }
    if let Ok(mut hub) = push_hub().lock() {
        if let Some(set) = hub.topics_by_cid.get_mut(&cid) {
            set.remove(topic);
        }
    }
}

fn encode_octo_frame_bytes(req_id: u32, op_id: u16, flags: u8, status: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(12 + payload.len());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(&req_id.to_le_bytes());
    out.extend_from_slice(&op_id.to_le_bytes());
    out.push(flags);
    out.push(status);
    out.extend_from_slice(payload);
    out
}

fn deliver_push_local(aud_kind: u8, aud_key: &str, frame_kind: u8, route_key: &str, payload: &[u8]) {
    let matched: Vec<(u64, bool, Arc<Mutex<TcpStream>>)> = {
        let Ok(hub) = push_hub().lock() else { return };
        hub.sinks
            .iter()
            .filter_map(|(&id, s)| {
                let ok = match aud_kind {
                    0 => true,
                    1 => !s.client_id.is_empty() && s.client_id == aud_key,
                    2 => !s.client_id.is_empty()
                        && hub.user_by_cid.get(&s.client_id).map(|u| u.as_str()) == Some(aud_key),
                    3 => hub
                        .topics_by_cid
                        .get(&s.client_id)
                        .map(|ts| ts.contains(aud_key))
                        .unwrap_or(false),
                    _ => false,
                };
                if !ok {
                    return None;
                }
                match &s.kind {
                    PushSinkKind::Sse(st) => Some((id, true, Arc::clone(st))),
                    PushSinkKind::Ws(st) => Some((id, false, Arc::clone(st))),
                }
            })
            .collect()
    };

    for (id, is_sse, stream_arc) in matched {
        let send_res = if let Ok(mut st) = stream_arc.lock() {
            if is_sse {
                let tag = if frame_kind == 1 { "c" } else { "p" };
                let b64 = b64_encode(payload);
                let line = format!("event: octo\ndata: {tag}:{route_key}:{b64}\n\n");
                st.write_all(line.as_bytes()).and_then(|_| st.flush())
            } else if frame_kind == 0 {
                let pid = route_key.parse::<u16>().unwrap_or(0);
                let frame = encode_octo_frame_bytes(0, pid, 7, 0, payload);
                write_ws_binary(&mut st, &frame)
            } else {
                let rk = route_key.as_bytes();
                let mut body = Vec::with_capacity(2 + rk.len() + payload.len());
                body.extend_from_slice(&(rk.len() as u16).to_le_bytes());
                body.extend_from_slice(rk);
                body.extend_from_slice(payload);
                let frame = encode_octo_frame_bytes(0, 0, 8, 0, &body);
                write_ws_binary(&mut st, &frame)
            }
        } else {
            Err(std::io::Error::new(std::io::ErrorKind::Other, "lock poisoned"))
        };
        if send_res.is_err() {
            unregister_push_sink(id);
        }
    }
}

fn b64_decode(s: &str) -> Option<Vec<u8>> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let bytes: Vec<u8> = s.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    if bytes.len() % 4 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity((bytes.len() / 4) * 3);
    for chunk in bytes.chunks_exact(4) {
        let a = val(chunk[0])?;
        let b = val(chunk[1])?;
        out.push((a << 2) | (b >> 4));
        if chunk[2] != b'=' {
            let c = val(chunk[2])?;
            out.push((b << 4) | (c >> 2));
            if chunk[3] != b'=' {
                let d = val(chunk[3])?;
                out.push((c << 6) | d);
            }
        }
    }
    Some(out)
}

fn encode_push_relay_pkt(aud_kind: u8, aud_key: &str, frame_kind: u8, route_key: &str, payload: &[u8]) -> Vec<u8> {
    let ak = aud_key.as_bytes();
    let rk = route_key.as_bytes();
    let mut pkt = Vec::with_capacity(1 + 2 + ak.len() + 1 + 2 + rk.len() + 4 + payload.len());
    pkt.push(aud_kind);
    pkt.extend_from_slice(&(ak.len() as u16).to_le_bytes());
    pkt.extend_from_slice(ak);
    pkt.push(frame_kind);
    pkt.extend_from_slice(&(rk.len() as u16).to_le_bytes());
    pkt.extend_from_slice(rk);
    pkt.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    pkt.extend_from_slice(payload);
    pkt
}

fn decode_push_relay_pkt(pkt: &[u8]) -> Option<(u8, String, u8, String, Vec<u8>)> {
    if pkt.len() < 3 {
        return None;
    }
    let aud_kind = pkt[0];
    let aud_len = u16::from_le_bytes([pkt[1], pkt[2]]) as usize;
    let mut off = 3;
    if pkt.len() < off + aud_len + 3 {
        return None;
    }
    let aud_key = String::from_utf8_lossy(&pkt[off..off + aud_len]).into_owned();
    off += aud_len;
    let frame_kind = pkt[off];
    let route_len = u16::from_le_bytes([pkt[off + 1], pkt[off + 2]]) as usize;
    off += 3;
    if pkt.len() < off + route_len + 4 {
        return None;
    }
    let route_key = String::from_utf8_lossy(&pkt[off..off + route_len]).into_owned();
    off += route_len;
    let p_len = u32::from_le_bytes([pkt[off], pkt[off + 1], pkt[off + 2], pkt[off + 3]]) as usize;
    off += 4;
    if pkt.len() < off + p_len {
        return None;
    }
    Some((aud_kind, aud_key, frame_kind, route_key, pkt[off..off + p_len].to_vec()))
}

struct PushBrokerCfg {
    addr: String,
    user: String,
    pass: String,
    channel: String,
}

static PUSH_REPLICA_ID: OnceLock<String> = OnceLock::new();
static PUSH_PUB_CONN: OnceLock<Mutex<Option<TcpStream>>> = OnceLock::new();

fn push_replica_id() -> &'static str {
    PUSH_REPLICA_ID.get_or_init(|| {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let pid = std::process::id() as u128;
        format!("{:016x}", (nanos ^ (pid.wrapping_mul(0x9e37_79b9_7f4a_7c15))) as u64)
    })
}

fn parse_push_broker_uri() -> Option<PushBrokerCfg> {
    let raw = std::env::var("OCTO_PUSH_BROKER").ok()?;
    let raw = raw.trim();
    let mut rest = raw.strip_prefix("redis://")?;
    let mut user = String::new();
    let mut pass = String::new();
    if let Some(at) = rest.rfind('@') {
        let auth = &rest[..at];
        rest = &rest[at + 1..];
        if let Some(col) = auth.find(':') {
            user = auth[..col].to_owned();
            pass = auth[col + 1..].to_owned();
        } else {
            pass = auth.to_owned();
        }
    }
    let mut channel = String::new();
    if let Some(sl) = rest.find('/') {
        channel = rest[sl + 1..].trim_start_matches('/').to_owned();
        rest = &rest[..sl];
    }
    let addr = if rest.contains(':') {
        rest.to_owned()
    } else {
        format!("{rest}:6379")
    };
    if channel.is_empty() {
        let h = std::env::var("OCTO_SCHEMA_HASH").unwrap_or_default();
        if h.len() > 12 {
            channel = format!("octo:push:{}", &h[..12]);
        } else if !h.is_empty() {
            channel = format!("octo:push:{h}");
        } else {
            channel = "octo:push".to_owned();
        }
    }
    Some(PushBrokerCfg { addr, user, pass, channel })
}

fn encode_resp_cmd(args: &[&str]) -> Vec<u8> {
    let mut out = format!("*{}\r\n", args.len()).into_bytes();
    for a in args {
        out.extend_from_slice(format!("${}\r\n", a.len()).as_bytes());
        out.extend_from_slice(a.as_bytes());
        out.extend_from_slice(b"\r\n");
    }
    out
}

enum RespVal {
    Str(String),
    Arr(Vec<RespVal>),
}

fn read_resp_line(br: &mut std::io::BufReader<TcpStream>) -> std::io::Result<String> {
    use std::io::BufRead;
    let mut line = String::new();
    let n = br.read_line(&mut line)?;
    if n == 0 {
        return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "eof"));
    }
    while line.ends_with('\n') || line.ends_with('\r') {
        line.pop();
    }
    Ok(line)
}

fn read_resp_val(br: &mut std::io::BufReader<TcpStream>) -> std::io::Result<RespVal> {
    let line = read_resp_line(br)?;
    if line.is_empty() {
        return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "empty"));
    }
    let prefix = line.as_bytes()[0];
    let rest = &line[1..];
    match prefix {
        b'+' | b'-' | b':' => Ok(RespVal::Str(rest.to_owned())),
        b'$' => {
            let n: isize = rest.parse().unwrap_or(-1);
            if n < 0 {
                return Ok(RespVal::Str(String::new()));
            }
            let mut buf = vec![0u8; (n as usize) + 2];
            br.read_exact(&mut buf)?;
            buf.truncate(n as usize);
            Ok(RespVal::Str(String::from_utf8_lossy(&buf).into_owned()))
        }
        b'*' => {
            let n: isize = rest.parse().unwrap_or(-1);
            if n < 0 {
                return Ok(RespVal::Arr(Vec::new()));
            }
            let mut arr = Vec::with_capacity(n as usize);
            for _ in 0..n {
                arr.push(read_resp_val(br)?);
            }
            Ok(RespVal::Arr(arr))
        }
        _ => Ok(RespVal::Str(line)),
    }
}

fn resp_auth_if_needed(st: &mut TcpStream, cfg: &PushBrokerCfg) -> std::io::Result<()> {
    if cfg.pass.is_empty() {
        return Ok(());
    }
    let cmd = if !cfg.user.is_empty() {
        encode_resp_cmd(&["AUTH", &cfg.user, &cfg.pass])
    } else {
        encode_resp_cmd(&["AUTH", &cfg.pass])
    };
    st.write_all(&cmd)?;
    st.flush()?;
    let mut br = std::io::BufReader::new(st.try_clone()?);
    let line = read_resp_line(&mut br)?;
    if line.starts_with('-') {
        return Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, line));
    }
    Ok(())
}

fn publish_push_to_broker(aud_kind: u8, aud_key: &str, frame_kind: u8, route_key: &str, payload: &[u8]) {
    let Some(cfg) = parse_push_broker_uri() else { return };
    let pkt = encode_push_relay_pkt(aud_kind, aud_key, frame_kind, route_key, payload);
    let env = format!("{}:{}", push_replica_id(), b64_encode(&pkt));
    let cmd = encode_resp_cmd(&["PUBLISH", &cfg.channel, &env]);

    let lock = PUSH_PUB_CONN.get_or_init(|| Mutex::new(None));
    let Ok(mut guard) = lock.lock() else { return };
    for _ in 0..2 {
        if guard.is_none() {
            if let Ok(mut s) = TcpStream::connect(&cfg.addr) {
                let _ = s.set_nodelay(true);
                let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(2)));
                if resp_auth_if_needed(&mut s, &cfg).is_ok() {
                    *guard = Some(s);
                } else {
                    return;
                }
            } else {
                return;
            }
        }
        if let Some(ref mut s) = *guard {
            if s.write_all(&cmd).is_ok() && s.flush().is_ok() {
                if let Ok(cl) = s.try_clone() {
                    let mut br = std::io::BufReader::new(cl);
                    if read_resp_val(&mut br).is_ok() {
                        return;
                    }
                }
            }
        }
        *guard = None;
    }
}

fn deliver_push_and_broadcast(aud_kind: u8, aud_key: &str, frame_kind: u8, route_key: &str, payload: &[u8]) {
    deliver_push_local(aud_kind, aud_key, frame_kind, route_key, payload);
    publish_push_to_broker(aud_kind, aud_key, frame_kind, route_key, payload);
}

fn spawn_push_broker_subscriber() {
    let Some(cfg) = parse_push_broker_uri() else { return };
    let self_id = push_replica_id().to_owned();
    thread::spawn(move || loop {
        let Ok(mut st) = TcpStream::connect(&cfg.addr) else {
            thread::sleep(Duration::from_millis(250));
            continue;
        };
        let _ = st.set_nodelay(true);
        if resp_auth_if_needed(&mut st, &cfg).is_err() {
            thread::sleep(Duration::from_millis(500));
            continue;
        }
        let sub_cmd = encode_resp_cmd(&["SUBSCRIBE", &cfg.channel]);
        if st.write_all(&sub_cmd).is_err() || st.flush().is_err() {
            thread::sleep(Duration::from_millis(250));
            continue;
        }
        let mut br = std::io::BufReader::new(st);
        loop {
            match read_resp_val(&mut br) {
                Ok(RespVal::Arr(items)) if items.len() >= 3 => {
                    if let (RespVal::Str(kind), RespVal::Str(msg)) = (&items[0], &items[2]) {
                        if kind == "message" {
                            if let Some((orig, b64)) = msg.split_once(':') {
                                if orig != self_id {
                                    if let Some(pkt) = b64_decode(b64) {
                                        if let Some((ak, akey, fk, rkey, pl)) = decode_push_relay_pkt(&pkt) {
                                            deliver_push_local(ak, &akey, fk, &rkey, &pl);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        thread::sleep(Duration::from_millis(250));
    });
}

pub fn browserPushImpl(aud_kind: i64, aud_key: &str, frame_kind: i64, route_key: &str, payload: &[u8]) {
    if PUSH_HUB_ACTIVE.load(Ordering::SeqCst) {
        deliver_push_and_broadcast(aud_kind as u8, aud_key, frame_kind as u8, route_key, payload);
        return;
    }
    let Ok(endpoint) = parse_octo_addr("OCTO_PUSH_ADDR", "") else { return };
    let mut stream = match endpoint {
        OctoAddr::Unix(p) => match UnixStream::connect(&p) {
            Ok(s) => OctoStream::Unix(s),
            Err(_) => return,
        },
        OctoAddr::Tcp(a) => match TcpStream::connect(&a) {
            Ok(s) => OctoStream::Tcp(s),
            Err(_) => return,
        },
    };
    let pkt = encode_push_relay_pkt((aud_kind & 0xff) as u8, aud_key, (frame_kind & 0xff) as u8, route_key, payload);
    let _ = stream.write_all(&pkt);
    let _ = stream.flush();
}

fn spawn_push_relay_listener() {
    let Ok(endpoint) = parse_octo_addr("OCTO_PUSH_LISTEN", "") else { return };
    let handle_conn = |mut stream: OctoStream| {
        thread::spawn(move || loop {
            let mut h1 = [0u8; 3];
            if stream.read_exact(&mut h1).is_err() {
                return;
            }
            let aud_kind = h1[0];
            let aud_len = u16::from_le_bytes([h1[1], h1[2]]) as usize;
            let mut aud_b = vec![0u8; aud_len];
            if aud_len > 0 && stream.read_exact(&mut aud_b).is_err() {
                return;
            }
            let mut h2 = [0u8; 3];
            if stream.read_exact(&mut h2).is_err() {
                return;
            }
            let frame_kind = h2[0];
            let route_len = u16::from_le_bytes([h2[1], h2[2]]) as usize;
            let mut route_b = vec![0u8; route_len];
            if route_len > 0 && stream.read_exact(&mut route_b).is_err() {
                return;
            }
            let mut lb = [0u8; 4];
            if stream.read_exact(&mut lb).is_err() {
                return;
            }
            let plen = u32::from_le_bytes(lb) as usize;
            let mut payload = vec![0u8; plen];
            if plen > 0 && stream.read_exact(&mut payload).is_err() {
                return;
            }
            deliver_push_and_broadcast(
                aud_kind,
                &String::from_utf8_lossy(&aud_b),
                frame_kind,
                &String::from_utf8_lossy(&route_b),
                &payload,
            );
        });
    };
    match endpoint {
        OctoAddr::Unix(p) => {
            let _ = std::fs::remove_file(&p);
            if let Ok(ln) = UnixListener::bind(&p) {
                thread::spawn(move || {
                    for inc in ln.incoming() {
                        if let Ok(s) = inc {
                            handle_conn(OctoStream::Unix(s));
                        }
                    }
                });
            }
        }
        OctoAddr::Tcp(a) => {
            if let Ok(ln) = TcpListener::bind(&a) {
                thread::spawn(move || {
                    for inc in ln.incoming() {
                        if let Ok(s) = inc {
                            handle_conn(OctoStream::Tcp(s));
                        }
                    }
                });
            }
        }
    }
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

enum OctoStream {
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl OctoStream {
    fn try_clone(&self) -> std::io::Result<Self> {
        match self {
            OctoStream::Unix(s) => s.try_clone().map(OctoStream::Unix),
            OctoStream::Tcp(s) => s.try_clone().map(OctoStream::Tcp),
        }
    }

    fn set_timeouts(&self, dur: Option<Duration>) {
        match self {
            OctoStream::Unix(s) => {
                let _ = s.set_read_timeout(dur);
                let _ = s.set_write_timeout(dur);
            }
            OctoStream::Tcp(s) => {
                let _ = s.set_read_timeout(dur);
                let _ = s.set_write_timeout(dur);
            }
        }
    }
}

impl Read for OctoStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            OctoStream::Unix(s) => s.read(buf),
            OctoStream::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for OctoStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            OctoStream::Unix(s) => s.write(buf),
            OctoStream::Tcp(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            OctoStream::Unix(s) => s.flush(),
            OctoStream::Tcp(s) => s.flush(),
        }
    }
}

enum OctoAddr {
    Unix(String),
    Tcp(String),
}

fn parse_octo_addr(primary_env: &str, legacy_env: &str) -> Result<OctoAddr, String> {
    let raw = std::env::var(primary_env)
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var(legacy_env).ok().filter(|s| !s.is_empty()))
        .ok_or_else(|| format!("missing {primary_env}"))?;
    if let Some(addr) = raw.strip_prefix("tcp://") {
        Ok(OctoAddr::Tcp(addr.to_owned()))
    } else if let Some(path) = raw.strip_prefix("unix://") {
        Ok(OctoAddr::Unix(path.to_owned()))
    } else {
        Ok(OctoAddr::Unix(raw))
    }
}

pub struct Writer {
    buf: Vec<u8>,
}

pub struct Reader {
    buf: Vec<u8>,
    pos: usize,
    depth: usize,
}

enum StreamEvent {
    UnaryOk(Vec<u8>),
    Chunk(Vec<u8>),
    End,
    Err(String),
}

#[derive(Clone)]
pub struct Responder {
    inner: Arc<Mutex<Option<mpsc::Sender<StreamEvent>>>>,
    ctrl: Arc<ReqCtrl>,
}

pub fn newWriter() -> Writer {
    Writer {
        buf: Vec::with_capacity(128),
    }
}

pub fn finishWriter(w: &mut Writer) -> Vec<u8> {
    w.buf.clone()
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

pub fn writeBytes(w: &mut Writer, b: &[u8]) {
    writeI32(w, b.len() as i64);
    w.buf.extend_from_slice(b);
}

pub fn writeArrayBufferRaw(w: &mut Writer, ab: &[u8]) {
    writeBytes(w, ab);
}

pub fn newReader(b: &[u8]) -> Reader {
    Reader {
        buf: b.to_vec(),
        pos: 0,
        depth: 0,
    }
}

pub fn readerEnterDepth(r: &mut Reader) -> Result<(), String> {
    r.depth += 1;
    if r.depth > 64 {
        return Err("octopurs wire max recursion depth exceeded (64)".to_owned());
    }
    Ok(())
}

pub fn readerLeaveDepth(r: &mut Reader) {
    if r.depth > 0 {
        r.depth -= 1;
    }
}

fn read_exact_slice<'a>(r: &'a mut Reader, n: usize) -> Result<&'a [u8], String> {
    if r.pos + n > r.buf.len() {
        return Err(format!(
            "octopurs wire EOF: need {} bytes at {}/{}",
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
        return Err(format!("octopurs negative string length: {n}"));
    }
    let s = read_exact_slice(r, n as usize)?;
    String::from_utf8(s.to_vec()).map_err(|e| format!("invalid utf-8: {e}"))
}

pub fn readBytes(r: &mut Reader) -> Result<Vec<u8>, String> {
    let n = readI32(r)?;
    if n < 0 {
        return Err(format!("octopurs negative bytes length: {n}"));
    }
    let s = read_exact_slice(r, n as usize)?;
    Ok(s.to_vec())
}

pub fn readArrayBufferRaw(r: &mut Reader) -> Result<Vec<u8>, String> {
    readBytes(r)
}

pub fn bytesFromUtf8(s: &str) -> Vec<u8> {
    s.as_bytes().to_vec()
}

pub fn bytesToUtf8(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

pub fn bytesFromHex(s: &str) -> Vec<u8> {
    let hex_bytes = s.trim().as_bytes();
    let mut out = Vec::with_capacity(hex_bytes.len() / 2);
    let mut i = 0;
    while i + 1 < hex_bytes.len() {
        let hi = hex_nibble(hex_bytes[i]);
        let lo = hex_nibble(hex_bytes[i + 1]);
        out.push((hi << 4) | lo);
        i += 2;
    }
    out
}

fn hex_nibble(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

pub fn bytesToHex(b: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(b.len() * 2);
    for &byte in b {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

pub fn bytesLength(b: &[u8]) -> i64 {
    b.len() as i64
}

pub fn bytesConcat(a: &[u8], b: &[u8]) -> Vec<u8> {
    let mut data = Vec::with_capacity(a.len() + b.len());
    data.extend_from_slice(a);
    data.extend_from_slice(b);
    data
}

pub struct ShmRefRaw {
    pub path: String,
    pub byteLen: i64,
}

static SHM_SEQ: AtomicU32 = AtomicU32::new(1);

fn octo_shm_dir() -> String {
    let dir = std::env::var("OCTO_RUN_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/tmp/octopurs".to_owned());
    let _ = std::fs::create_dir_all(&dir);
    dir
}

pub fn shmWriteImpl(b: &[u8]) -> Result<ShmRefRaw, String> {
    let seq = SHM_SEQ.fetch_add(1, Ordering::Relaxed);
    let path = format!("{}/shm-rs-{}-{}.bin", octo_shm_dir(), std::process::id(), seq);
    std::fs::write(&path, b).map_err(|e| format!("octopurs shmWrite {path}: {e}"))?;
    Ok(ShmRefRaw {
        path,
        byteLen: b.len() as i64,
    })
}

pub fn shmReadImpl(r: &ShmRefRaw) -> Result<Vec<u8>, String> {
    if r.byteLen <= 0 {
        return Ok(Vec::new());
    }
    std::fs::read(&r.path).map_err(|e| format!("octopurs shmRead {}: {e}", r.path))
}

pub fn shmUnlinkImpl(r: &ShmRefRaw) {
    if !r.path.is_empty() {
        let _ = std::fs::remove_file(&r.path);
    }
}

pub fn replyOk(r: &Responder, payload: &[u8]) {
    if r.ctrl.cancelled.load(Ordering::SeqCst) {
        return;
    }
    if let Ok(mut guard) = r.inner.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(StreamEvent::UnaryOk(payload.to_vec()));
        }
    }
}

pub fn replyErr(r: &Responder, msg: &str) {
    if r.ctrl.cancelled.load(Ordering::SeqCst) {
        return;
    }
    if let Ok(mut guard) = r.inner.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(StreamEvent::Err(msg.to_owned()));
        }
    }
}

pub fn sendStreamChunk(r: &Responder, payload: &[u8]) {
    if !r.ctrl.acquire_credit() {
        return;
    }
    if let Ok(guard) = r.inner.lock() {
        if let Some(tx) = guard.as_ref() {
            let _ = tx.send(StreamEvent::Chunk(payload.to_vec()));
        }
    }
}

pub fn sendStreamEnd(r: &Responder) {
    if r.ctrl.cancelled.load(Ordering::SeqCst) {
        return;
    }
    if let Ok(mut guard) = r.inner.lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(StreamEvent::End);
        }
    }
}

// --- Framed UDS protocol (v1) ---

fn write_frame(
    stream: &mut OctoStream,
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

fn read_frame(stream: &mut OctoStream) -> std::io::Result<(u32, u16, u8, u8, Vec<u8>)> {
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

fn client_handshake(stream: &mut OctoStream) -> Result<(), String> {
    let hash = std::env::var("OCTO_SCHEMA_HASH").unwrap_or_default();
    let hb = hash.as_bytes();
    let mut buf = Vec::with_capacity(7 + hb.len());
    buf.extend_from_slice(b"OCTO");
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
            "octopurs handshake rejected: {}",
            String::from_utf8_lossy(&msg)
        ));
    }
    Ok(())
}

fn server_handshake(stream: &mut OctoStream) -> Result<(), String> {
    let mut hdr = [0u8; 7];
    stream.read_exact(&mut hdr).map_err(|e| e.to_string())?;
    let hlen = u16::from_le_bytes([hdr[5], hdr[6]]) as usize;
    let mut hash_bytes = vec![0u8; hlen];
    if hlen > 0 {
        stream
            .read_exact(&mut hash_bytes)
            .map_err(|e| e.to_string())?;
    }
    if &hdr[0..4] != b"OCTO" || hdr[4] != 1 {
        let msg = b"invalid protocol magic or version";
        let mut resp = Vec::with_capacity(3 + msg.len());
        resp.push(1);
        resp.extend_from_slice(&(msg.len() as u16).to_le_bytes());
        resp.extend_from_slice(msg);
        let _ = stream.write_all(&resp);
        return Err("invalid protocol magic or version".into());
    }
    let expected = std::env::var("OCTO_SCHEMA_HASH").unwrap_or_default();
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

fn peer_pool() -> &'static Mutex<HashMap<String, Vec<OctoStream>>> {
    static PEERS: OnceLock<Mutex<HashMap<String, Vec<OctoStream>>>> = OnceLock::new();
    PEERS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn metrics_udp_socket() -> Option<(&'static UdpSocket, &'static str)> {
    static SOCK: OnceLock<Option<(UdpSocket, String)>> = OnceLock::new();
    SOCK.get_or_init(|| {
        let addr = std::env::var("OCTO_METRICS_UDP").ok()?;
        let addr = addr.trim().to_owned();
        if addr.is_empty() {
            return None;
        }
        let sock = UdpSocket::bind("127.0.0.1:0").ok()?;
        let _ = sock.set_nonblocking(true);
        Some((sock, addr))
    })
    .as_ref()
    .map(|(s, a)| (s, a.as_str()))
}

fn emit_rpc_metric(from: &str, to: &str, op_id: i64, status: &str, ms: f64) {
    if let Some((sock, addr)) = metrics_udp_socket() {
        let line = format!("{from} {to} {op_id} {status} {ms:.4}\n");
        let _ = sock.send_to(line.as_bytes(), addr);
    }
}

static REQ_SEQ: AtomicU32 = AtomicU32::new(1);

fn call_timeout_dur() -> Duration {
    let base = std::env::var("OCTO_CALL_TIMEOUT_MS")
        .ok()
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|&ms| ms > 0)
        .map(Duration::from_millis)
        .unwrap_or_else(|| Duration::from_secs(30));
    let scoped = CURRENT_TIMEOUT_MS.with(|c| *c.borrow());
    if scoped > 0 {
        let d = Duration::from_millis(scoped as u64);
        if d < base {
            return d;
        }
    }
    base
}

fn invalidate_peer_pool(target: &str) {
    if let Ok(mut map) = peer_pool().lock() {
        map.remove(target);
    }
}

fn borrow_peer_stream(target: &str, timeout: Duration) -> Result<OctoStream, String> {
    if let Ok(mut map) = peer_pool().lock() {
        if let Some(list) = map.get_mut(target) {
            if let Some(s) = list.pop() {
                return Ok(s);
            }
        }
    }
    let upper = target.to_uppercase();
    let endpoint = parse_octo_addr(
        &format!("OCTO_ADDR_{upper}"),
        &format!("OCTO_SOCK_{upper}"),
    )?;
    let mut conn_err = String::new();
    for _ in 0..100 {
        let attempt = match &endpoint {
            OctoAddr::Unix(p) => UnixStream::connect(p).map(OctoStream::Unix),
            OctoAddr::Tcp(a) => TcpStream::connect(a).map(|s| {
                let _ = s.set_nodelay(true);
                OctoStream::Tcp(s)
            }),
        };
        match attempt {
            Ok(mut s) => {
                s.set_timeouts(Some(timeout));
                match client_handshake(&mut s) {
                    Ok(()) => return Ok(s),
                    Err(he) => {
                        if he.contains("handshake rejected:") {
                            return Err(he);
                        }
                        conn_err = he;
                        thread::sleep(Duration::from_millis(25));
                    }
                }
            }
            Err(e) => {
                conn_err = e.to_string();
                thread::sleep(Duration::from_millis(25));
            }
        }
    }
    Err(format!("connect ({target}): {conn_err}"))
}

fn return_peer_stream(target: &str, stream: OctoStream) {
    if let Ok(mut map) = peer_pool().lock() {
        let list = map.entry(target.to_owned()).or_default();
        if list.len() < 16 {
            list.push(stream);
        }
    }
}

fn call_peer_sync(target: &str, op_id: u16, payload: &[u8]) -> Result<Vec<u8>, String> {
    let timeout = call_timeout_dur();
    let mut last_err = String::new();
    for retry in 0..6 {
        if retry > 0 {
            let delay = (50 * retry as u64).min(250);
            thread::sleep(Duration::from_millis(delay));
        }
        let mut stream = match borrow_peer_stream(target, timeout) {
            Ok(s) => s,
            Err(e) => {
                if e.contains("handshake rejected:") {
                    return Err(e);
                }
                last_err = e;
                continue;
            }
        };

        let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
        stream.set_timeouts(Some(timeout));
        if let Err(e) = write_frame(&mut stream, req_id, op_id, 0, 0, payload) {
            invalidate_peer_pool(target);
            last_err = e.to_string();
            continue;
        }
        match read_frame(&mut stream) {
            Ok((_rid, _op, _flags, status, body)) => {
                return_peer_stream(target, stream);
                if status != 0 {
                    return Err(String::from_utf8_lossy(&body).into_owned());
                } else {
                    return Ok(body);
                }
            }
            Err(e) => {
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut
                {
                    let _ = write_frame(&mut stream, req_id, op_id, 4, 0, &[]);
                    return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
                }
                invalidate_peer_pool(target);
                last_err = e.to_string();
                continue;
            }
        }
    }
    Err(last_err)
}

pub fn callUdsImpl(
    target: &str,
    op_id: i64,
    site: &str,
    payload: &[u8],
    on_err: impl Fn(String),
    on_ok: impl Fn(Vec<u8>),
) {
    let start = Instant::now();
    let self_name = std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned());
    let trace_id = CURRENT_HTTP_CTX.with(|c| c.borrow().traceId.clone());
    match call_peer_sync(target, op_id as u16, payload) {
        Ok(reply) => {
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            emit_rpc_metric(&self_name, target, op_id, "ok", ms);
            if std::env::var("OCTO_TRACE").as_deref() == Ok("1") {
                let trace_part = if trace_id.is_empty() {
                    String::new()
                } else {
                    format!(" trace={trace_id}")
                };
                eprintln!(
                    "[ipc] {} -> {}#{} ({}){} in={}B out={}B {:.2}ms",
                    self_name,
                    target,
                    op_id,
                    site,
                    trace_part,
                    payload.len(),
                    reply.len(),
                    ms
                );
            }
            on_ok(reply);
        }
        Err(msg) => {
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            emit_rpc_metric(&self_name, target, op_id, "error", ms);
            on_err(msg);
        }
    }
}

pub fn callForgetUdsImpl(
    target: &str,
    op_id: i64,
    site: &str,
    payload: &[u8],
    on_err: impl Fn(String),
    on_done: impl Fn(),
) {
    let start = Instant::now();
    let self_name = std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned());
    let mut last_err = String::from("unknown error");
    for attempt in 0..6 {
        if attempt > 0 {
            let delay = (50 * attempt as u64).min(250);
            thread::sleep(Duration::from_millis(delay));
        }
        let mut stream = match borrow_peer_stream(target, call_timeout_dur()) {
            Ok(s) => s,
            Err(e) => {
                if e.contains("handshake rejected:") {
                    on_err(e);
                    return;
                }
                last_err = e;
                continue;
            }
        };
        let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
        if let Err(e) = write_frame(&mut stream, req_id, op_id as u16, 6, 0, payload) {
            invalidate_peer_pool(target);
            last_err = e.to_string();
            continue;
        }
        return_peer_stream(target, stream);
        if std::env::var("OCTO_TRACE").as_deref() == Ok("1") {
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            eprintln!(
                "[ipc] {} -> {}#{} ({}) forget in={}B {:.2}ms",
                self_name,
                target,
                op_id,
                site,
                payload.len(),
                ms
            );
        }
        on_done();
        return;
    }
    on_err(last_err);
}

pub fn callStreamUdsImpl(
    target: &str,
    op_id: i64,
    site: &str,
    payload: &[u8],
    on_chunk: impl Fn(Vec<u8>),
    on_err: impl Fn(String),
    on_done: impl Fn(),
) {
    let start = Instant::now();
    let upper = target.to_ascii_uppercase();
    let endpoint = match parse_octo_addr(&format!("OCTO_ADDR_{upper}"), &format!("OCTO_SOCK_{upper}")) {
        Ok(ep) => ep,
        Err(e) => {
            on_err(e);
            return;
        }
    };
    let timeout = call_timeout_dur();
    let mut stream = match &endpoint {
        OctoAddr::Unix(p) => match UnixStream::connect(p) {
            Ok(s) => OctoStream::Unix(s),
            Err(e) => {
                on_err(format!("connect ({target}): {e}"));
                return;
            }
        },
        OctoAddr::Tcp(a) => match TcpStream::connect(a) {
            Ok(s) => {
                let _ = s.set_nodelay(true);
                OctoStream::Tcp(s)
            }
            Err(e) => {
                on_err(format!("connect ({target}): {e}"));
                return;
            }
        },
    };
    stream.set_timeouts(Some(timeout));
    if let Err(e) = client_handshake(&mut stream) {
        on_err(e);
        return;
    }
    let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
    if let Err(e) = write_frame(&mut stream, req_id, op_id as u16, 0, 0, payload) {
        on_err(e.to_string());
        return;
    }
    let mut chunks = 0usize;
    let mut total_out = 0usize;
    let refill_at = (stream_window_size() / 2).max(1) as u32;
    let mut unacked: u32 = 0;
    loop {
        match read_frame(&mut stream) {
            Ok((_rid, _op, flags, status, body)) => {
                if status != 0 || flags == 3 {
                    on_err(String::from_utf8_lossy(&body).into_owned());
                    return;
                }
                if flags == 1 {
                    chunks += 1;
                    total_out += body.len();
                    on_chunk(body);
                    unacked += 1;
                    if unacked >= refill_at {
                        let _ = write_frame(&mut stream, req_id, op_id as u16, 5, 0, &unacked.to_le_bytes());
                        unacked = 0;
                    }
                } else {
                    if std::env::var("OCTO_TRACE").as_deref() == Ok("1") {
                        let self_name =
                            std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned());
                        let ms = start.elapsed().as_secs_f64() * 1000.0;
                        eprintln!(
                            "[ipc] {} -> {}#{} ({}) stream chunks={} in={}B out={}B {:.2}ms",
                            self_name,
                            target,
                            op_id,
                            site,
                            chunks,
                            payload.len(),
                            total_out,
                            ms
                        );
                    }
                    on_done();
                    return;
                }
            }
            Err(e) => {
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut
                {
                    let _ = write_frame(&mut stream, req_id, op_id as u16, 4, 0, &[]);
                }
                on_err(e.to_string());
                return;
            }
        }
    }
}

struct IncomingReq {
    op_id: u16,
    payload: Vec<u8>,
    reply_tx: mpsc::Sender<StreamEvent>,
    ctrl: Arc<ReqCtrl>,
}

fn spawn_conn_handler(mut stream: OctoStream, req_tx_conn: mpsc::Sender<IncomingReq>) {
    thread::spawn(move || {
        if server_handshake(&mut stream).is_err() {
            return;
        }
        let Ok(mut writer) = stream.try_clone() else {
            return;
        };
        let (write_tx, write_rx) = mpsc::channel::<(u32, u16, u8, u8, Vec<u8>)>();
        thread::spawn(move || {
            for (rid, oid, flags, status, body) in write_rx {
                if write_frame(&mut writer, rid, oid, flags, status, &body).is_err() {
                    break;
                }
            }
        });

        let active_ctrls: Arc<Mutex<HashMap<u32, Arc<ReqCtrl>>>> =
            Arc::new(Mutex::new(HashMap::new()));

        loop {
            let Ok((req_id, op_id, flags, _status, payload)) = read_frame(&mut stream) else {
                break;
            };
            if flags == 4 {
                if let Ok(map) = active_ctrls.lock() {
                    if let Some(ctrl) = map.get(&req_id) {
                        ctrl.cancel();
                    }
                }
                continue;
            }
            if flags == 5 {
                if payload.len() >= 4 {
                    let credit = u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]) as i64;
                    if let Ok(map) = active_ctrls.lock() {
                        if let Some(ctrl) = map.get(&req_id) {
                            ctrl.add_credits(credit);
                        }
                    }
                }
                continue;
            }
            if flags == 6 {
                // Fire-and-forget request: dispatch with dummy channel (no response sent).
                let (reply_tx, _reply_rx) = mpsc::channel::<StreamEvent>();
                let ctrl = ReqCtrl::new();
                if req_tx_conn
                    .send(IncomingReq {
                        op_id,
                        payload,
                        reply_tx,
                        ctrl,
                    })
                    .is_err()
                {
                    break;
                }
                continue;
            }
            let (reply_tx, reply_rx) = mpsc::channel::<StreamEvent>();
            let ctrl = ReqCtrl::new();
            if let Ok(mut map) = active_ctrls.lock() {
                map.insert(req_id, Arc::clone(&ctrl));
            }
            if req_tx_conn
                .send(IncomingReq {
                    op_id,
                    payload,
                    reply_tx,
                    ctrl: Arc::clone(&ctrl),
                })
                .is_err()
            {
                break;
            }
            let write_tx_one = write_tx.clone();
            let active_done = Arc::clone(&active_ctrls);
            let ctrl_done = Arc::clone(&ctrl);
            thread::spawn(move || {
                let mut sent_terminal = false;
                for ev in reply_rx {
                    if ctrl_done.cancelled.load(Ordering::SeqCst) {
                        sent_terminal = true;
                        break;
                    }
                    match ev {
                        StreamEvent::UnaryOk(bytes) => {
                            let _ = write_tx_one.send((req_id, op_id, 0, 0, bytes));
                            sent_terminal = true;
                            break;
                        }
                        StreamEvent::Chunk(bytes) => {
                            let _ = write_tx_one.send((req_id, op_id, 1, 0, bytes));
                        }
                        StreamEvent::End => {
                            let _ = write_tx_one.send((req_id, op_id, 2, 0, Vec::new()));
                            sent_terminal = true;
                            break;
                        }
                        StreamEvent::Err(msg) => {
                            let _ = write_tx_one.send((req_id, op_id, 0, 1, msg.into_bytes()));
                            sent_terminal = true;
                            break;
                        }
                    }
                }
                if !sent_terminal && !ctrl_done.cancelled.load(Ordering::SeqCst) {
                    let _ = write_tx_one.send((req_id, op_id, 0, 1, b"handler dropped responder".to_vec()));
                }
                if let Ok(mut map) = active_done.lock() {
                    map.remove(&req_id);
                }
            });
        }

        if let Ok(map) = active_ctrls.lock() {
            for ctrl in map.values() {
                ctrl.cancel();
            }
        };
    });
}

pub fn serveUdsImpl(handler: impl Fn(i64, Vec<u8>, Responder)) -> Result<(), String> {
    let endpoint = parse_octo_addr("OCTO_LISTEN", "OCTO_LISTEN_SOCK")?;
    let (req_tx, req_rx) = mpsc::channel::<IncomingReq>();
    let unix_cleanup = match &endpoint {
        OctoAddr::Unix(p) => Some(p.clone()),
        OctoAddr::Tcp(_) => None,
    };

    match endpoint {
        OctoAddr::Unix(sock_path) => {
            let _ = std::fs::remove_file(&sock_path);
            let listener = UnixListener::bind(&sock_path)
                .map_err(|e| format!("bind unix {sock_path}: {e}"))?;
            thread::spawn(move || {
                for incoming in listener.incoming() {
                    if let Ok(stream) = incoming {
                        spawn_conn_handler(OctoStream::Unix(stream), req_tx.clone());
                    }
                }
            });
        }
        OctoAddr::Tcp(addr) => {
            let listener =
                TcpListener::bind(&addr).map_err(|e| format!("bind tcp {addr}: {e}"))?;
            thread::spawn(move || {
                for incoming in listener.incoming() {
                    if let Ok(stream) = incoming {
                        let _ = stream.set_nodelay(true);
                        spawn_conn_handler(OctoStream::Tcp(stream), req_tx.clone());
                    }
                }
            });
        }
    }

    for req in req_rx {
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&req.ctrl)));
        let responder = Responder {
            inner: Arc::new(Mutex::new(Some(req.reply_tx))),
            ctrl: Arc::clone(&req.ctrl),
        };
        handler(req.op_id as i64, req.payload, responder);
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
    }

    run_shutdown_hooks();
    if let Some(p) = unix_cleanup {
        let _ = std::fs::remove_file(p);
    }
    Ok(())
}

// --- Public HTTP binary gateway (Browser <-> Rust, pure std) ---

struct PublicHttpReq {
    op_id: i64,
    payload: Vec<u8>,
    ctx: HttpContextRaw,
    reply_tx: mpsc::Sender<StreamEvent>,
}

fn is_allowed_cors_origin(origin: &str) -> bool {
    if origin.is_empty() {
        return false;
    }
    let raw = std::env::var("OCTO_CORS_ORIGINS").unwrap_or_default();
    raw.split(',')
        .map(|s| s.trim())
        .any(|c| c == "*" || c == origin)
}

fn write_http_resp_extra(
    stream: &mut TcpStream,
    status_line: &str,
    content_type: &str,
    extra_headers: &str,
    body: &[u8],
) {
    let hdr = format!(
        "HTTP/1.1 {status_line}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n{extra_headers}Connection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(hdr.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
}

fn write_http_resp(stream: &mut TcpStream, status_line: &str, content_type: &str, body: &[u8]) {
    write_http_resp_extra(stream, status_line, content_type, "", body);
}

pub fn servePublicHttpImpl(handler: impl Fn(i64, Vec<u8>, Responder)) -> Result<(), String> {
    let http_addr =
        std::env::var("OCTO_HTTP_ADDR").unwrap_or_else(|_| "127.0.0.1:8080".to_owned());
    let static_dir = std::env::var("OCTO_STATIC_DIR").unwrap_or_default();
    let expected_hash = std::env::var("OCTO_SCHEMA_HASH").unwrap_or_default();
    let max_bytes: usize = std::env::var("OCTO_MAX_PUBLIC_FRAME_BYTES")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(4 * 1024 * 1024);

    PUSH_HUB_ACTIVE.store(true, Ordering::SeqCst);
    spawn_push_relay_listener();
    spawn_push_broker_subscriber();

    let listener =
        TcpListener::bind(&http_addr).map_err(|e| format!("bind http {http_addr}: {e}"))?;
    eprintln!("[rust] public HTTP/WS/SSE gateway listening on http://{http_addr}");

    let (req_tx, req_rx) = mpsc::channel::<PublicHttpReq>();
    thread::spawn(move || {
        for incoming in listener.incoming() {
            let Ok(mut stream) = incoming else { continue };
            let tx = req_tx.clone();
            let sdir = static_dir.clone();
            let ehash = expected_hash.clone();
            thread::spawn(move || {
                let remote = stream.peer_addr().map(|a| a.to_string()).unwrap_or_default();
                let mut raw = Vec::with_capacity(4096);
                let mut tmp = [0u8; 4096];
                let mut hdr_end = None;
                while hdr_end.is_none() && raw.len() < 65536 {
                    let Ok(n) = stream.read(&mut tmp) else { return };
                    if n == 0 { return; }
                    raw.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        hdr_end = Some(pos + 4);
                    }
                }
                let Some(he) = hdr_end else {
                    write_http_resp(&mut stream, "400 Bad Request", "text/plain", b"bad headers");
                    return;
                };
                let hdr_str = String::from_utf8_lossy(&raw[..he]).into_owned();
                let mut lines = hdr_str.lines();
                let req_line = lines.next().unwrap_or("");
                let parts: Vec<&str> = req_line.split_whitespace().collect();
                if parts.len() < 2 {
                    write_http_resp(&mut stream, "400 Bad Request", "text/plain", b"bad request line");
                    return;
                }
                let method = parts[0].to_owned();
                let raw_target = parts[1].to_owned();
                let (path_only, query_str) = match raw_target.split_once('?') {
                    Some((p, q)) => (p.to_owned(), q.to_owned()),
                    None => (raw_target.clone(), String::new()),
                };
                let query_param = |key: &str| -> String {
                    for pair in query_str.split('&') {
                        if let Some((k, v)) = pair.split_once('=') {
                            if k == key {
                                return v.replace("%20", " ").replace("%3A", ":").replace("%2F", "/");
                            }
                        }
                    }
                    String::new()
                };
                let path = path_only;
                let mut content_len = 0usize;
                let mut got_hash = String::new();
                let mut bearer = String::new();
                let mut cookie = String::new();
                let mut ua = String::new();
                let mut origin = String::new();
                let mut host_hdr = String::new();
                let mut trace_id = String::new();
                let mut client_id = String::new();
                let mut ws_key = String::new();
                for line in lines {
                    if let Some((k, v)) = line.split_once(':') {
                        let kl = k.trim().to_ascii_lowercase();
                        let vt = v.trim();
                        match kl.as_str() {
                            "content-length" => content_len = vt.parse().unwrap_or(0),
                            "x-octo-schema-hash" => got_hash = vt.to_owned(),
                            "x-octo-trace-id" => trace_id = vt.to_owned(),
                            "x-octo-client-id" => client_id = vt.to_owned(),
                            "sec-websocket-key" => ws_key = vt.to_owned(),
                            "origin" => origin = vt.to_owned(),
                            "host" => host_hdr = vt.to_owned(),
                            "authorization" => {
                                if let Some(b) = vt.strip_prefix("Bearer ") {
                                    bearer = b.trim().to_owned();
                                }
                            }
                            "cookie" => {
                                for pair in vt.split(';') {
                                    if let Some(cv) = pair.trim().strip_prefix("octo_session=") {
                                        cookie = cv.to_owned();
                                    }
                                }
                            }
                            "user-agent" => ua = vt.to_owned(),
                            _ => {}
                        }
                    }
                }
                if bearer.is_empty() {
                    bearer = query_param("token");
                }
                if got_hash.is_empty() {
                    got_hash = query_param("schema");
                }
                if trace_id.is_empty() {
                    trace_id = query_param("trace");
                }
                if client_id.is_empty() {
                    client_id = query_param("clientId");
                }
                if trace_id.is_empty() {
                    trace_id = format!("{:08x}", REQ_SEQ.fetch_add(1, Ordering::Relaxed));
                }

                let cors_hdrs = if is_allowed_cors_origin(&origin) {
                    format!(
                        "Access-Control-Allow-Origin: {origin}\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Authorization, Content-Type, X-Octo-Schema-Hash, X-Octo-Trace-Id, X-Octo-Client-Id\r\nAccess-Control-Expose-Headers: X-Octo-Trace-Id\r\nAccess-Control-Allow-Credentials: true\r\nVary: Origin\r\n"
                    )
                } else {
                    String::new()
                };

                if method == "GET" && path == "/healthz" {
                    write_http_resp(&mut stream, "200 OK", "application/json", br#"{"status":"ok","gateway":"rust"}"#);
                    return;
                }

                if method == "OPTIONS" && path.starts_with("/_octo/") {
                    write_http_resp_extra(&mut stream, "204 No Content", "text/plain", &cors_hdrs, &[]);
                    return;
                }

                if method == "GET" && path == "/_octo/events" {
                    let extra = format!("{cors_hdrs}X-Octo-Trace-Id: {trace_id}\r\n");
                    if !ehash.is_empty() && got_hash != ehash {
                        write_http_resp_extra(&mut stream, "409 Conflict", "text/plain", &extra, b"schema hash mismatch");
                        return;
                    }
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n{extra}\r\n: ready\n\n"
                    );
                    if stream.write_all(hdr.as_bytes()).is_err() || stream.flush().is_err() {
                        return;
                    }
                    let Ok(mut read_half) = stream.try_clone() else { return };
                    let writer_arc = Arc::new(Mutex::new(stream));
                    let sink_id = register_push_sink(client_id, PushSinkKind::Sse(Arc::clone(&writer_arc)));
                    let mut drain_buf = [0u8; 64];
                    loop {
                        match read_half.read(&mut drain_buf) {
                            Ok(0) | Err(_) => break,
                            Ok(_) => {}
                        }
                    }
                    unregister_push_sink(sink_id);
                    return;
                }

                if method == "GET" && path == "/_octo/ws" {
                    if !ehash.is_empty() && got_hash != ehash {
                        write_http_resp(&mut stream, "409 Conflict", "text/plain", b"schema hash mismatch");
                        return;
                    }
                    if ws_key.is_empty() {
                        write_http_resp(&mut stream, "400 Bad Request", "text/plain", b"missing Sec-WebSocket-Key");
                        return;
                    }
                    let accept = b64_encode(&sha1_digest(format!("{ws_key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11").as_bytes()));
                    let hs = format!(
                        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
                    );
                    if stream.write_all(hs.as_bytes()).is_err() || stream.flush().is_err() {
                        return;
                    }
                    let Ok(write_clone) = stream.try_clone() else { return };
                    let writer_arc = Arc::new(Mutex::new(write_clone));
                    let sink_id = register_push_sink(client_id.clone(), PushSinkKind::Ws(Arc::clone(&writer_arc)));
                    let ws_ctx = HttpContextRaw {
                        method,
                        path,
                        authBearer: bearer,
                        sessionCookie: cookie,
                        userAgent: ua,
                        remoteAddr: remote,
                        traceId: trace_id,
                        clientId: client_id,
                    };
                    loop {
                        let Ok((opcode, msg)) = read_ws_message(&mut stream, max_bytes) else { break };
                        if opcode == 0x08 {
                            break;
                        }
                        if opcode != 0x02 || msg.len() < 12 {
                            continue;
                        }
                        let plen = u32::from_le_bytes([msg[0], msg[1], msg[2], msg[3]]) as usize;
                        let req_id = u32::from_le_bytes([msg[4], msg[5], msg[6], msg[7]]);
                        let op_id = u16::from_le_bytes([msg[8], msg[9]]) as i64;
                        if 12 + plen > msg.len() {
                            continue;
                        }
                        let body = msg[12..12 + plen].to_vec();
                        let (rtx, rrx) = mpsc::channel();
                        if tx.send(PublicHttpReq { op_id, payload: body, ctx: ws_ctx.clone(), reply_tx: rtx }).is_err() {
                            break;
                        }
                        let w_arc = Arc::clone(&writer_arc);
                        thread::spawn(move || {
                            for ev in rrx {
                                let frame = match ev {
                                    StreamEvent::UnaryOk(out) => encode_octo_frame_bytes(req_id, op_id as u16, 0, 0, &out),
                                    StreamEvent::Chunk(out) => encode_octo_frame_bytes(req_id, op_id as u16, 1, 0, &out),
                                    StreamEvent::End => encode_octo_frame_bytes(req_id, op_id as u16, 2, 0, &[]),
                                    StreamEvent::Err(m) => encode_octo_frame_bytes(req_id, op_id as u16, 0, 1, m.as_bytes()),
                                };
                                if let Ok(mut w) = w_arc.lock() {
                                    let _ = write_ws_binary(&mut w, &frame);
                                }
                            }
                        });
                    }
                    unregister_push_sink(sink_id);
                    return;
                }

                if method == "POST" && path.starts_with("/_octo/") {
                    let extra = format!("{cors_hdrs}X-Octo-Trace-Id: {trace_id}\r\n");
                    if !cookie.is_empty() && bearer.is_empty() && !origin.is_empty() {
                        let same_origin = origin == format!("http://{host_hdr}")
                            || origin == format!("https://{host_hdr}");
                        if !same_origin && !is_allowed_cors_origin(&origin) {
                            write_http_resp_extra(&mut stream, "403 Forbidden", "text/plain", &extra, b"forbidden cross-origin cookie request (CSRF)");
                            return;
                        }
                    }
                    if !ehash.is_empty() && got_hash != ehash {
                        let msg = format!("schema hash mismatch: got {got_hash} expected {ehash}");
                        write_http_resp_extra(&mut stream, "409 Conflict", "text/plain", &extra, msg.as_bytes());
                        return;
                    }
                    if content_len > max_bytes {
                        write_http_resp_extra(&mut stream, "413 Payload Too Large", "text/plain", &extra, b"payload exceeds OCTO_MAX_PUBLIC_FRAME_BYTES");
                        return;
                    }
                    let op_str = &path["/_octo/".len()..];
                    let Ok(op_id) = op_str.parse::<i64>() else {
                        write_http_resp_extra(&mut stream, "400 Bad Request", "text/plain", &extra, b"invalid opId");
                        return;
                    };
                    if op_id <= 0 {
                        write_http_resp_extra(&mut stream, "400 Bad Request", "text/plain", &extra, b"invalid opId");
                        return;
                    }
                    let mut body = raw[he..].to_vec();
                    while body.len() < content_len {
                        let need = (content_len - body.len()).min(8192);
                        let mut buf = vec![0u8; need];
                        let Ok(n) = stream.read(&mut buf) else { return };
                        if n == 0 { break; }
                        body.extend_from_slice(&buf[..n]);
                    }
                    body.truncate(content_len);

                    let (rtx, rrx) = mpsc::channel();
                    let ctx = HttpContextRaw {
                        method,
                        path,
                        authBearer: bearer,
                        sessionCookie: cookie,
                        userAgent: ua,
                        remoteAddr: remote,
                        traceId: trace_id,
                        clientId: client_id,
                    };
                    if tx.send(PublicHttpReq { op_id, payload: body, ctx, reply_tx: rtx }).is_err() {
                        return;
                    }
                    match rrx.recv() {
                        Ok(StreamEvent::UnaryOk(out)) => write_http_resp_extra(&mut stream, "200 OK", "application/octet-stream", &extra, &out),
                        Ok(StreamEvent::End) => write_http_resp_extra(&mut stream, "200 OK", "application/octet-stream", &extra, &[]),
                        Ok(StreamEvent::Err(msg)) => write_http_resp_extra(&mut stream, "400 Bad Request", "text/plain", &extra, msg.as_bytes()),
                        Ok(StreamEvent::Chunk(_)) => write_http_resp_extra(&mut stream, "400 Bad Request", "text/plain", &extra, b"streaming requires WebSocket"),
                        Err(_) => write_http_resp_extra(&mut stream, "500 Internal Server Error", "text/plain", &extra, b"handler failed"),
                    }
                    return;
                }

                if method == "GET" && !sdir.is_empty() {
                    let rel = if path == "/" { "index.html" } else { path.trim_start_matches('/') };
                    if !rel.contains("..") {
                        let fpath = std::path::Path::new(&sdir).join(rel);
                        if let Ok(bytes) = std::fs::read(&fpath) {
                            let ct = if rel.ends_with(".mjs") || rel.ends_with(".js") {
                                "application/javascript; charset=utf-8"
                            } else if rel.ends_with(".html") {
                                "text/html; charset=utf-8"
                            } else if rel.ends_with(".css") {
                                "text/css; charset=utf-8"
                            } else {
                                "application/octet-stream"
                            };
                            write_http_resp(&mut stream, "200 OK", ct, &bytes);
                            return;
                        }
                    }
                }
                write_http_resp(&mut stream, "404 Not Found", "text/plain", b"not found");
            });
        }
    });

    for req in req_rx {
        let ctrl = ReqCtrl::new();
        CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = req.ctx);
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&ctrl)));
        let responder = Responder {
            inner: Arc::new(Mutex::new(Some(req.reply_tx))),
            ctrl: Arc::clone(&ctrl),
        };
        let fallback_resp = Responder {
            inner: Arc::clone(&responder.inner),
            ctrl: Arc::clone(&ctrl),
        };
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            handler(req.op_id, req.payload, responder);
        }));
        if res.is_err() {
            replyErr(&fallback_resp, "invalid binary payload");
        }
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
        CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
    }
    Ok(())
}
