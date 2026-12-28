#![allow(non_snake_case)]

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
#[cfg(unix)]
use std::ffi::c_void;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream, UdpSocket};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
#[cfg(unix)]
use std::os::unix::net::{UnixListener, UnixStream};
#[cfg(unix)]
use std::sync::atomic::fence;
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
    pub traceparent: String,
    pub tracestate: String,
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
        let _h1 = thread::Builder::new()
            .spawn_scoped(s, move || {
                CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = parent_timeout);
                CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = pc1);
                CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = hx1);
                a();
                CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
                CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
                CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
            })
            .expect("octo: failed to spawn parRunTwo worker 1");
        let _h2 = thread::Builder::new()
            .spawn_scoped(s, move || {
                CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = parent_timeout);
                CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = parent_cancel);
                CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = parent_ctx);
                b();
                CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
                CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
                CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
            })
            .expect("octo: failed to spawn parRunTwo worker 2");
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
    static CURRENT_AUTO_SHM: RefCell<Option<bool>> = RefCell::new(None);
    static LAST_AUTO_SHM_BYTES: RefCell<usize> = RefCell::new(0);
}

const AUTO_SHM_FLAG_BIT: u32 = 0x8000_0000;
static DEFAULT_AUTO_SHM: AtomicBool = AtomicBool::new(false);
static DEFAULT_AUTO_SHM_INIT: OnceLock<()> = OnceLock::new();
static TARGET_UNIX_CACHE: OnceLock<Mutex<HashMap<String, bool>>> = OnceLock::new();

fn auto_shm_threshold() -> usize {
    static THRESH: OnceLock<usize> = OnceLock::new();
    *THRESH.get_or_init(|| match std::env::var("OCTO_SHM_AUTO_BYTES") {
        Ok(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                65_536
            } else {
                match trimmed.parse::<isize>() {
                    Ok(v) if v <= 0 => 0,
                    Ok(v) => v as usize,
                    Err(_) => 65_536,
                }
            }
        }
        Err(_) => 65_536,
    })
}

fn auto_shm_run_dir_set() -> bool {
    static SET: OnceLock<bool> = OnceLock::new();
    *SET.get_or_init(|| {
        std::env::var("OCTO_RUN_DIR")
            .map(|v| !v.is_empty())
            .unwrap_or(false)
    })
}

fn ensure_default_auto_shm() -> bool {
    DEFAULT_AUTO_SHM_INIT.get_or_init(|| {
        DEFAULT_AUTO_SHM.store(auto_shm_threshold() > 0 && auto_shm_run_dir_set(), Ordering::SeqCst);
    });
    DEFAULT_AUTO_SHM.load(Ordering::Relaxed)
}

fn target_is_local_unix(target: &str) -> bool {
    if target.is_empty() {
        return false;
    }
    let cache = TARGET_UNIX_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Ok(g) = cache.lock() {
        if let Some(&v) = g.get(target) {
            return v;
        }
    }
    let upper = target.to_ascii_uppercase();
    let is_local = matches!(
        parse_octo_addr(&format!("OCTO_ADDR_{upper}"), &format!("OCTO_SOCK_{upper}")),
        Ok(OctoAddr::Unix(_))
    );
    if let Ok(mut g) = cache.lock() {
        g.insert(target.to_owned(), is_local);
    }
    is_local
}

fn is_auto_shm_allowed() -> bool {
    if auto_shm_threshold() == 0 || !auto_shm_run_dir_set() {
        return false;
    }
    CURRENT_AUTO_SHM.with(|c| match *c.borrow() {
        Some(v) => v,
        None => ensure_default_auto_shm(),
    })
}

pub fn pushAutoShmForTarget(target: &str) -> bool {
    if auto_shm_threshold() == 0 || !auto_shm_run_dir_set() {
        return false;
    }
    let want = target_is_local_unix(target);
    let def = ensure_default_auto_shm();
    CURRENT_AUTO_SHM.with(|c| {
        let mut bm = c.borrow_mut();
        let prev = bm.unwrap_or(def);
        *bm = if want == def { None } else { Some(want) };
        prev
    })
}

pub fn popAutoShm(prev: bool) {
    if auto_shm_threshold() == 0 || !auto_shm_run_dir_set() {
        return;
    }
    let def = ensure_default_auto_shm();
    CURRENT_AUTO_SHM.with(|c| {
        *c.borrow_mut() = if prev == def { None } else { Some(prev) };
    });
}

fn is_valid_auto_shm_path(p: &str) -> bool {
    if p.is_empty() || p.contains("..") {
        return false;
    }
    let path = std::path::Path::new(p);
    let base_dir = std::path::PathBuf::from(octo_shm_dir());
    let Some(parent) = path.parent() else { return false };
    let Some(fname) = path.file_name().and_then(|s| s.to_str()) else { return false };
    parent == base_dir && fname.starts_with("octo-abuf-") && fname.ends_with(".shm")
}

fn cleanup_auto_shm_in_payload(payload: &[u8]) {
    if payload.len() < 20 || !auto_shm_run_dir_set() {
        return;
    }
    let prefix = std::path::PathBuf::from(octo_shm_dir())
        .join("octo-abuf-")
        .to_string_lossy()
        .into_owned();
    let pb = prefix.as_bytes();
    if pb.len() + 8 > payload.len() {
        return;
    }
    let mut pos = 4usize;
    while pos + pb.len() <= payload.len() {
        if &payload[pos..pos + pb.len()] == pb {
            let hdr = u32::from_le_bytes([
                payload[pos - 4],
                payload[pos - 3],
                payload[pos - 2],
                payload[pos - 1],
            ]);
            if (hdr & AUTO_SHM_FLAG_BIT) != 0 {
                let plen = (hdr & !AUTO_SHM_FLAG_BIT) as usize;
                if plen >= pb.len() + 4 && plen <= 4096 && pos + plen + 4 <= payload.len() {
                    if let Ok(path) = std::str::from_utf8(&payload[pos..pos + plen]) {
                        if is_valid_auto_shm_path(path) {
                            let _ = std::fs::remove_file(path);
                            pos += plen + 4;
                            continue;
                        }
                    }
                }
            }
        }
        pos += 1;
    }
}

fn write_auto_shm_file(b: &[u8]) -> Option<String> {
    let seq = SHM_SEQ.fetch_add(1, Ordering::Relaxed);
    let path = format!("{}/octo-abuf-rs-{}-{}.shm", octo_shm_dir(), std::process::id(), seq);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let Ok(mut file) = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&path)
        else {
            return None;
        };
        if !b.is_empty() && file.write_all(b).is_err() {
            drop(file);
            let _ = std::fs::remove_file(&path);
            return None;
        }
        Some(path)
    }
    #[cfg(not(unix))]
    {
        if std::fs::write(&path, b).is_ok() {
            Some(path)
        } else {
            None
        }
    }
}

fn read_and_unlink_auto_shm_file(path: &str, byte_len: usize) -> Result<Vec<u8>, String> {
    if !is_valid_auto_shm_path(path) {
        return Err(format!("octopurs wire invalid auto-SHM path: {path}"));
    }
    struct UnlinkGuard<'a>(&'a str);
    impl<'a> Drop for UnlinkGuard<'a> {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(self.0);
        }
    }
    let _guard = UnlinkGuard(path);
    if byte_len == 0 {
        return Ok(Vec::new());
    }
    #[cfg(unix)]
    {
        let file = std::fs::File::open(path)
            .map_err(|e| format!("octopurs auto-SHM open {path}: {e}"))?;
        let ptr = unsafe {
            mmap(
                std::ptr::null_mut(),
                byte_len,
                1, // PROT_READ
                MAP_SHARED_FLAG,
                file.as_raw_fd(),
                0,
            )
        };
        drop(file);
        if ptr == (!0usize) as *mut c_void || ptr.is_null() {
            let raw = std::fs::read(path)
                .map_err(|e| format!("octopurs auto-SHM read {path}: {e}"))?;
            if raw.len() != byte_len {
                return Err(format!("octopurs auto-SHM size mismatch {path}: got {} want {}", raw.len(), byte_len));
            }
            return Ok(raw);
        }
        let out = unsafe { std::slice::from_raw_parts(ptr as *const u8, byte_len).to_vec() };
        unsafe {
            let _ = munmap(ptr, byte_len);
        }
        Ok(out)
    }
    #[cfg(not(unix))]
    {
        let raw = std::fs::read(path)
            .map_err(|e| format!("octopurs auto-SHM read {path}: {e}"))?;
        if raw.len() != byte_len {
            return Err(format!("octopurs auto-SHM size mismatch {path}: got {} want {}", raw.len(), byte_len));
        }
        Ok(raw)
    }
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

pub fn getTimeoutMs() -> i64 {
    CURRENT_TIMEOUT_MS.with(|c| *c.borrow())
}

struct TimeoutResetGuard(i64);
impl Drop for TimeoutResetGuard {
    fn drop(&mut self) {
        popTimeoutMs(self.0);
    }
}

pub fn runWithTimeoutMs(ms: i64, action: impl Fn()) {
    let prev = pushTimeoutMs(ms);
    let _guard = TimeoutResetGuard(prev);
    action();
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
        #[cfg(unix)]
        OctoAddr::Unix(p) => match UnixStream::connect(&p) {
            Ok(s) => OctoStream::Unix(s),
            Err(_) => return,
        },
        #[cfg(not(unix))]
        OctoAddr::Unix(_) => return,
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
        #[cfg(unix)]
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
        #[cfg(not(unix))]
        OctoAddr::Unix(_) => {}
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
    #[cfg(unix)]
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl OctoStream {
    fn try_clone(&self) -> std::io::Result<Self> {
        match self {
            #[cfg(unix)]
            OctoStream::Unix(s) => s.try_clone().map(OctoStream::Unix),
            OctoStream::Tcp(s) => s.try_clone().map(OctoStream::Tcp),
        }
    }

    fn set_timeouts(&self, dur: Option<Duration>) {
        match self {
            #[cfg(unix)]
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
            #[cfg(unix)]
            OctoStream::Unix(s) => s.read(buf),
            OctoStream::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for OctoStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            #[cfg(unix)]
            OctoStream::Unix(s) => s.write(buf),
            OctoStream::Tcp(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            #[cfg(unix)]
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

enum ReplySink {
    Channel(mpsc::Sender<StreamEvent>),
    DirectUds {
        req_id: u32,
        op_id: u16,
        write_tx: mpsc::Sender<(u32, u16, u8, u8, Vec<u8>)>,
        active_ctrls: Arc<Mutex<HashMap<u32, Arc<ReqCtrl>>>>,
    },
    #[cfg(unix)]
    DirectShm {
        req_id: u32,
        op_id: u16,
        ring: Arc<ShmRing>,
        active_ctrls: Arc<Mutex<HashMap<u32, Arc<ReqCtrl>>>>,
    },
    Noop,
}

struct ReplySinkGuard {
    sink: Option<ReplySink>,
    ctrl: Arc<ReqCtrl>,
}

impl ReplySinkGuard {
    fn cleanup_active(&mut self) {
        match &self.sink {
            Some(ReplySink::DirectUds { req_id, active_ctrls, .. }) => {
                if let Ok(mut m) = active_ctrls.lock() {
                    m.remove(req_id);
                }
            }
            #[cfg(unix)]
            Some(ReplySink::DirectShm { req_id, active_ctrls, .. }) => {
                if let Ok(mut m) = active_ctrls.lock() {
                    m.remove(req_id);
                }
            }
            _ => {}
        }
    }

    fn send_unary_ok(&mut self, payload: &[u8]) {
        if self.ctrl.cancelled.load(Ordering::SeqCst) {
            cleanup_auto_shm_in_payload(payload);
            self.cleanup_active();
            self.sink = None;
            return;
        }
        if let Some(sink) = self.sink.take() {
            match sink {
                ReplySink::Channel(tx) => {
                    if tx.send(StreamEvent::UnaryOk(payload.to_vec())).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                }
                ReplySink::DirectUds {
                    req_id,
                    op_id,
                    write_tx,
                    active_ctrls,
                } => {
                    if write_tx.send((req_id, op_id, 0, 0, payload.to_vec())).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                #[cfg(unix)]
                ReplySink::DirectShm {
                    req_id,
                    op_id,
                    ring,
                    active_ctrls,
                } => {
                    if ring.write_frame(req_id, op_id, 0, 0, payload).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                ReplySink::Noop => {
                    cleanup_auto_shm_in_payload(payload);
                }
            }
        } else {
            cleanup_auto_shm_in_payload(payload);
        }
    }

    fn send_err(&mut self, msg: &str) {
        if self.ctrl.cancelled.load(Ordering::SeqCst) {
            self.cleanup_active();
            self.sink = None;
            return;
        }
        if let Some(sink) = self.sink.take() {
            match sink {
                ReplySink::Channel(tx) => {
                    let _ = tx.send(StreamEvent::Err(msg.to_owned()));
                }
                ReplySink::DirectUds {
                    req_id,
                    op_id,
                    write_tx,
                    active_ctrls,
                } => {
                    let _ = write_tx.send((req_id, op_id, 0, 1, msg.as_bytes().to_vec()));
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                #[cfg(unix)]
                ReplySink::DirectShm {
                    req_id,
                    op_id,
                    ring,
                    active_ctrls,
                } => {
                    let _ = ring.write_frame(req_id, op_id, 0, 1, msg.as_bytes());
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                ReplySink::Noop => {}
            }
        }
    }

    fn send_chunk(&mut self, payload: &[u8]) {
        if self.ctrl.cancelled.load(Ordering::SeqCst) {
            cleanup_auto_shm_in_payload(payload);
            return;
        }
        if let Some(ref sink) = self.sink {
            match sink {
                ReplySink::Channel(tx) => {
                    if tx.send(StreamEvent::Chunk(payload.to_vec())).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                }
                ReplySink::DirectUds {
                    req_id,
                    op_id,
                    write_tx,
                    ..
                } => {
                    if write_tx.send((*req_id, *op_id, 1, 0, payload.to_vec())).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                }
                #[cfg(unix)]
                ReplySink::DirectShm {
                    req_id,
                    op_id,
                    ring,
                    ..
                } => {
                    if ring.write_frame(*req_id, *op_id, 1, 0, payload).is_err() {
                        cleanup_auto_shm_in_payload(payload);
                    }
                }
                ReplySink::Noop => {
                    cleanup_auto_shm_in_payload(payload);
                }
            }
        } else {
            cleanup_auto_shm_in_payload(payload);
        }
    }

    fn send_end(&mut self) {
        if self.ctrl.cancelled.load(Ordering::SeqCst) {
            self.cleanup_active();
            self.sink = None;
            return;
        }
        if let Some(sink) = self.sink.take() {
            match sink {
                ReplySink::Channel(tx) => {
                    let _ = tx.send(StreamEvent::End);
                }
                ReplySink::DirectUds {
                    req_id,
                    op_id,
                    write_tx,
                    active_ctrls,
                } => {
                    let _ = write_tx.send((req_id, op_id, 2, 0, Vec::new()));
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                #[cfg(unix)]
                ReplySink::DirectShm {
                    req_id,
                    op_id,
                    ring,
                    active_ctrls,
                } => {
                    let _ = ring.write_frame(req_id, op_id, 2, 0, &[]);
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                ReplySink::Noop => {}
            }
        }
    }
}

impl Drop for ReplySinkGuard {
    fn drop(&mut self) {
        if let Some(sink) = self.sink.take() {
            let cancelled = self.ctrl.cancelled.load(Ordering::SeqCst);
            match sink {
                ReplySink::Channel(_) | ReplySink::Noop => {}
                ReplySink::DirectUds {
                    req_id,
                    op_id,
                    write_tx,
                    active_ctrls,
                } => {
                    if !cancelled {
                        let _ = write_tx.send((
                            req_id,
                            op_id,
                            0,
                            1,
                            b"handler dropped responder".to_vec(),
                        ));
                    }
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
                #[cfg(unix)]
                ReplySink::DirectShm {
                    req_id,
                    op_id,
                    ring,
                    active_ctrls,
                } => {
                    if !cancelled {
                        let _ = ring.write_frame(req_id, op_id, 0, 1, b"handler dropped responder");
                    }
                    if let Ok(mut m) = active_ctrls.lock() {
                        m.remove(&req_id);
                    }
                }
            }
        }
    }
}

#[derive(Clone)]
pub struct Responder {
    inner: Arc<Mutex<ReplySinkGuard>>,
    ctrl: Arc<ReqCtrl>,
}

impl Responder {
    fn from_sink(sink: ReplySink, ctrl: Arc<ReqCtrl>) -> Self {
        Self {
            inner: Arc::new(Mutex::new(ReplySinkGuard {
                sink: Some(sink),
                ctrl: Arc::clone(&ctrl),
            })),
            ctrl,
        }
    }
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
    let thresh = auto_shm_threshold();
    if thresh > 0 && b.len() >= thresh && is_auto_shm_allowed() {
        if let Some(p) = write_auto_shm_file(b) {
            let pb = p.as_bytes();
            if !pb.is_empty() && pb.len() <= 4096 {
                let hdr = AUTO_SHM_FLAG_BIT | (pb.len() as u32);
                w.buf.extend_from_slice(&hdr.to_le_bytes());
                w.buf.extend_from_slice(pb);
                w.buf.extend_from_slice(&(b.len() as u32).to_le_bytes());
                if trace_enabled() {
                    LAST_AUTO_SHM_BYTES.with(|c| *c.borrow_mut() += b.len());
                }
                return;
            }
        }
    }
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
    let hdr_bytes = read_exact_slice(r, 4)?;
    let hdr = u32::from_le_bytes([hdr_bytes[0], hdr_bytes[1], hdr_bytes[2], hdr_bytes[3]]);
    if (hdr & AUTO_SHM_FLAG_BIT) != 0 {
        let plen = (hdr & !AUTO_SHM_FLAG_BIT) as usize;
        if plen == 0 || plen > 4096 {
            return Err(format!("octopurs invalid auto-SHM path length: {plen}"));
        }
        let pb = read_exact_slice(r, plen)?;
        let path = String::from_utf8(pb.to_vec()).map_err(|e| format!("invalid auto-SHM path utf-8: {e}"))?;
        let bl_bytes = read_exact_slice(r, 4)?;
        let blen = u32::from_le_bytes([bl_bytes[0], bl_bytes[1], bl_bytes[2], bl_bytes[3]]) as usize;
        return read_and_unlink_auto_shm_file(&path, blen);
    }
    let n = hdr as i32 as i64;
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
        .unwrap_or_else(|| std::env::temp_dir().join("octopurs").to_string_lossy().into_owned());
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
    if let Ok(mut guard) = r.inner.lock() {
        guard.send_unary_ok(payload);
    }
}

pub fn replyErr(r: &Responder, msg: &str) {
    if let Ok(mut guard) = r.inner.lock() {
        guard.send_err(msg);
    }
}

pub fn sendStreamChunk(r: &Responder, payload: &[u8]) {
    if !r.ctrl.acquire_credit() {
        cleanup_auto_shm_in_payload(payload);
        return;
    }
    if let Ok(mut guard) = r.inner.lock() {
        guard.send_chunk(payload);
    }
}

pub fn sendStreamEnd(r: &Responder) {
    if let Ok(mut guard) = r.inner.lock() {
        guard.send_end();
    }
}

// --- Hybrid POSIX mmap SHM Ring Buffer Transport (Go <-> Rust) ---

const SHM_RING_CAP: usize = 262_144; // 256 KiB per direction (power of 2)
const SHM_RING_MASK: usize = SHM_RING_CAP - 1;
const SHM_MAX_INLINE: usize = 65_536; // 64 KiB inline threshold
const SHM_OFF_CLOSED: usize = 12;
const SHM_OFF_C2S_HEAD: usize = 64;
const SHM_OFF_C2S_TAIL: usize = 128;
const SHM_OFF_C2S_SLEEP: usize = 192;
const SHM_OFF_S2C_HEAD: usize = 256;
const SHM_OFF_S2C_TAIL: usize = 320;
const SHM_OFF_S2C_SLEEP: usize = 384;
const SHM_OFF_C2S_BUF: usize = 512;
const SHM_OFF_S2C_BUF: usize = SHM_OFF_C2S_BUF + SHM_RING_CAP;
const SHM_TOTAL_SIZE: usize = SHM_OFF_S2C_BUF + SHM_RING_CAP;
const FLAG_SHM_NEGOTIATE: u8 = 7;
const FLAG_OVERFLOW_FILE: u8 = 0x80;
const SHM_SPIN_US: u64 = 40;

#[cfg(unix)]
const PROT_READ_WRITE: i32 = 3; // PROT_READ (1) | PROT_WRITE (2)
#[cfg(unix)]
const MAP_SHARED_FLAG: i32 = 1; // MAP_SHARED (1)

#[cfg(unix)]
extern "C" {
    fn mmap(
        addr: *mut c_void,
        len: usize,
        prot: i32,
        flags: i32,
        fd: i32,
        offset: i64,
    ) -> *mut c_void;
    fn munmap(addr: *mut c_void, len: usize) -> i32;
    fn pipe(fds: *mut i32) -> i32;
    fn read(fd: i32, buf: *mut c_void, count: usize) -> isize;
    fn write(fd: i32, buf: *const c_void, count: usize) -> isize;
    fn close(fd: i32) -> i32;
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}

#[cfg(unix)]
static SIG_PIPE_W: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(-1);

#[cfg(unix)]
extern "C" fn octo_sig_handler(_sig: i32) {
    let fd = SIG_PIPE_W.load(Ordering::Relaxed);
    if fd >= 0 {
        let b: u8 = 1;
        unsafe {
            let _ = write(fd, &b as *const u8 as *const c_void, 1);
        }
    }
}

#[cfg(unix)]
fn install_shutdown_signal_watcher(on_signal: impl FnOnce() + Send + 'static) {
    let mut fds = [-1i32; 2];
    if unsafe { pipe(fds.as_mut_ptr()) } != 0 {
        return;
    }
    let rfd = fds[0];
    let wfd = fds[1];
    SIG_PIPE_W.store(wfd, Ordering::SeqCst);
    unsafe {
        let _ = signal(2, octo_sig_handler);  // SIGINT
        let _ = signal(15, octo_sig_handler); // SIGTERM
    }
    thread::spawn(move || {
        let mut buf = [0u8; 16];
        loop {
            let n = unsafe { read(rfd, buf.as_mut_ptr() as *mut c_void, buf.len()) };
            if n > 0 {
                break;
            }
            if n == 0 {
                break;
            }
        }
        unsafe {
            let _ = close(rfd);
        }
        on_signal();
    });
}

#[cfg(not(unix))]
fn install_shutdown_signal_watcher(_on_signal: impl FnOnce() + Send + 'static) {}

fn shm_transport_enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| match std::env::var("OCTO_TRANSPORT") {
        Ok(v) => {
            let s = v.trim().to_ascii_lowercase();
            s.is_empty() || s == "auto" || s == "shm"
        }
        Err(_) => true,
    })
}

fn trace_enabled() -> bool {
    static TRACE: OnceLock<bool> = OnceLock::new();
    *TRACE.get_or_init(|| std::env::var("OCTO_TRACE").as_deref() == Ok("1"))
}

fn self_name_cached() -> &'static str {
    static SELF_NAME: OnceLock<String> = OnceLock::new();
    SELF_NAME.get_or_init(|| std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned()))
}

fn base_call_timeout_cached() -> Duration {
    static BASE: OnceLock<Duration> = OnceLock::new();
    *BASE.get_or_init(|| {
        std::env::var("OCTO_CALL_TIMEOUT_MS")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .filter(|&ms| ms > 0)
            .map(Duration::from_millis)
            .unwrap_or_else(|| Duration::from_secs(30))
    })
}

fn target_supports_shm(target: &str) -> bool {
    target == "rust" || target == "go"
}

#[cfg(unix)]
struct ShmRing {
    ptr: *mut u8,
    wake_sock: UnixStream,
    is_client: bool,
    write_mu: Mutex<()>,
    read_mu: Mutex<()>,
}

#[cfg(unix)]
unsafe impl Send for ShmRing {}
#[cfg(unix)]
unsafe impl Sync for ShmRing {}

#[cfg(unix)]
impl Drop for ShmRing {
    fn drop(&mut self) {
        self.mark_closed();
        self.drain_unread_overflows();
        if !self.ptr.is_null() {
            unsafe {
                let _ = munmap(self.ptr as *mut c_void, SHM_TOTAL_SIZE);
            }
            self.ptr = std::ptr::null_mut();
        }
    }
}

#[cfg(unix)]
impl ShmRing {
    #[inline]
    fn u32_at(&self, off: usize) -> &AtomicU32 {
        unsafe { &*(self.ptr.add(off) as *const AtomicU32) }
    }

    #[inline]
    fn u64_at(&self, off: usize) -> &AtomicU64 {
        unsafe { &*(self.ptr.add(off) as *const AtomicU64) }
    }

    #[inline]
    fn closed_flag(&self) -> &AtomicU32 {
        self.u32_at(SHM_OFF_CLOSED)
    }

    #[inline]
    fn w_head(&self) -> &AtomicU64 {
        self.u64_at(if self.is_client { SHM_OFF_C2S_HEAD } else { SHM_OFF_S2C_HEAD })
    }

    #[inline]
    fn w_tail(&self) -> &AtomicU64 {
        self.u64_at(if self.is_client { SHM_OFF_C2S_TAIL } else { SHM_OFF_S2C_TAIL })
    }

    #[inline]
    fn w_sleep(&self) -> &AtomicU32 {
        self.u32_at(if self.is_client { SHM_OFF_C2S_SLEEP } else { SHM_OFF_S2C_SLEEP })
    }

    #[inline]
    fn w_buf_off(&self) -> usize {
        if self.is_client { SHM_OFF_C2S_BUF } else { SHM_OFF_S2C_BUF }
    }

    #[inline]
    fn r_head(&self) -> &AtomicU64 {
        self.u64_at(if self.is_client { SHM_OFF_S2C_HEAD } else { SHM_OFF_C2S_HEAD })
    }

    #[inline]
    fn r_tail(&self) -> &AtomicU64 {
        self.u64_at(if self.is_client { SHM_OFF_S2C_TAIL } else { SHM_OFF_C2S_TAIL })
    }

    #[inline]
    fn r_sleep(&self) -> &AtomicU32 {
        self.u32_at(if self.is_client { SHM_OFF_S2C_SLEEP } else { SHM_OFF_C2S_SLEEP })
    }

    #[inline]
    fn r_buf_off(&self) -> usize {
        if self.is_client { SHM_OFF_S2C_BUF } else { SHM_OFF_C2S_BUF }
    }

    fn mark_closed(&self) {
        if !self.ptr.is_null() {
            self.closed_flag().store(1, Ordering::SeqCst);
        }
        let _ = self.wake_sock.shutdown(Shutdown::Both);
    }

    #[inline]
    fn is_closed(&self) -> bool {
        self.closed_flag().load(Ordering::Acquire) != 0
    }

    fn copy_in(&self, pos: u64, src: &[u8]) {
        if src.is_empty() {
            return;
        }
        let off = (pos as usize) & SHM_RING_MASK;
        let base = unsafe { self.ptr.add(self.w_buf_off()) };
        let first = SHM_RING_CAP - off;
        unsafe {
            if first >= src.len() {
                std::ptr::copy_nonoverlapping(src.as_ptr(), base.add(off), src.len());
            } else {
                std::ptr::copy_nonoverlapping(src.as_ptr(), base.add(off), first);
                std::ptr::copy_nonoverlapping(src.as_ptr().add(first), base, src.len() - first);
            }
        }
    }

    fn copy_out(&self, pos: u64, dst: &mut [u8]) {
        if dst.is_empty() {
            return;
        }
        let off = (pos as usize) & SHM_RING_MASK;
        let base = unsafe { self.ptr.add(self.r_buf_off()) };
        let first = SHM_RING_CAP - off;
        unsafe {
            if first >= dst.len() {
                std::ptr::copy_nonoverlapping(base.add(off), dst.as_mut_ptr(), dst.len());
            } else {
                std::ptr::copy_nonoverlapping(base.add(off), dst.as_mut_ptr(), first);
                std::ptr::copy_nonoverlapping(base, dst.as_mut_ptr().add(first), dst.len() - first);
            }
        }
    }

    fn drain_unread_overflows(&self) {
        if self.ptr.is_null() {
            return;
        }
        // Clean any unread FLAG_OVERFLOW_FILE temp files in our receive buffer
        // (and any unconsumed overflow files we wrote if the peer died/closed).
        for (head_a, tail_a, buf_off) in [
            (self.r_head(), self.r_tail(), self.r_buf_off()),
            (self.w_head(), self.w_tail(), self.w_buf_off()),
        ] {
            let mut tail = tail_a.load(Ordering::Acquire);
            let head = head_a.load(Ordering::Acquire);
            while head > tail && (head - tail) >= 12 && (head - tail) <= (SHM_RING_CAP as u64) {
                let mut hdr = [0u8; 12];
                let off = (tail as usize) & SHM_RING_MASK;
                let base = unsafe { self.ptr.add(buf_off) };
                let first = SHM_RING_CAP - off;
                unsafe {
                    if first >= 12 {
                        std::ptr::copy_nonoverlapping(base.add(off), hdr.as_mut_ptr(), 12);
                    } else {
                        std::ptr::copy_nonoverlapping(base.add(off), hdr.as_mut_ptr(), first);
                        std::ptr::copy_nonoverlapping(base, hdr.as_mut_ptr().add(first), 12 - first);
                    }
                }
                let p_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
                let fl = hdr[10];
                if 12 + p_len > head - tail {
                    break;
                }
                if (fl & FLAG_OVERFLOW_FILE) != 0 && p_len > 0 && p_len <= 4096 {
                    let mut p_bytes = vec![0u8; p_len as usize];
                    let poff = (tail.wrapping_add(12) as usize) & SHM_RING_MASK;
                    let pfirst = SHM_RING_CAP - poff;
                    unsafe {
                        if pfirst >= p_bytes.len() {
                            std::ptr::copy_nonoverlapping(base.add(poff), p_bytes.as_mut_ptr(), p_bytes.len());
                        } else {
                            std::ptr::copy_nonoverlapping(base.add(poff), p_bytes.as_mut_ptr(), pfirst);
                            std::ptr::copy_nonoverlapping(base, p_bytes.as_mut_ptr().add(pfirst), p_bytes.len() - pfirst);
                        }
                    }
                    let path_str = String::from_utf8_lossy(&p_bytes);
                    let _ = std::fs::remove_file(path_str.as_ref());
                } else if p_len > 0 {
                    let mut p_bytes = vec![0u8; p_len as usize];
                    let poff = (tail.wrapping_add(12) as usize) & SHM_RING_MASK;
                    let pfirst = SHM_RING_CAP - poff;
                    unsafe {
                        if pfirst >= p_bytes.len() {
                            std::ptr::copy_nonoverlapping(base.add(poff), p_bytes.as_mut_ptr(), p_bytes.len());
                        } else {
                            std::ptr::copy_nonoverlapping(base.add(poff), p_bytes.as_mut_ptr(), pfirst);
                            std::ptr::copy_nonoverlapping(base, p_bytes.as_mut_ptr().add(pfirst), p_bytes.len() - pfirst);
                        }
                    }
                    cleanup_auto_shm_in_payload(&p_bytes);
                }
                tail = tail.wrapping_add(12 + p_len);
            }
        }
    }

    fn write_frame(
        &self,
        req_id: u32,
        op_id: u16,
        flags: u8,
        status: u8,
        payload: &[u8],
    ) -> std::io::Result<()> {
        if self.is_closed() {
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "shm closed"));
        }
        let mut wire_flags = flags;
        let overflow_bytes: Vec<u8>;
        let mut overflow_path: Option<String> = None;
        let wire_payload: &[u8] = if payload.len() > SHM_MAX_INLINE {
            let r = shmWriteImpl(payload)
                .map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
            wire_flags |= FLAG_OVERFLOW_FILE;
            overflow_path = Some(r.path.clone());
            overflow_bytes = r.path.into_bytes();
            &overflow_bytes
        } else {
            payload
        };

        let need = (12 + wire_payload.len()) as u64;
        let mut hdr = [0u8; 12];
        hdr[0..4].copy_from_slice(&(wire_payload.len() as u32).to_le_bytes());
        hdr[4..8].copy_from_slice(&req_id.to_le_bytes());
        hdr[8..10].copy_from_slice(&op_id.to_le_bytes());
        hdr[10] = wire_flags;
        hdr[11] = status;

        let _guard = self
            .write_mu
            .lock()
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::Other, "shm write lock"))?;
        if self.is_closed() {
            if let Some(ref p) = overflow_path {
                let _ = std::fs::remove_file(p);
            }
            return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "shm closed"));
        }
        let head = self.w_head().load(Ordering::Relaxed);
        let mut spin_count = 0u32;
        while (SHM_RING_CAP as u64) - head.wrapping_sub(self.w_tail().load(Ordering::Acquire)) < need {
            if self.is_closed() {
                if let Some(ref p) = overflow_path {
                    let _ = std::fs::remove_file(p);
                }
                return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "shm closed"));
            }
            spin_count = spin_count.saturating_add(1);
            if spin_count < 256 {
                std::hint::spin_loop();
            } else {
                thread::sleep(Duration::from_micros(50));
            }
        }
        self.copy_in(head, &hdr);
        self.copy_in(head.wrapping_add(12), wire_payload);
        self.w_head().store(head.wrapping_add(need), Ordering::Release);
        // SeqCst Dekker barrier before checking whether peer is sleeping
        fence(Ordering::SeqCst);
        if self.w_sleep().load(Ordering::Acquire) != 0 {
            if self.w_sleep().swap(0, Ordering::SeqCst) != 0 {
                let mut ws = &self.wake_sock;
                if let Err(e) = ws.write_all(&[1u8]) {
                    self.closed_flag().store(1, Ordering::SeqCst);
                    if let Some(ref p) = overflow_path {
                        let _ = std::fs::remove_file(p);
                    }
                    return Err(e);
                }
            }
        }
        if self.is_closed() {
            if let Some(ref p) = overflow_path {
                let _ = std::fs::remove_file(p);
            }
        }
        Ok(())
    }

    fn read_frame_timeout(
        &self,
        timeout: Option<Duration>,
    ) -> std::io::Result<(u32, u16, u8, u8, Vec<u8>)> {
        let _rguard = self
            .read_mu
            .lock()
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::Other, "shm read lock"))?;
        let deadline = timeout.map(|d| Instant::now() + d);
        let mut wake_buf = [0u8; 64];
        let tail = self.r_tail().load(Ordering::Relaxed);

        loop {
            if self.r_head().load(Ordering::Acquire) != tail {
                break;
            }
            if self.is_closed() {
                return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "shm closed"));
            }
            // Adaptive hot-burst spin (~40 us) with zero syscalls
            let spin_start = Instant::now();
            let mut spun = false;
            let mut iter = 0u32;
            loop {
                if self.r_head().load(Ordering::Acquire) != tail {
                    spun = true;
                    break;
                }
                if self.is_closed() {
                    return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "shm closed"));
                }
                iter = iter.wrapping_add(1);
                if (iter & 63) == 0 {
                    let now = Instant::now();
                    if let Some(dl) = deadline {
                        if now >= dl {
                            return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "shm timeout"));
                        }
                    }
                    if now.duration_since(spin_start) >= Duration::from_micros(SHM_SPIN_US) {
                        break;
                    }
                }
                std::hint::spin_loop();
            }
            if spun {
                break;
            }

            // Transition to 0% idle CPU sleep using Dekker store-load barrier
            self.r_sleep().swap(1, Ordering::SeqCst);
            if self.r_head().load(Ordering::SeqCst) != tail {
                self.r_sleep().store(0, Ordering::Release);
                break;
            }
            if self.is_closed() {
                self.r_sleep().store(0, Ordering::Release);
                return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "shm closed"));
            }
            if let Some(dl) = deadline {
                let now = Instant::now();
                if now >= dl {
                    self.r_sleep().store(0, Ordering::Release);
                    return Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "shm timeout"));
                }
                let _ = self.wake_sock.set_read_timeout(Some(dl - now));
            } else {
                let _ = self.wake_sock.set_read_timeout(None);
            }
            let mut rs = &self.wake_sock;
            let rres = rs.read(&mut wake_buf);
            self.r_sleep().store(0, Ordering::Release);
            match rres {
                Ok(0) => {
                    self.closed_flag().store(1, Ordering::SeqCst);
                    return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "shm wake eof"));
                }
                Ok(_) => {}
                Err(e) => {
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut
                    {
                        return Err(e);
                    }
                    self.closed_flag().store(1, Ordering::SeqCst);
                    return Err(e);
                }
            }
        }

        let mut hdr = [0u8; 12];
        self.copy_out(tail, &mut hdr);
        let p_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
        let req_id = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
        let op_id = u16::from_le_bytes([hdr[8], hdr[9]]);
        let mut flags = hdr[10];
        let status = hdr[11];
        let mut payload = vec![0u8; p_len];
        if p_len > 0 {
            self.copy_out(tail.wrapping_add(12), &mut payload);
        }
        self.r_tail()
            .store(tail.wrapping_add(12 + p_len as u64), Ordering::Release);

        if (flags & FLAG_OVERFLOW_FILE) != 0 {
            flags &= !FLAG_OVERFLOW_FILE;
            let p = String::from_utf8_lossy(&payload).into_owned();
            let raw = std::fs::read(&p)?;
            let _ = std::fs::remove_file(&p);
            payload = raw;
        }
        Ok((req_id, op_id, flags, status, payload))
    }
}

#[cfg(unix)]
enum ShmNegotiate {
    Accepted(Arc<ShmRing>),
    Rejected,
    Failed(std::io::Error),
}

#[cfg(unix)]
fn negotiate_client_shm(stream: &mut OctoStream, target: &str) -> ShmNegotiate {
    if !shm_transport_enabled() || !target_supports_shm(target) {
        return ShmNegotiate::Rejected;
    }
    let OctoStream::Unix(ref u) = stream else {
        return ShmNegotiate::Rejected;
    };
    let wake_clone = match u.try_clone() {
        Ok(c) => c,
        Err(e) => return ShmNegotiate::Failed(e),
    };
    let seq = SHM_SEQ.fetch_add(1, Ordering::Relaxed);
    let path = format!("{}/ring-rs-{}-{}.shm", octo_shm_dir(), std::process::id(), seq);
    let file = match std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(true)
        .open(&path)
    {
        Ok(f) => f,
        Err(e) => return ShmNegotiate::Failed(e),
    };
    if let Err(e) = file.set_len(SHM_TOTAL_SIZE as u64) {
        drop(file);
        let _ = std::fs::remove_file(&path);
        return ShmNegotiate::Failed(e);
    }
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            SHM_TOTAL_SIZE,
            PROT_READ_WRITE,
            MAP_SHARED_FLAG,
            file.as_raw_fd(),
            0,
        )
    };
    drop(file);
    if ptr == (!0usize) as *mut c_void || ptr.is_null() {
        let _ = std::fs::remove_file(&path);
        return ShmNegotiate::Failed(std::io::Error::new(std::io::ErrorKind::Other, "mmap failed"));
    }
    let base = ptr as *mut u8;
    unsafe {
        std::ptr::copy_nonoverlapping(b"OSHM".as_ptr(), base, 4);
        std::ptr::copy_nonoverlapping(1u32.to_le_bytes().as_ptr(), base.add(4), 4);
        std::ptr::copy_nonoverlapping((SHM_RING_CAP as u32).to_le_bytes().as_ptr(), base.add(8), 4);
        (&*(base.add(SHM_OFF_CLOSED) as *const AtomicU32)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_C2S_HEAD) as *const AtomicU64)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_C2S_TAIL) as *const AtomicU64)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_C2S_SLEEP) as *const AtomicU32)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_S2C_HEAD) as *const AtomicU64)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_S2C_TAIL) as *const AtomicU64)).store(0, Ordering::SeqCst);
        (&*(base.add(SHM_OFF_S2C_SLEEP) as *const AtomicU32)).store(0, Ordering::SeqCst);
    }

    if let Err(e) = write_frame(stream, 0, 0, FLAG_SHM_NEGOTIATE, 0, path.as_bytes()) {
        unsafe { let _ = munmap(ptr, SHM_TOTAL_SIZE); }
        let _ = std::fs::remove_file(&path);
        return ShmNegotiate::Failed(e);
    }
    match read_frame(stream) {
        Ok((_rid, _oid, rflags, rstatus, _body))
            if rflags == FLAG_SHM_NEGOTIATE && rstatus == 0 =>
        {
            let _ = wake_clone.set_read_timeout(None);
            let _ = wake_clone.set_write_timeout(None);
            ShmNegotiate::Accepted(Arc::new(ShmRing {
                ptr: base,
                wake_sock: wake_clone,
                is_client: true,
                write_mu: Mutex::new(()),
                read_mu: Mutex::new(()),
            }))
        }
        Ok((_rid, _oid, rflags, _rstatus, _body)) if rflags == FLAG_SHM_NEGOTIATE => {
            unsafe { let _ = munmap(ptr, SHM_TOTAL_SIZE); }
            let _ = std::fs::remove_file(&path);
            ShmNegotiate::Rejected
        }
        Ok(_) => {
            unsafe { let _ = munmap(ptr, SHM_TOTAL_SIZE); }
            let _ = std::fs::remove_file(&path);
            ShmNegotiate::Failed(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "unexpected frame during shm negotiation",
            ))
        }
        Err(e) => {
            unsafe { let _ = munmap(ptr, SHM_TOTAL_SIZE); }
            let _ = std::fs::remove_file(&path);
            ShmNegotiate::Failed(e)
        }
    }
}

#[cfg(unix)]
fn accept_server_shm(stream: &OctoStream, path: &str) -> Option<Arc<ShmRing>> {
    if !shm_transport_enabled() || path.is_empty() {
        return None;
    }
    let OctoStream::Unix(u) = stream else {
        return None;
    };
    let wake_clone = u.try_clone().ok()?;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if meta.len() as usize != SHM_TOTAL_SIZE {
        return None;
    }
    let ptr = unsafe {
        mmap(
            std::ptr::null_mut(),
            SHM_TOTAL_SIZE,
            PROT_READ_WRITE,
            MAP_SHARED_FLAG,
            file.as_raw_fd(),
            0,
        )
    };
    drop(file);
    if ptr == (!0usize) as *mut c_void || ptr.is_null() {
        return None;
    }
    let base = ptr as *mut u8;
    let valid = unsafe {
        let hdr = std::slice::from_raw_parts(base, 12);
        &hdr[0..4] == b"OSHM"
            && u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) == 1
            && u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]) as usize == SHM_RING_CAP
    };
    if !valid {
        unsafe { let _ = munmap(ptr, SHM_TOTAL_SIZE); }
        return None;
    }
    // Unlink immediately after both client and server hold mappings (zero leaked files on SIGKILL)
    let _ = std::fs::remove_file(path);
    let _ = wake_clone.set_read_timeout(None);
    let _ = wake_clone.set_write_timeout(None);
    Some(Arc::new(ShmRing {
        ptr: base,
        wake_sock: wake_clone,
        is_client: false,
        write_mu: Mutex::new(()),
        read_mu: Mutex::new(()),
    }))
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

enum PeerConn {
    #[cfg(unix)]
    Shm(Arc<ShmRing>),
    Uds(OctoStream),
}

fn peer_pool() -> &'static Mutex<HashMap<String, Vec<PeerConn>>> {
    static PEERS: OnceLock<Mutex<HashMap<String, Vec<PeerConn>>>> = OnceLock::new();
    PEERS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn uds_peer_pool() -> &'static Mutex<HashMap<String, Vec<OctoStream>>> {
    static UDS_PEERS: OnceLock<Mutex<HashMap<String, Vec<OctoStream>>>> = OnceLock::new();
    UDS_PEERS.get_or_init(|| Mutex::new(HashMap::new()))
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
    let base = base_call_timeout_cached();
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
        if let Some(list) = map.remove(target) {
            for pc in list {
                #[cfg(unix)]
                if let PeerConn::Shm(r) = pc {
                    r.mark_closed();
                }
                #[cfg(not(unix))]
                let _ = pc;
            }
        }
    }
    if let Ok(mut map) = uds_peer_pool().lock() {
        map.remove(target);
    }
}

enum BorrowErr {
    Timeout,
    HandshakeRejected(String),
    Transient(String),
}

fn dial_peer_stream_until(target: &str, deadline: Instant) -> Result<OctoStream, BorrowErr> {
    let upper = target.to_uppercase();
    let endpoint = parse_octo_addr(
        &format!("OCTO_ADDR_{upper}"),
        &format!("OCTO_SOCK_{upper}"),
    )
    .map_err(BorrowErr::Transient)?;
    let mut conn_err = String::new();
    for _ in 0..100 {
        let now = Instant::now();
        if now >= deadline {
            return Err(BorrowErr::Timeout);
        }
        let rem = deadline.saturating_duration_since(now);
        let attempt = match &endpoint {
            #[cfg(unix)]
            OctoAddr::Unix(p) => UnixStream::connect(p).map(OctoStream::Unix),
            #[cfg(not(unix))]
            OctoAddr::Unix(p) => Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                format!("unix socket '{p}' is not supported on this platform; use tcp://"),
            )),
            OctoAddr::Tcp(a) => TcpStream::connect(a).map(|s| {
                let _ = s.set_nodelay(true);
                OctoStream::Tcp(s)
            }),
        };
        match attempt {
            Ok(mut s) => {
                s.set_timeouts(Some(rem));
                match client_handshake(&mut s) {
                    Ok(()) => return Ok(s),
                    Err(he) => {
                        if he.contains("handshake rejected:") {
                            return Err(BorrowErr::HandshakeRejected(he));
                        }
                        if Instant::now() >= deadline {
                            return Err(BorrowErr::Timeout);
                        }
                        conn_err = he;
                        let sl = Duration::from_millis(25).min(deadline.saturating_duration_since(Instant::now()));
                        if sl.is_zero() {
                            return Err(BorrowErr::Timeout);
                        }
                        thread::sleep(sl);
                    }
                }
            }
            Err(e) => {
                if Instant::now() >= deadline {
                    return Err(BorrowErr::Timeout);
                }
                conn_err = e.to_string();
                let sl = Duration::from_millis(25).min(deadline.saturating_duration_since(Instant::now()));
                if sl.is_zero() {
                    return Err(BorrowErr::Timeout);
                }
                thread::sleep(sl);
            }
        }
    }
    Err(BorrowErr::Transient(format!("connect ({target}): {conn_err}")))
}

fn dial_peer_stream(target: &str, timeout: Duration) -> Result<OctoStream, String> {
    dial_peer_stream_until(target, Instant::now() + timeout).map_err(|e| match e {
        BorrowErr::Timeout => format!("octopurs RPC timeout connecting to {target}"),
        BorrowErr::HandshakeRejected(m) | BorrowErr::Transient(m) => m,
    })
}

fn borrow_peer_conn(target: &str, deadline: Instant, allow_shm: bool) -> Result<PeerConn, BorrowErr> {
    if allow_shm {
        if let Ok(mut map) = peer_pool().lock() {
            if let Some(list) = map.get_mut(target) {
                while let Some(pc) = list.pop() {
                    match &pc {
                        #[cfg(unix)]
                        PeerConn::Shm(r) if r.is_closed() => continue,
                        _ => return Ok(pc),
                    }
                }
            }
        }
        #[cfg(unix)]
        {
            let mut s = dial_peer_stream_until(target, deadline)?;
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                return Err(BorrowErr::Timeout);
            }
            s.set_timeouts(Some(rem));
            match negotiate_client_shm(&mut s, target) {
                ShmNegotiate::Accepted(ring) => return Ok(PeerConn::Shm(ring)),
                ShmNegotiate::Rejected => return Ok(PeerConn::Uds(s)),
                ShmNegotiate::Failed(e) => {
                    // Socket may be half-upgraded or out of sync (e.g. timed out mid-ack):
                    // drop `s` immediately and never fall back to reusing it as UDS.
                    drop(s);
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut
                        || Instant::now() >= deadline
                    {
                        return Err(BorrowErr::Timeout);
                    }
                    return Err(BorrowErr::Transient(format!("shm negotiate ({target}): {e}")));
                }
            }
        }
        #[cfg(not(unix))]
        {
            let s = dial_peer_stream_until(target, deadline)?;
            return Ok(PeerConn::Uds(s));
        }
    }
    if let Ok(mut map) = uds_peer_pool().lock() {
        if let Some(list) = map.get_mut(target) {
            if let Some(s) = list.pop() {
                return Ok(PeerConn::Uds(s));
            }
        }
    }
    Ok(PeerConn::Uds(dial_peer_stream_until(target, deadline)?))
}

fn return_peer_conn(target: &str, conn: PeerConn, allow_shm: bool) {
    if allow_shm {
        if let Ok(mut map) = peer_pool().lock() {
            let list = map.entry(target.to_owned()).or_default();
            if list.len() < 16 {
                list.push(conn);
            }
        }
    } else if let PeerConn::Uds(stream) = conn {
        if let Ok(mut map) = uds_peer_pool().lock() {
            let list = map.entry(target.to_owned()).or_default();
            if list.len() < 16 {
                list.push(stream);
            }
        }
    }
}

const FLAG_TRACE_CTX: u8 = 0x40;
static TRACE_RNG_SEQ: AtomicU64 = AtomicU64::new(1);

fn next_trace_u64() -> u64 {
    static SEED: OnceLock<u64> = OnceLock::new();
    let seed = *SEED.get_or_init(|| {
        let mut buf = [0u8; 8];
        if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
            if f.read_exact(&mut buf).is_ok() {
                return u64::from_le_bytes(buf);
            }
        }
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0x9e37_79b9_7f4a_7c15);
        nanos ^ ((std::process::id() as u64) << 32)
    });
    let mut z = seed.wrapping_add(TRACE_RNG_SEQ.fetch_add(1, Ordering::Relaxed).wrapping_mul(0x9e37_79b9_7f4a_7c15));
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    let out = z ^ (z >> 31);
    if out == 0 { 1 } else { out }
}

fn random_hex16() -> String {
    format!("{:016x}", next_trace_u64())
}

fn random_hex32() -> String {
    format!("{:016x}{:016x}", next_trace_u64(), next_trace_u64())
}

fn is_lower_hex(s: &str) -> bool {
    s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn parse_w3c_traceparent(raw: &str) -> Option<(String, String, String)> {
    let lower = raw.trim().to_ascii_lowercase();
    let mut it = lower.split('-');
    let ver = it.next()?;
    let tid = it.next()?;
    let pid = it.next()?;
    let fl = it.next()?;
    if it.next().is_some() {
        return None;
    }
    if ver.len() != 2 || ver == "ff" || !is_lower_hex(ver) {
        return None;
    }
    if tid.len() != 32 || !is_lower_hex(tid) || tid.bytes().all(|b| b == b'0') {
        return None;
    }
    if pid.len() != 16 || !is_lower_hex(pid) || pid.bytes().all(|b| b == b'0') {
        return None;
    }
    if fl.len() != 2 || !is_lower_hex(fl) {
        return None;
    }
    Some((tid.to_owned(), pid.to_owned(), fl.to_owned()))
}

fn make_outgoing_trace_payload<'a>(base_flags: u8, payload: &'a [u8]) -> (u8, std::borrow::Cow<'a, [u8]>, String) {
    let (mut tp, mut ts) = CURRENT_HTTP_CTX.with(|c| {
        let b = c.borrow();
        (b.traceparent.clone(), b.tracestate.clone())
    });
    if tp.is_empty() {
        if let Ok(env_tp) = std::env::var("OCTO_TRACEPARENT") {
            tp = env_tp.trim().to_owned();
            if !tp.is_empty() && ts.is_empty() {
                ts = std::env::var("OCTO_TRACESTATE").unwrap_or_default().trim().to_owned();
            }
        }
    }
    if tp.is_empty() {
        return (base_flags, std::borrow::Cow::Borrowed(payload), String::new());
    }
    let Some((tid, _old_span, fl)) = parse_w3c_traceparent(&tp) else {
        return (base_flags, std::borrow::Cow::Borrowed(payload), String::new());
    };
    let child_span = random_hex16();
    let child_tp = format!("00-{tid}-{child_span}-{fl}");
    let tpb = child_tp.as_bytes();
    let tsb_full = ts.as_bytes();
    let tsb = &tsb_full[..tsb_full.len().min(4096)];
    let mut out = Vec::with_capacity(4 + tpb.len() + tsb.len() + payload.len());
    out.extend_from_slice(&(tpb.len() as u16).to_le_bytes());
    out.extend_from_slice(tpb);
    out.extend_from_slice(&(tsb.len() as u16).to_le_bytes());
    out.extend_from_slice(tsb);
    out.extend_from_slice(payload);
    (base_flags | FLAG_TRACE_CTX, std::borrow::Cow::Owned(out), child_span)
}

fn unpack_incoming_trace_payload(flags: u8, payload: Vec<u8>) -> (u8, Vec<u8>, Option<HttpContextRaw>) {
    if (flags & FLAG_TRACE_CTX) == 0 {
        return (flags, payload, None);
    }
    let base_flags = flags & !FLAG_TRACE_CTX;
    if payload.len() < 4 {
        return (base_flags, payload, None);
    }
    let tp_len = u16::from_le_bytes([payload[0], payload[1]]) as usize;
    if 2 + tp_len + 2 > payload.len() {
        return (base_flags, payload, None);
    }
    let tp = String::from_utf8_lossy(&payload[2..2 + tp_len]).into_owned();
    let off = 2 + tp_len;
    let ts_len = u16::from_le_bytes([payload[off], payload[off + 1]]) as usize;
    if off + 2 + ts_len > payload.len() {
        return (base_flags, payload, None);
    }
    let ts = String::from_utf8_lossy(&payload[off + 2..off + 2 + ts_len]).into_owned();
    let body = payload[off + 2 + ts_len..].to_vec();
    let tid = parse_w3c_traceparent(&tp).map(|(t, _, _)| t).unwrap_or_default();
    let ctx = HttpContextRaw {
        traceId: tid,
        traceparent: tp,
        tracestate: ts,
        ..HttpContextRaw::default()
    };
    (base_flags, body, Some(ctx))
}

fn call_peer_sync(target: &str, op_id: u16, flags: u8, payload: &[u8]) -> Result<(Vec<u8>, bool), String> {
    let timeout = call_timeout_dur();
    let deadline = Instant::now() + timeout;
    let allow_shm = payload.len() <= SHM_MAX_INLINE
        && shm_transport_enabled()
        && target_supports_shm(target);
    let mut last_err = String::new();
    for retry in 0..6 {
        if retry > 0 {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
            }
            let delay = Duration::from_millis((50 * retry as u64).min(250)).min(rem);
            thread::sleep(delay);
        }
        if Instant::now() >= deadline {
            return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
        }
        let mut conn = match borrow_peer_conn(target, deadline, allow_shm) {
            Ok(c) => c,
            Err(BorrowErr::Timeout) => {
                return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
            }
            Err(BorrowErr::HandshakeRejected(e)) => return Err(e),
            Err(BorrowErr::Transient(e)) => {
                last_err = e;
                continue;
            }
        };

        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            #[cfg(unix)]
            if let PeerConn::Shm(ref ring) = conn {
                ring.mark_closed();
            }
            return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
        }

        let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
        match &mut conn {
            #[cfg(unix)]
            PeerConn::Shm(ring) => {
                if let Err(e) = ring.write_frame(req_id, op_id, flags, 0, payload) {
                    ring.mark_closed();
                    invalidate_peer_pool(target);
                    last_err = e.to_string();
                    continue;
                }
                match ring.read_frame_timeout(Some(rem)) {
                    Ok((rid, _op, flags, status, body)) => {
                        if rid != req_id || (status == 0 && flags != 0) {
                            ring.mark_closed();
                            invalidate_peer_pool(target);
                            last_err = format!("shm protocol desync calling {target}#{op_id}: req={req_id} got={rid} flags={flags}");
                            continue;
                        }
                        return_peer_conn(target, conn, true);
                        if status != 0 {
                            return Err(String::from_utf8_lossy(&body).into_owned());
                        } else {
                            return Ok((body, true));
                        }
                    }
                    Err(e) => {
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::TimedOut
                        {
                            let _ = ring.write_frame(req_id, op_id, 4, 0, &[]);
                            ring.mark_closed();
                            return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
                        }
                        ring.mark_closed();
                        invalidate_peer_pool(target);
                        last_err = e.to_string();
                        continue;
                    }
                }
            }
            PeerConn::Uds(stream) => {
                stream.set_timeouts(Some(rem));
                if let Err(e) = write_frame(stream, req_id, op_id, flags, 0, payload) {
                    invalidate_peer_pool(target);
                    last_err = e.to_string();
                    continue;
                }
                match read_frame(stream) {
                    Ok((rid, _op, flags, status, body)) => {
                        if rid != req_id || (status == 0 && flags != 0) {
                            invalidate_peer_pool(target);
                            last_err = format!("uds protocol desync calling {target}#{op_id}: req={req_id} got={rid} flags={flags}");
                            continue;
                        }
                        return_peer_conn(target, conn, allow_shm);
                        if status != 0 {
                            return Err(String::from_utf8_lossy(&body).into_owned());
                        } else {
                            return Ok((body, false));
                        }
                    }
                    Err(e) => {
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::TimedOut
                        {
                            let _ = write_frame(stream, req_id, op_id, 4, 0, &[]);
                            return Err(format!("octopurs RPC timeout calling {target}#{op_id}"));
                        }
                        invalidate_peer_pool(target);
                        last_err = e.to_string();
                        continue;
                    }
                }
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
    let do_trace = trace_enabled();
    let do_metrics = metrics_udp_socket().is_some();
    let start = if do_trace || do_metrics { Some(Instant::now()) } else { None };
    let auto_shm_bytes = if do_trace {
        LAST_AUTO_SHM_BYTES.with(|c| {
            let v = *c.borrow();
            *c.borrow_mut() = 0;
            v
        })
    } else {
        0
    };
    let (wire_flags, wire_payload, child_span) = make_outgoing_trace_payload(0, payload);
    match call_peer_sync(target, op_id as u16, wire_flags, &wire_payload) {
        Ok((reply, used_shm)) => {
            if let Some(t0) = start {
                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                let self_name = self_name_cached();
                if do_metrics {
                    emit_rpc_metric(self_name, target, op_id, "ok", ms);
                }
                if do_trace {
                    let trace_id = CURRENT_HTTP_CTX.with(|c| c.borrow().traceId.clone());
                    let trace_part = if trace_id.is_empty() && child_span.is_empty() {
                        String::new()
                    } else if child_span.is_empty() {
                        format!(" trace={trace_id}")
                    } else {
                        format!(" trace={trace_id} span={child_span}")
                    };
                    let tr_tag = if used_shm { " [shm]" } else { "" };
                    let abuf_tag = if auto_shm_bytes > 0 {
                        format!(" [auto-shm={auto_shm_bytes}B]")
                    } else {
                        String::new()
                    };
                    if ms < 0.1 {
                        eprintln!(
                            "[ipc] {} -> {}#{} ({}){}{}{} in={}B out={}B {:.3}ms",
                            self_name,
                            target,
                            op_id,
                            site,
                            trace_part,
                            tr_tag,
                            abuf_tag,
                            payload.len(),
                            reply.len(),
                            ms
                        );
                    } else {
                        eprintln!(
                            "[ipc] {} -> {}#{} ({}){}{}{} in={}B out={}B {:.2}ms",
                            self_name,
                            target,
                            op_id,
                            site,
                            trace_part,
                            tr_tag,
                            abuf_tag,
                            payload.len(),
                            reply.len(),
                            ms
                        );
                    }
                }
            }
            on_ok(reply);
        }
        Err(msg) => {
            if let Some(t0) = start {
                if do_metrics {
                    let ms = t0.elapsed().as_secs_f64() * 1000.0;
                    emit_rpc_metric(self_name_cached(), target, op_id, "error", ms);
                }
            }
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
    let _ = LAST_AUTO_SHM_BYTES.with(|c| c.replace(0));
    let self_name = std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned());
    let (wire_flags, wire_payload, child_span) = make_outgoing_trace_payload(6, payload);
    let allow_shm = wire_payload.len() <= SHM_MAX_INLINE
        && shm_transport_enabled()
        && target_supports_shm(target);
    let mut last_err = String::from("unknown error");
    for attempt in 0..6 {
        if attempt > 0 {
            let delay = (50 * attempt as u64).min(250);
            thread::sleep(Duration::from_millis(delay));
        }
        let deadline = Instant::now() + call_timeout_dur();
        let mut conn = match borrow_peer_conn(target, deadline, allow_shm) {
            Ok(c) => c,
            Err(BorrowErr::Timeout) => {
                on_err(format!("octopurs RPC timeout calling {target}#{op_id}"));
                return;
            }
            Err(BorrowErr::HandshakeRejected(e)) => {
                on_err(e);
                return;
            }
            Err(BorrowErr::Transient(e)) => {
                last_err = e;
                continue;
            }
        };
        let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
        let wres = match &mut conn {
            #[cfg(unix)]
            PeerConn::Shm(ring) => ring.write_frame(req_id, op_id as u16, wire_flags, 0, &wire_payload),
            PeerConn::Uds(stream) => write_frame(stream, req_id, op_id as u16, wire_flags, 0, &wire_payload),
        };
        if let Err(e) = wres {
            #[cfg(unix)]
            if let PeerConn::Shm(ref ring) = conn {
                ring.mark_closed();
            }
            invalidate_peer_pool(target);
            last_err = e.to_string();
            continue;
        }
        return_peer_conn(target, conn, allow_shm);
        let ms = start.elapsed().as_secs_f64() * 1000.0;
        if metrics_udp_socket().is_some() {
            emit_rpc_metric(&self_name, target, op_id, "ok", ms);
        }
        if std::env::var("OCTO_TRACE").as_deref() == Ok("1") {
            let trace_id = CURRENT_HTTP_CTX.with(|c| c.borrow().traceId.clone());
            let tp = if trace_id.is_empty() && child_span.is_empty() {
                String::new()
            } else if child_span.is_empty() {
                format!(" trace={trace_id}")
            } else {
                format!(" trace={trace_id} span={child_span}")
            };
            eprintln!(
                "[ipc] {} -> {}#{} ({}){} forget in={}B {:.2}ms",
                self_name,
                target,
                op_id,
                site,
                tp,
                payload.len(),
                ms
            );
        }
        on_done();
        return;
    }
    if metrics_udp_socket().is_some() {
        emit_rpc_metric(&self_name, target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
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
    let _ = LAST_AUTO_SHM_BYTES.with(|c| c.replace(0));
    let timeout = call_timeout_dur();
    let refill_at = (stream_window_size() / 2).max(1) as u32;
    let (wire_flags, wire_payload, child_span) = make_outgoing_trace_payload(0, payload);
    let mut last_err = String::from("stream failed");

    for attempt in 0..4 {
        if attempt > 0 {
            thread::sleep(Duration::from_millis(50 * attempt as u64));
        }
        let mut stream = match dial_peer_stream(target, timeout) {
            Ok(s) => s,
            Err(e) => {
                if e.contains("handshake rejected:") {
                    if metrics_udp_socket().is_some() {
                        emit_rpc_metric(self_name_cached(), target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
                    }
                    on_err(e);
                    return;
                }
                last_err = e;
                continue;
            }
        };
        stream.set_timeouts(Some(timeout));
        let req_id = REQ_SEQ.fetch_add(1, Ordering::Relaxed);
        if let Err(e) = write_frame(&mut stream, req_id, op_id as u16, wire_flags, 0, &wire_payload) {
            last_err = e.to_string();
            continue;
        }
        let mut chunks = 0usize;
        let mut total_out = 0usize;
        let mut unacked: u32 = 0;
        let mut retry_attempt = false;
        loop {
            match read_frame(&mut stream) {
                Ok((_rid, _op, flags, status, body)) => {
                    if status != 0 || flags == 3 {
                        if metrics_udp_socket().is_some() {
                            emit_rpc_metric(self_name_cached(), target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
                        }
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
                        let ms = start.elapsed().as_secs_f64() * 1000.0;
                        if metrics_udp_socket().is_some() {
                            emit_rpc_metric(self_name_cached(), target, op_id, "ok", ms);
                        }
                        if std::env::var("OCTO_TRACE").as_deref() == Ok("1") {
                            let self_name =
                                std::env::var("OCTO_SELF").unwrap_or_else(|_| "rust".to_owned());
                            let trace_id = CURRENT_HTTP_CTX.with(|c| c.borrow().traceId.clone());
                            let tp = if trace_id.is_empty() && child_span.is_empty() {
                                String::new()
                            } else if child_span.is_empty() {
                                format!(" trace={trace_id}")
                            } else {
                                format!(" trace={trace_id} span={child_span}")
                            };
                            eprintln!(
                                "[ipc] {} -> {}#{} ({}){} stream chunks={} in={}B out={}B {:.2}ms",
                                self_name,
                                target,
                                op_id,
                                site,
                                tp,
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
                        if metrics_udp_socket().is_some() {
                            emit_rpc_metric(self_name_cached(), target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
                        }
                        on_err(e.to_string());
                        return;
                    }
                    if chunks == 0 && attempt < 3 {
                        last_err = e.to_string();
                        retry_attempt = true;
                        break;
                    }
                    if metrics_udp_socket().is_some() {
                        emit_rpc_metric(self_name_cached(), target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
                    }
                    on_err(e.to_string());
                    return;
                }
            }
        }
        if !retry_attempt {
            return;
        }
    }
    if metrics_udp_socket().is_some() {
        emit_rpc_metric(self_name_cached(), target, op_id, "error", start.elapsed().as_secs_f64() * 1000.0);
    }
    on_err(last_err);
}

struct IncomingReq {
    op_id: u16,
    payload: Vec<u8>,
    sink: ReplySink,
    ctrl: Arc<ReqCtrl>,
    trace_ctx: Option<HttpContextRaw>,
}

enum ServerMsg {
    Req(IncomingReq),
    Shutdown,
}

#[cfg(unix)]
fn serve_shm_conn(
    ring: Arc<ShmRing>,
    req_tx_conn: mpsc::Sender<ServerMsg>,
    active_ctrls: Arc<Mutex<HashMap<u32, Arc<ReqCtrl>>>>,
) {
    loop {
        let Ok((req_id, op_id, raw_flags, _status, raw_payload)) = ring.read_frame_timeout(None) else {
            break;
        };
        let (flags, payload, trace_ctx) = unpack_incoming_trace_payload(raw_flags, raw_payload);
        if flags == FLAG_SHM_NEGOTIATE {
            let _ = ring.write_frame(0, 0, FLAG_SHM_NEGOTIATE, 1, b"uds-only");
            continue;
        }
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
                let credit =
                    u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]) as i64;
                if let Ok(map) = active_ctrls.lock() {
                    if let Some(ctrl) = map.get(&req_id) {
                        ctrl.add_credits(credit);
                    }
                }
            }
            continue;
        }
        if flags == 6 {
            let ctrl = ReqCtrl::new();
            if req_tx_conn
                .send(ServerMsg::Req(IncomingReq {
                    op_id,
                    payload,
                    sink: ReplySink::Noop,
                    ctrl,
                    trace_ctx,
                }))
                .is_err()
            {
                break;
            }
            continue;
        }
        let ctrl = ReqCtrl::new();
        if let Ok(mut map) = active_ctrls.lock() {
            map.insert(req_id, Arc::clone(&ctrl));
        }
        let sink = ReplySink::DirectShm {
            req_id,
            op_id,
            ring: Arc::clone(&ring),
            active_ctrls: Arc::clone(&active_ctrls),
        };
        if req_tx_conn
            .send(ServerMsg::Req(IncomingReq {
                op_id,
                payload,
                sink,
                ctrl,
                trace_ctx,
            }))
            .is_err()
        {
            break;
        }
    }
    ring.mark_closed();
    if let Ok(map) = active_ctrls.lock() {
        for ctrl in map.values() {
            ctrl.cancel();
        }
    }
}

fn spawn_conn_handler(mut stream: OctoStream, req_tx_conn: mpsc::Sender<ServerMsg>) {
    thread::spawn(move || {
        if server_handshake(&mut stream).is_err() {
            return;
        }
        let mut write_tx_opt: Option<mpsc::Sender<(u32, u16, u8, u8, Vec<u8>)>> = None;
        let active_ctrls: Arc<Mutex<HashMap<u32, Arc<ReqCtrl>>>> =
            Arc::new(Mutex::new(HashMap::new()));

        loop {
            let Ok((req_id, op_id, raw_flags, _status, raw_payload)) = read_frame(&mut stream) else {
                break;
            };
            if raw_flags == FLAG_SHM_NEGOTIATE {
                if let Some(ref tx) = write_tx_opt {
                    let _ = tx.send((0, 0, FLAG_SHM_NEGOTIATE, 1, b"uds-only".to_vec()));
                    continue;
                }
                #[cfg(unix)]
                {
                    let path = String::from_utf8_lossy(&raw_payload).into_owned();
                    if let Some(ring) = accept_server_shm(&stream, &path) {
                        if write_frame(&mut stream, 0, 0, FLAG_SHM_NEGOTIATE, 0, &[]).is_err() {
                            ring.mark_closed();
                            return;
                        }
                        // Keep `stream` open until serve_shm_conn finishes (wake_sock holds dup fd)
                        serve_shm_conn(ring, req_tx_conn, active_ctrls);
                        return;
                    }
                }
                let _ = write_frame(&mut stream, 0, 0, FLAG_SHM_NEGOTIATE, 1, b"uds-only");
                continue;
            }
            let (flags, payload, trace_ctx) = unpack_incoming_trace_payload(raw_flags, raw_payload);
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
                    let credit =
                        u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]) as i64;
                    if let Ok(map) = active_ctrls.lock() {
                        if let Some(ctrl) = map.get(&req_id) {
                            ctrl.add_credits(credit);
                        }
                    }
                }
                continue;
            }
            if flags == 6 {
                let ctrl = ReqCtrl::new();
                if req_tx_conn
                    .send(ServerMsg::Req(IncomingReq {
                        op_id,
                        payload,
                        sink: ReplySink::Noop,
                        ctrl,
                        trace_ctx,
                    }))
                    .is_err()
                {
                    break;
                }
                continue;
            }
            let write_tx = match write_tx_opt {
                Some(ref tx) => tx.clone(),
                None => {
                    let Ok(mut writer) = stream.try_clone() else {
                        break;
                    };
                    let (wtx, wrx) = mpsc::channel::<(u32, u16, u8, u8, Vec<u8>)>();
                    thread::spawn(move || {
                        let mut broken = false;
                        for (rid, oid, fl, status, body) in wrx {
                            if broken || write_frame(&mut writer, rid, oid, fl, status, &body).is_err() {
                                broken = true;
                                cleanup_auto_shm_in_payload(&body);
                            }
                        }
                    });
                    write_tx_opt = Some(wtx.clone());
                    wtx
                }
            };
            let ctrl = ReqCtrl::new();
            if let Ok(mut map) = active_ctrls.lock() {
                map.insert(req_id, Arc::clone(&ctrl));
            }
            let sink = ReplySink::DirectUds {
                req_id,
                op_id,
                write_tx,
                active_ctrls: Arc::clone(&active_ctrls),
            };
            if req_tx_conn
                .send(ServerMsg::Req(IncomingReq {
                    op_id,
                    payload,
                    sink,
                    ctrl,
                    trace_ctx,
                }))
                .is_err()
            {
                break;
            }
        }

        if let Ok(map) = active_ctrls.lock() {
            for ctrl in map.values() {
                ctrl.cancel();
            }
        };
    });
}

fn extract_panic_message(payload_err: Box<dyn std::any::Any + Send>) -> String {
    if let Some(e) = payload_err.downcast_ref::<Arc<::purust_core::PurustExceptionError>>() {
        e.to_string()
    } else if let Some(e) = payload_err.downcast_ref::<::purust_core::PurustExceptionError>() {
        e.to_string()
    } else if let Some(s) = payload_err.downcast_ref::<&str>() {
        (*s).to_owned()
    } else if let Some(s) = payload_err.downcast_ref::<String>() {
        s.clone()
    } else {
        "rust worker handler panicked".to_owned()
    }
}

pub fn serveUdsImpl(handler: impl Fn(i64, Vec<u8>, Responder)) -> Result<(), String> {
    let endpoint = parse_octo_addr("OCTO_LISTEN", "OCTO_LISTEN_SOCK")?;
    let _ = ensure_default_auto_shm();
    DEFAULT_AUTO_SHM.store(
        matches!(endpoint, OctoAddr::Unix(_)) && auto_shm_threshold() > 0 && auto_shm_run_dir_set(),
        Ordering::SeqCst,
    );
    let (req_tx, req_rx) = mpsc::channel::<ServerMsg>();
    let unix_cleanup = match &endpoint {
        OctoAddr::Unix(p) => Some(p.clone()),
        OctoAddr::Tcp(_) => None,
    };

    {
        let sig_tx = req_tx.clone();
        let sig_cleanup = unix_cleanup.clone();
        install_shutdown_signal_watcher(move || {
            let _ = sig_tx.send(ServerMsg::Shutdown);
            // Safety net if a handler is blocked during shutdown: clean socket and exit.
            thread::sleep(Duration::from_millis(250));
            if let Some(ref p) = sig_cleanup {
                let _ = std::fs::remove_file(p);
            }
            std::process::exit(0);
        });
    }

    match endpoint {
        #[cfg(unix)]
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
        #[cfg(not(unix))]
        OctoAddr::Unix(sock_path) => {
            return Err(format!(
                "unix socket '{sock_path}' is not supported on this platform; use tcp:// or --lib in-process dispatch"
            ));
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

    loop {
        let msg = match req_rx.try_recv() {
            Ok(r) => r,
            Err(mpsc::TryRecvError::Disconnected) => break,
            Err(mpsc::TryRecvError::Empty) => {
                let spin_start = Instant::now();
                let mut got = None;
                let mut disconnected = false;
                let mut iter = 0u32;
                loop {
                    match req_rx.try_recv() {
                        Ok(r) => {
                            got = Some(r);
                            break;
                        }
                        Err(mpsc::TryRecvError::Disconnected) => {
                            disconnected = true;
                            break;
                        }
                        Err(mpsc::TryRecvError::Empty) => {
                            iter = iter.wrapping_add(1);
                            if (iter & 63) == 0
                                && spin_start.elapsed() >= Duration::from_micros(SHM_SPIN_US)
                            {
                                break;
                            }
                            std::hint::spin_loop();
                        }
                    }
                }
                if disconnected {
                    break;
                }
                match got {
                    Some(r) => r,
                    None => match req_rx.recv() {
                        Ok(r) => r,
                        Err(_) => break,
                    },
                }
            }
        };
        let req = match msg {
            ServerMsg::Shutdown => break,
            ServerMsg::Req(r) => r,
        };
        CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&req.ctrl)));
        if let Some(tctx) = req.trace_ctx {
            CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = tctx);
        }
        let responder = Responder::from_sink(req.sink, Arc::clone(&req.ctrl));
        let fallback_resp = responder.clone();
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            handler(req.op_id as i64, req.payload, responder);
        }));
        if let Err(payload_err) = res {
            let msg = extract_panic_message(payload_err);
            replyErr(&fallback_resp, &msg);
        }
        CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
        CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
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
    let _ = ensure_default_auto_shm();
    DEFAULT_AUTO_SHM.store(false, Ordering::SeqCst);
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
                let mut raw_traceparent = String::new();
                let mut tracestate = String::new();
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
                            "traceparent" => raw_traceparent = vt.to_owned(),
                            "tracestate" => tracestate = vt.to_owned(),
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
                if raw_traceparent.is_empty() {
                    raw_traceparent = query_param("traceparent");
                }
                if tracestate.is_empty() {
                    tracestate = query_param("tracestate");
                }
                if client_id.is_empty() {
                    client_id = query_param("clientId");
                }
                let (w3c_tid, traceparent) = match parse_w3c_traceparent(&raw_traceparent) {
                    Some((tid, _old_span, fl)) => {
                        let tp = format!("00-{tid}-{}-{fl}", random_hex16());
                        (tid, tp)
                    }
                    None => {
                        let tid = random_hex32();
                        let tp = format!("00-{tid}-{}-01", random_hex16());
                        (tid, tp)
                    }
                };
                if trace_id.is_empty() {
                    trace_id = w3c_tid;
                }

                let cors_hdrs = if is_allowed_cors_origin(&origin) {
                    format!(
                        "Access-Control-Allow-Origin: {origin}\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Authorization, Content-Type, X-Octo-Schema-Hash, X-Octo-Trace-Id, X-Octo-Client-Id, traceparent, tracestate\r\nAccess-Control-Expose-Headers: X-Octo-Trace-Id, traceparent\r\nAccess-Control-Allow-Credentials: true\r\nVary: Origin\r\n"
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
                    let extra = format!("{cors_hdrs}X-Octo-Trace-Id: {trace_id}\r\ntraceparent: {traceparent}\r\n");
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
                        traceparent,
                        tracestate,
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
                    let extra = format!("{cors_hdrs}X-Octo-Trace-Id: {trace_id}\r\ntraceparent: {traceparent}\r\n");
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
                        traceparent,
                        tracestate,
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
        CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
        CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = req.ctx);
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&ctrl)));
        let responder = Responder::from_sink(ReplySink::Channel(req.reply_tx), Arc::clone(&ctrl));
        let fallback_resp = responder.clone();
        let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            handler(req.op_id, req.payload, responder);
        }));
        if let Err(payload_err) = res {
            let msg = extract_panic_message(payload_err);
            replyErr(&fallback_resp, &format!("invalid binary payload: {msg}"));
        }
        CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
        CURRENT_HTTP_CTX.with(|c| *c.borrow_mut() = HttpContextRaw::default());
        CURRENT_TIMEOUT_MS.with(|c| *c.borrow_mut() = 0);
    }
    Ok(())
}

// --- In-process embeddable library dispatch (`octopurs build --lib`, 100% OS-portable) ---

pub fn dispatchEmbeddedImpl(
    handler: impl Fn(i64, Vec<u8>, Responder),
    op_id: i64,
    payload: &[u8],
) -> Result<Vec<u8>, String> {
    let _ = ensure_default_auto_shm();
    DEFAULT_AUTO_SHM.store(false, Ordering::SeqCst);
    let ctrl = ReqCtrl::new();
    let (tx, rx) = mpsc::channel::<StreamEvent>();
    let responder = Responder::from_sink(ReplySink::Channel(tx), Arc::clone(&ctrl));
    CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&ctrl)));
    let run_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        handler(op_id, payload.to_vec(), responder);
    }));
    CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
    if let Err(p) = run_res {
        let msg = if let Some(s) = p.downcast_ref::<String>() {
            s.clone()
        } else if let Some(s) = p.downcast_ref::<&str>() {
            (*s).to_owned()
        } else {
            "octopurs embedded handler panicked".to_owned()
        };
        return Err(msg);
    }
    match rx.recv() {
        Ok(StreamEvent::UnaryOk(bytes)) => Ok(bytes),
        Ok(StreamEvent::Err(msg)) => Err(msg),
        Ok(StreamEvent::Chunk(_)) | Ok(StreamEvent::End) => Err(
            "streaming endpoint called via unary octo_dispatch; use octo_dispatch_stream"
                .to_owned(),
        ),
        Err(_) => Err("octopurs handler dropped responder without replying".to_owned()),
    }
}

pub fn dispatchEmbeddedStreamImpl(
    handler: impl Fn(i64, Vec<u8>, Responder),
    op_id: i64,
    payload: &[u8],
    on_chunk: impl Fn(Vec<u8>),
) -> Result<(), String> {
    let _ = ensure_default_auto_shm();
    DEFAULT_AUTO_SHM.store(false, Ordering::SeqCst);
    let ctrl = ReqCtrl::new();
    // In-process streams have no network backpressure peer; allow arbitrary synchronous bursts.
    ctrl.add_credits(i64::MAX / 4);
    let (tx, rx) = mpsc::channel::<StreamEvent>();
    let responder = Responder::from_sink(ReplySink::Channel(tx), Arc::clone(&ctrl));
    CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = Some(Arc::clone(&ctrl)));
    let run_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        handler(op_id, payload.to_vec(), responder);
    }));
    CURRENT_CANCEL_CTRL.with(|c| *c.borrow_mut() = None);
    if let Err(p) = run_res {
        let msg = if let Some(s) = p.downcast_ref::<String>() {
            s.clone()
        } else if let Some(s) = p.downcast_ref::<&str>() {
            (*s).to_owned()
        } else {
            "octopurs embedded stream handler panicked".to_owned()
        };
        return Err(msg);
    }
    loop {
        match rx.recv() {
            Ok(StreamEvent::Chunk(bytes)) => on_chunk(bytes),
            Ok(StreamEvent::End) => return Ok(()),
            Ok(StreamEvent::UnaryOk(bytes)) => {
                on_chunk(bytes);
                return Ok(());
            }
            Ok(StreamEvent::Err(msg)) => return Err(msg),
            Err(_) => return Err("octopurs stream handler dropped responder".to_owned()),
        }
    }
}
