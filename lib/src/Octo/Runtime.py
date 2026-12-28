# pypurs: raw
import mmap
import os
import resource
import secrets
import signal
import socket
import struct
import sys
import threading
import time

_FRAME_HDR = struct.Struct("<IIHBB")
_I32_LE = struct.Struct("<i")
_U32_LE = struct.Struct("<I")
_U16_LE = struct.Struct("<H")
_F64_LE = struct.Struct("<d")

_TLS = threading.local()
_SEQ_LOCK = threading.Lock()
_SEQ = 0
_HOOKS_LOCK = threading.Lock()
_SHUTDOWN_HOOKS: list = []

_POOL_LOCK = threading.Lock()
_PEER_POOL: dict[str, list[socket.socket]] = {}

_METRICS_LOCK = threading.Lock()
_METRICS_INIT = False
_METRICS_SOCK: socket.socket | None = None
_METRICS_ADDR: tuple[str, int] | None = None

_AUTO_SHM_FLAG_BIT = 0x80000000
_AUTO_SHM_INIT = False
_AUTO_SHM_THRESHOLD = 65536
_AUTO_SHM_RUN_DIR_SET = False
_DEFAULT_AUTO_SHM = False
_TARGET_UNIX_CACHE: dict[str, bool] = {}


def _init_auto_shm_cfg() -> None:
    global _AUTO_SHM_INIT, _AUTO_SHM_THRESHOLD, _AUTO_SHM_RUN_DIR_SET, _DEFAULT_AUTO_SHM
    if _AUTO_SHM_INIT:
        return
    raw = os.environ.get("OCTO_SHM_AUTO_BYTES", "").strip()
    if raw:
        try:
            v = int(raw)
            _AUTO_SHM_THRESHOLD = v if v > 0 else 0
        except ValueError:
            _AUTO_SHM_THRESHOLD = 65536
    else:
        _AUTO_SHM_THRESHOLD = 65536
    _AUTO_SHM_RUN_DIR_SET = bool(os.environ.get("OCTO_RUN_DIR", ""))
    _DEFAULT_AUTO_SHM = _AUTO_SHM_THRESHOLD > 0 and _AUTO_SHM_RUN_DIR_SET
    _AUTO_SHM_INIT = True


def _target_is_local_unix(target: str) -> bool:
    if not target:
        return False
    cached = _TARGET_UNIX_CACHE.get(target)
    if cached is not None:
        return cached
    upper = target.upper()
    ep = _parse_octo_addr(f"OCTO_ADDR_{upper}", f"OCTO_SOCK_{upper}")
    ok = ep is not None and ep[0] == "unix"
    _TARGET_UNIX_CACHE[target] = ok
    return ok


def _is_auto_shm_allowed() -> bool:
    _init_auto_shm_cfg()
    if _AUTO_SHM_THRESHOLD <= 0 or not _AUTO_SHM_RUN_DIR_SET:
        return False
    ov = getattr(_TLS, "auto_shm", None)
    return _DEFAULT_AUTO_SHM if ov is None else bool(ov)


def pushAutoShmForTarget(target):
    def _eff():
        _init_auto_shm_cfg()
        if _AUTO_SHM_THRESHOLD <= 0 or not _AUTO_SHM_RUN_DIR_SET:
            return False
        prev_ov = getattr(_TLS, "auto_shm", None)
        prev = _DEFAULT_AUTO_SHM if prev_ov is None else bool(prev_ov)
        want = _target_is_local_unix(target)
        _TLS.auto_shm = None if want == _DEFAULT_AUTO_SHM else want
        return prev

    return _eff


def popAutoShm(prev):
    def _eff():
        _init_auto_shm_cfg()
        if _AUTO_SHM_THRESHOLD <= 0 or not _AUTO_SHM_RUN_DIR_SET:
            return None
        _TLS.auto_shm = None if bool(prev) == _DEFAULT_AUTO_SHM else bool(prev)
        return None

    return _eff


def _is_valid_auto_shm_path(p: str) -> bool:
    if not p or ".." in p:
        return False
    clean_p = os.path.normpath(p)
    clean_dir = os.path.normpath(_octo_shm_dir())
    if os.path.dirname(clean_p) != clean_dir:
        return False
    base = os.path.basename(clean_p)
    return base.startswith("octo-abuf-") and base.endswith(".shm")


def _write_auto_shm_file(raw) -> str | None:
    n = len(raw)
    seq = _next_seq()
    path = os.path.join(_octo_shm_dir(), f"octo-abuf-py-{os.getpid()}-{seq}.shm")
    fd = -1
    try:
        fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
        if n > 0:
            mv = memoryview(raw)
            try:
                written = 0
                while written < n:
                    w = os.write(fd, mv[written:])
                    if w <= 0:
                        raise OSError("short auto-SHM write")
                    written += w
            finally:
                mv.release()
        return path
    except OSError:
        try:
            os.unlink(path)
        except OSError:
            pass
        return None
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _read_and_unlink_auto_shm_file(path: str, byte_len: int) -> bytes:
    if not _is_valid_auto_shm_path(path):
        raise RuntimeError(f"octopurs wire invalid auto-SHM path: {path!r}")
    try:
        if byte_len == 0:
            return b""
        with open(path, "rb") as f:
            if sys.platform == "darwin":
                data = f.read(byte_len)
            else:
                try:
                    with mmap.mmap(f.fileno(), byte_len, access=mmap.ACCESS_READ) as mm:
                        mv = memoryview(mm)
                        try:
                            data = bytes(mv[:byte_len])
                        finally:
                            mv.release()
                except Exception:
                    data = f.read(byte_len)
        if len(data) != byte_len:
            raise RuntimeError(
                f"octopurs auto-SHM size mismatch {path}: got {len(data)} want {byte_len}"
            )
        return data
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


def _next_seq() -> int:
    global _SEQ
    with _SEQ_LOCK:
        _SEQ += 1
        return _SEQ


def _to_bytes(b) -> bytes:
    if isinstance(b, bytes):
        return b
    if isinstance(b, (bytearray, memoryview)):
        return bytes(b)
    if isinstance(b, str):
        return b.encode("utf-8")
    return bytes(b)


def _i32(v: int) -> int:
    return ((int(v) + 0x80000000) & 0xFFFFFFFF) - 0x80000000


# -------------------------------------------------------------------
# Binary Writer / Reader
# -------------------------------------------------------------------


class _OctoWriter:
    __slots__ = ("buf",)

    def __init__(self) -> None:
        self.buf = bytearray()


class _OctoReader:
    __slots__ = ("buf", "pos", "depth")

    def __init__(self, data: bytes) -> None:
        self.buf = data
        self.pos = 0
        self.depth = 0

    def take(self, n: int) -> bytes:
        if n < 0 or self.pos + n > len(self.buf):
            raise RuntimeError(
                f"octopurs wire EOF: need {n} bytes at {self.pos}/{len(self.buf)}"
            )
        start = self.pos
        self.pos = start + n
        return self.buf[start : self.pos]


def newWriter():
    return _OctoWriter()


def finishWriter(w):
    def _eff():
        return bytes(w.buf)

    return _eff


def writeU8(w):
    def _g(v):
        def _eff():
            w.buf.append(int(v) & 0xFF)
            return None

        return _eff

    return _g


def writeI32(w):
    def _g(v):
        def _eff():
            w.buf.extend(_I32_LE.pack(_i32(v)))
            return None

        return _eff

    return _g


def writeF64(w):
    def _g(v):
        def _eff():
            w.buf.extend(_F64_LE.pack(float(v)))
            return None

        return _eff

    return _g


def writeBool(w):
    def _g(v):
        def _eff():
            w.buf.append(1 if v else 0)
            return None

        return _eff

    return _g


def writeString(w):
    def _g(s):
        def _eff():
            raw = s.encode("utf-8") if isinstance(s, str) else _to_bytes(s)
            w.buf.extend(_I32_LE.pack(_i32(len(raw))))
            w.buf.extend(raw)
            return None

        return _eff

    return _g


def writeBytes(w):
    def _g(b):
        def _eff():
            raw = b if isinstance(b, (bytes, bytearray, memoryview)) else _to_bytes(b)
            n = len(raw)
            _init_auto_shm_cfg()
            if _AUTO_SHM_THRESHOLD > 0 and n >= _AUTO_SHM_THRESHOLD and _is_auto_shm_allowed():
                p = _write_auto_shm_file(raw)
                if p is not None:
                    pb = p.encode("utf-8")
                    if 0 < len(pb) <= 4096:
                        w.buf.extend(_U32_LE.pack(_AUTO_SHM_FLAG_BIT | len(pb)))
                        w.buf.extend(pb)
                        w.buf.extend(_U32_LE.pack(n))
                        if os.environ.get("OCTO_TRACE") == "1":
                            _TLS.last_auto_shm_bytes = getattr(_TLS, "last_auto_shm_bytes", 0) + n
                        return None
            w.buf.extend(_I32_LE.pack(_i32(n)))
            w.buf.extend(raw)
            return None

        return _eff

    return _g


def writeArrayBufferRaw(w):
    return writeBytes(w)


def newReader(b):
    def _eff():
        return _OctoReader(_to_bytes(b))

    return _eff


def readerEnterDepth(r):
    def _eff():
        r.depth += 1
        if r.depth > 64:
            raise RuntimeError("octopurs wire max recursion depth exceeded (64)")
        return None

    return _eff


def readerLeaveDepth(r):
    def _eff():
        if r.depth > 0:
            r.depth -= 1
        return None

    return _eff


def readU8(r):
    def _eff():
        return r.take(1)[0]

    return _eff


def readI32(r):
    def _eff():
        return _I32_LE.unpack(r.take(4))[0]

    return _eff


def readF64(r):
    def _eff():
        return _F64_LE.unpack(r.take(8))[0]

    return _eff


def readBool(r):
    def _eff():
        return r.take(1)[0] != 0

    return _eff


def readString(r):
    def _eff():
        n = _I32_LE.unpack(r.take(4))[0]
        if n < 0:
            raise RuntimeError(f"octopurs negative string length: {n}")
        return r.take(n).decode("utf-8")

    return _eff


def readBytes(r):
    def _eff():
        hdr = _U32_LE.unpack(r.take(4))[0]
        if (hdr & _AUTO_SHM_FLAG_BIT) != 0:
            plen = hdr & 0x7FFFFFFF
            if plen <= 0 or plen > 4096:
                raise RuntimeError(f"octopurs invalid auto-SHM path length: {plen}")
            path = r.take(plen).decode("utf-8")
            blen = _U32_LE.unpack(r.take(4))[0]
            return _read_and_unlink_auto_shm_file(path, blen)
        n = _i32(hdr)
        if n < 0:
            raise RuntimeError(f"octopurs negative bytes length: {n}")
        return r.take(n)

    return _eff


def readArrayBufferRaw(r):
    return readBytes(r)


# -------------------------------------------------------------------
# Bytes helpers (Octo.Bytes = Uint8Array = native Python bytes)
# -------------------------------------------------------------------


def bytesFromUtf8(s):
    return s.encode("utf-8") if isinstance(s, str) else _to_bytes(s)


def bytesToUtf8(b):
    return _to_bytes(b).decode("utf-8", errors="replace")


def bytesFromHex(s):
    clean = (s if isinstance(s, str) else _to_bytes(s).decode("ascii")).strip()
    if len(clean) & 1:
        clean = clean[:-1]
    return bytes.fromhex(clean) if clean else b""


def bytesToHex(b):
    return _to_bytes(b).hex()


def bytesLength(b):
    return len(_to_bytes(b))


def bytesConcat(a):
    def _g(b):
        return _to_bytes(a) + _to_bytes(b)

    return _g


# -------------------------------------------------------------------
# Octo.Shm file-backed mmap shared buffers
# -------------------------------------------------------------------


def _octo_shm_dir() -> str:
    d = os.environ.get("OCTO_RUN_DIR") or "/tmp/octopurs"
    os.makedirs(d, exist_ok=True)
    return d


def shmWriteImpl(b):
    def _eff():
        raw = _to_bytes(b)
        seq = _next_seq()
        path = os.path.join(_octo_shm_dir(), f"shm-py-{os.getpid()}-{seq}.bin")
        with open(path, "wb") as f:
            f.write(raw)
        return {"path": path, "byteLen": len(raw)}

    return _eff


def shmReadImpl(ref):
    def _eff():
        blen = ref["byteLen"]
        if blen <= 0:
            return b""
        path = ref["path"]
        with open(path, "rb") as f:
            try:
                with mmap.mmap(f.fileno(), blen, access=mmap.ACCESS_READ) as mm:
                    return bytes(mm[:blen])
            except Exception:
                return f.read(blen)

    return _eff


def shmUnlinkImpl(ref):
    def _eff():
        p = ref.get("path", "")
        if p:
            try:
                os.unlink(p)
            except OSError:
                pass
        return None

    return _eff


# -------------------------------------------------------------------
# HttpContext, Push Relay, Shutdown Hooks, Concurrency & Timeouts
# -------------------------------------------------------------------


_FLAG_TRACE_CTX = 0x40


def _is_lower_hex(s: str) -> bool:
    return all(c in "0123456789abcdef" for c in s)


def _parse_w3c_traceparent(raw: str):
    if not raw:
        return None
    parts = raw.strip().lower().split("-")
    if len(parts) != 4:
        return None
    ver, tid, pid, fl = parts
    if len(ver) != 2 or ver == "ff" or not _is_lower_hex(ver):
        return None
    if len(tid) != 32 or not _is_lower_hex(tid) or tid == "0" * 32:
        return None
    if len(pid) != 16 or not _is_lower_hex(pid) or pid == "0" * 16:
        return None
    if len(fl) != 2 or not _is_lower_hex(fl):
        return None
    return (ver, tid, pid, fl)


def _random_hex_bytes(n: int) -> str:
    b = bytearray(secrets.token_bytes(n))
    if all(x == 0 for x in b) and n > 0:
        b[-1] = 1
    return b.hex()


def _make_outgoing_trace_payload(base_flags: int, pl: bytes) -> tuple[int, bytes, str]:
    ctx = getattr(_TLS, "http_ctx", None)
    tp = (ctx.get("traceparent", "") if ctx else "") or os.environ.get("OCTO_TRACEPARENT", "").strip()
    ts = (ctx.get("tracestate", "") if ctx else "") or (os.environ.get("OCTO_TRACESTATE", "").strip() if tp else "")
    parsed = _parse_w3c_traceparent(tp)
    if parsed is None:
        return (base_flags, pl, "")
    _ver, tid, _old_pid, fl = parsed
    child_span = _random_hex_bytes(8)
    child_tp = f"00-{tid}-{child_span}-{fl}".encode("utf-8")
    ts_b = ts.encode("utf-8")[:4096]
    wrapped = _U16_LE.pack(len(child_tp)) + child_tp + _U16_LE.pack(len(ts_b)) + ts_b + pl
    return (base_flags | _FLAG_TRACE_CTX, wrapped, child_span)


def _unpack_incoming_trace_payload(flags: int, payload: bytes):
    if (flags & _FLAG_TRACE_CTX) == 0:
        return (flags, payload, None)
    base_flags = flags & (~_FLAG_TRACE_CTX)
    if len(payload) < 4:
        return (base_flags, payload, None)
    tp_len = _U16_LE.unpack_from(payload, 0)[0]
    if 2 + tp_len + 2 > len(payload):
        return (base_flags, payload, None)
    tp = payload[2 : 2 + tp_len].decode("utf-8", errors="replace")
    off = 2 + tp_len
    ts_len = _U16_LE.unpack_from(payload, off)[0]
    if off + 2 + ts_len > len(payload):
        return (base_flags, payload, None)
    ts = payload[off + 2 : off + 2 + ts_len].decode("utf-8", errors="replace")
    body = payload[off + 2 + ts_len :]
    parsed = _parse_w3c_traceparent(tp)
    tid = parsed[1] if parsed is not None else ""
    ctx = {
        "method": "",
        "path": "",
        "authBearer": "",
        "sessionCookie": "",
        "userAgent": "",
        "remoteAddr": "",
        "traceId": tid,
        "traceparent": tp,
        "tracestate": ts,
        "clientId": "",
    }
    return (base_flags, body, ctx)


def getHttpContextImpl():
    ctx = getattr(_TLS, "http_ctx", None)
    if ctx is not None:
        return ctx
    return {
        "method": "",
        "path": "",
        "authBearer": "",
        "sessionCookie": "",
        "userAgent": "",
        "remoteAddr": "",
        "traceId": "",
        "traceparent": "",
        "tracestate": "",
        "clientId": "",
    }


def setBrowserAuthTokenImpl(_tok):
    def _eff():
        return None

    return _eff


def bindClientUserImpl(_uid):
    def _eff():
        return None

    return _eff


def joinClientTopicImpl(_topic):
    def _eff():
        return None

    return _eff


def leaveClientTopicImpl(_topic):
    def _eff():
        return None

    return _eff


def registerBrowserPushImpl(_push_id):
    def _g(_handler):
        def _eff():
            return None

        return _eff

    return _g


def subscribeChannelImpl(_chan):
    def _g(_handler):
        def _eff():
            return 0

        return _eff

    return _g


def unsubscribeChannelImpl(_sub_id):
    def _eff():
        return None

    return _eff


def browserPushImpl(aud_kind):
    def _g1(aud_key):
        def _g2(frame_kind):
            def _g3(route_key):
                def _g4(payload):
                    def _eff():
                        ep = _parse_octo_addr("OCTO_PUSH_ADDR", "")
                        if ep is None:
                            return None
                        sock = None
                        try:
                            sock = _connect_addr(ep, 5.0)
                            ak = aud_key.encode("utf-8")
                            rk = route_key.encode("utf-8")
                            pl = _to_bytes(payload)
                            pkt = (
                                bytes([int(aud_kind) & 0xFF])
                                + _U16_LE.pack(len(ak))
                                + ak
                                + bytes([int(frame_kind) & 0xFF])
                                + _U16_LE.pack(len(rk))
                                + rk
                                + _U32_LE.pack(len(pl))
                                + pl
                            )
                            sock.sendall(pkt)
                        except OSError:
                            pass
                        finally:
                            if sock is not None:
                                try:
                                    sock.close()
                                except OSError:
                                    pass
                        return None

                    return _eff

                return _g4

            return _g3

        return _g2

    return _g1


def registerShutdownHook(hook):
    def _eff():
        with _HOOKS_LOCK:
            _SHUTDOWN_HOOKS.append(hook)
        return None

    return _eff


def _run_shutdown_hooks() -> None:
    with _HOOKS_LOCK:
        hooks = list(_SHUTDOWN_HOOKS)
        _SHUTDOWN_HOOKS.clear()
    for h in reversed(hooks):
        try:
            h()
        except Exception:
            pass


class _ParLatch:
    __slots__ = ("lock", "rem")

    def __init__(self, n: int) -> None:
        self.lock = threading.Lock()
        self.rem = int(n)


def newParLatch(n):
    def _eff():
        return _ParLatch(n)

    return _eff


def countDownParLatch(latch):
    def _eff():
        with latch.lock:
            latch.rem -= 1
            return latch.rem == 0

    return _eff


def parRunTwo(a):
    def _g(b):
        def _eff():
            parent_ctx = getattr(_TLS, "http_ctx", None)
            parent_cancel = getattr(_TLS, "cancel_ev", None)
            parent_timeout = getattr(_TLS, "timeout_ms", 0)
            parent_auto_shm = getattr(_TLS, "auto_shm", None)
            errs: list[BaseException] = []

            def _run(fn) -> None:
                _TLS.http_ctx = parent_ctx
                _TLS.cancel_ev = parent_cancel
                _TLS.timeout_ms = parent_timeout
                _TLS.auto_shm = parent_auto_shm
                try:
                    fn()
                except BaseException as exc:
                    errs.append(exc)
                finally:
                    _TLS.http_ctx = None
                    _TLS.cancel_ev = None
                    _TLS.timeout_ms = 0
                    _TLS.auto_shm = None

            t1 = threading.Thread(target=_run, args=(a,))
            t2 = threading.Thread(target=_run, args=(b,))
            t1.start()
            t2.start()
            t1.join()
            t2.join()
            if errs:
                raise errs[0]
            return None

        return _eff

    return _g


def isCancelledImpl():
    ev = getattr(_TLS, "cancel_ev", None)
    return bool(ev is not None and ev.is_set())


def pushTimeoutMs(ms):
    def _eff():
        prev = getattr(_TLS, "timeout_ms", 0)
        _TLS.timeout_ms = int(ms)
        return prev

    return _eff


def popTimeoutMs(prev):
    def _eff():
        _TLS.timeout_ms = int(prev) if int(prev) > 0 else 0
        return None

    return _eff


def getTimeoutMs():
    return int(getattr(_TLS, "timeout_ms", 0))


def runWithTimeoutMs(ms):
    def _g(action):
        def _eff():
            prev = getattr(_TLS, "timeout_ms", 0)
            _TLS.timeout_ms = int(ms) if int(ms) > 0 else 0
            try:
                action()
            finally:
                _TLS.timeout_ms = prev
            return None

        return _eff

    return _g


# -------------------------------------------------------------------
# Wire Protocol (v1), Connection Pool, Metrics & Tracing
# -------------------------------------------------------------------


def _parse_octo_addr(primary_env: str, legacy_env: str):
    raw = os.environ.get(primary_env) or (os.environ.get(legacy_env) if legacy_env else "") or ""
    if not raw:
        return None
    if raw.startswith("tcp://"):
        rest = raw[6:]
        host, _, port_s = rest.rpartition(":")
        if not port_s:
            return None
        return ("tcp", host or "127.0.0.1", int(port_s))
    if raw.startswith("unix://"):
        return ("unix", raw[7:])
    return ("unix", raw)


def _connect_addr(ep, timeout_s: float) -> socket.socket:
    if ep[0] == "unix":
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout_s)
        s.connect(ep[1])
        return s
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    s.settimeout(timeout_s)
    s.connect((ep[1], ep[2]))
    return s


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    if n == 0:
        return b""
    chunks = bytearray()
    rem = n
    while rem > 0:
        part = sock.recv(rem)
        if not part:
            raise EOFError("octopurs socket closed")
        chunks.extend(part)
        rem -= len(part)
    return bytes(chunks)


def _write_frame(
    sock: socket.socket, req_id: int, op_id: int, flags: int, status: int, payload: bytes
) -> None:
    hdr = _FRAME_HDR.pack(len(payload), req_id & 0xFFFFFFFF, op_id & 0xFFFF, flags & 0xFF, status & 0xFF)
    if payload:
        sock.sendall(hdr + payload)
    else:
        sock.sendall(hdr)


def _read_frame(sock: socket.socket) -> tuple[int, int, int, int, bytes]:
    hdr = _recv_exact(sock, 12)
    plen, req_id, op_id, flags, status = _FRAME_HDR.unpack(hdr)
    body = _recv_exact(sock, plen) if plen > 0 else b""
    return (req_id, op_id, flags, status, body)


def _client_handshake(sock: socket.socket) -> None:
    h = os.environ.get("OCTO_SCHEMA_HASH", "").encode("utf-8")
    sock.sendall(b"OCTO\x01" + _U16_LE.pack(len(h)) + h)
    st = _recv_exact(sock, 1)[0]
    if st != 0:
        mlen = _U16_LE.unpack(_recv_exact(sock, 2))[0]
        msg = _recv_exact(sock, mlen).decode("utf-8", errors="replace") if mlen > 0 else ""
        raise RuntimeError(f"octopurs handshake rejected: {msg}")


def _server_handshake(sock: socket.socket) -> bool:
    try:
        hdr = _recv_exact(sock, 7)
    except Exception:
        return False
    hlen = _U16_LE.unpack(hdr[5:7])[0]
    try:
        hbytes = _recv_exact(sock, hlen) if hlen > 0 else b""
    except Exception:
        return False
    if hdr[:4] != b"OCTO" or hdr[4] != 1:
        msg = b"invalid protocol magic or version"
        try:
            sock.sendall(b"\x01" + _U16_LE.pack(len(msg)) + msg)
        except OSError:
            pass
        return False
    expected = os.environ.get("OCTO_SCHEMA_HASH", "")
    got = hbytes.decode("utf-8", errors="replace")
    if expected and got != expected:
        msg = f"schema hash mismatch: got {got} expected {expected}".encode("utf-8")
        try:
            sock.sendall(b"\x01" + _U16_LE.pack(len(msg)) + msg)
        except OSError:
            pass
        return False
    try:
        sock.sendall(b"\x00")
    except OSError:
        return False
    return True


def _call_timeout_s() -> float:
    base_ms = 30000
    env_ms = os.environ.get("OCTO_CALL_TIMEOUT_MS", "")
    if env_ms:
        try:
            v = int(env_ms)
            if v > 0:
                base_ms = v
        except ValueError:
            pass
    scoped = getattr(_TLS, "timeout_ms", 0)
    if scoped > 0 and scoped < base_ms:
        return scoped / 1000.0
    return base_ms / 1000.0


def _stream_window_size() -> int:
    env_w = os.environ.get("OCTO_STREAM_WINDOW", "")
    if env_w:
        try:
            v = int(env_w)
            if v > 0:
                return v
        except ValueError:
            pass
    return 64


def _emit_rpc_metric(self_name: str, target: str, op_id: int, status: str, ms: float) -> None:
    global _METRICS_INIT, _METRICS_SOCK, _METRICS_ADDR
    if not _METRICS_INIT:
        with _METRICS_LOCK:
            if not _METRICS_INIT:
                raw = os.environ.get("OCTO_METRICS_UDP", "").strip()
                if raw and ":" in raw:
                    host, _, port_s = raw.rpartition(":")
                    try:
                        _METRICS_ADDR = (host or "127.0.0.1", int(port_s))
                        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                        s.setblocking(False)
                        _METRICS_SOCK = s
                    except Exception:
                        _METRICS_SOCK = None
                        _METRICS_ADDR = None
                _METRICS_INIT = True
    if _METRICS_SOCK is not None and _METRICS_ADDR is not None:
        try:
            line = f"{self_name} {target} {op_id} {status} {ms:.4f}\n".encode("utf-8")
            _METRICS_SOCK.sendto(line, _METRICS_ADDR)
        except OSError:
            pass


def _invalidate_peer_pool(target: str) -> None:
    with _POOL_LOCK:
        old = _PEER_POOL.pop(target, [])
    for s in old:
        try:
            s.close()
        except OSError:
            pass


def _dial_peer(target: str, timeout_s: float) -> socket.socket:
    upper = target.upper()
    ep = _parse_octo_addr(f"OCTO_ADDR_{upper}", f"OCTO_SOCK_{upper}")
    if ep is None:
        raise RuntimeError(f"missing OCTO_ADDR_{upper}")
    last_err = "unknown error"
    for _ in range(100):
        sock = None
        try:
            sock = _connect_addr(ep, min(timeout_s, 5.0))
            _client_handshake(sock)
            return sock
        except RuntimeError as re_err:
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
            if "handshake rejected:" in str(re_err):
                raise
            last_err = str(re_err)
            time.sleep(0.025)
        except Exception as exc:
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
            last_err = str(exc)
            time.sleep(0.025)
    raise RuntimeError(f"connect ({target}): {last_err}")


def _borrow_peer(target: str, timeout_s: float) -> socket.socket:
    with _POOL_LOCK:
        lst = _PEER_POOL.get(target)
        if lst:
            return lst.pop()
    return _dial_peer(target, timeout_s)


def _return_peer(target: str, sock: socket.socket) -> None:
    with _POOL_LOCK:
        lst = _PEER_POOL.setdefault(target, [])
        if len(lst) < 16:
            lst.append(sock)
            return
    try:
        sock.close()
    except OSError:
        pass


# -------------------------------------------------------------------
# Client RPCs (Unary, Fire-and-Forget, Credited Stream)
# -------------------------------------------------------------------


def callUdsImpl(target):
    def _g1(op_id):
        def _g2(site):
            def _g3(payload):
                def _g4(on_err):
                    def _g5(on_ok):
                        def _eff():
                            t0 = time.perf_counter_ns()
                            ab = getattr(_TLS, "last_auto_shm_bytes", 0)
                            _TLS.last_auto_shm_bytes = 0
                            pl = _to_bytes(payload)
                            wire_flags, wire_pl, child_span = _make_outgoing_trace_payload(0, pl)
                            timeout_s = _call_timeout_s()
                            self_name = os.environ.get("OCTO_SELF") or "python"
                            last_err = "unknown error"
                            for attempt in range(6):
                                if attempt > 0:
                                    time.sleep(min(0.05 * attempt, 0.25))
                                sock = None
                                req_id = 0
                                try:
                                    sock = _borrow_peer(target, timeout_s)
                                    sock.settimeout(timeout_s)
                                    req_id = _next_seq()
                                    _write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
                                    _rid, _oid, _fl, status, body = _read_frame(sock)
                                    _return_peer(target, sock)
                                    ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                                    if status != 0:
                                        _emit_rpc_metric(self_name, target, op_id, "error", ms)
                                        on_err(body.decode("utf-8", errors="replace"))()
                                        return None
                                    _emit_rpc_metric(self_name, target, op_id, "ok", ms)
                                    if os.environ.get("OCTO_TRACE") == "1":
                                        ctx = getattr(_TLS, "http_ctx", None)
                                        tid = ctx.get("traceId", "") if ctx else ""
                                        if tid and child_span:
                                            tp = f" trace={tid} span={child_span}"
                                        elif tid:
                                            tp = f" trace={tid}"
                                        elif child_span:
                                            tp = f" span={child_span}"
                                        else:
                                            tp = ""
                                        ab_tag = f" [auto-shm={ab}B]" if ab > 0 else ""
                                        if ms < 0.1:
                                            print(
                                                f"[ipc] {self_name} -> {target}#{op_id} ({site}){tp}{ab_tag} in={len(pl)}B out={len(body)}B {ms:.3f}ms",
                                                file=sys.stderr,
                                                flush=True,
                                            )
                                        else:
                                            print(
                                                f"[ipc] {self_name} -> {target}#{op_id} ({site}){tp}{ab_tag} in={len(pl)}B out={len(body)}B {ms:.2f}ms",
                                                file=sys.stderr,
                                                flush=True,
                                            )
                                    on_ok(body)()
                                    return None
                                except TimeoutError:
                                    if sock is not None:
                                        if req_id != 0:
                                            try:
                                                _write_frame(sock, req_id, op_id, 4, 0, b"")
                                            except OSError:
                                                pass
                                        try:
                                            sock.close()
                                        except OSError:
                                            pass
                                    ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                                    _emit_rpc_metric(self_name, target, op_id, "error", ms)
                                    on_err(f"octopurs RPC timeout calling {target}#{op_id}")()
                                    return None
                                except Exception as exc:
                                    if sock is not None:
                                        try:
                                            sock.close()
                                        except OSError:
                                            pass
                                    msg = str(exc)
                                    if "handshake rejected:" in msg:
                                        on_err(msg)()
                                        return None
                                    _invalidate_peer_pool(target)
                                    last_err = msg
                            ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                            _emit_rpc_metric(self_name, target, op_id, "error", ms)
                            on_err(last_err)()
                            return None

                        return _eff

                    return _g5

                return _g4

            return _g3

        return _g2

    return _g1


def callForgetUdsImpl(target):
    def _g1(op_id):
        def _g2(site):
            def _g3(payload):
                def _g4(on_err):
                    def _g5(on_done):
                        def _eff():
                            t0 = time.perf_counter_ns()
                            _TLS.last_auto_shm_bytes = 0
                            pl = _to_bytes(payload)
                            wire_flags, wire_pl, child_span = _make_outgoing_trace_payload(6, pl)
                            timeout_s = _call_timeout_s()
                            self_name = os.environ.get("OCTO_SELF") or "python"
                            last_err = "unknown error"
                            for attempt in range(6):
                                if attempt > 0:
                                    time.sleep(min(0.05 * attempt, 0.25))
                                sock = None
                                try:
                                    sock = _borrow_peer(target, timeout_s)
                                    sock.settimeout(timeout_s)
                                    req_id = _next_seq()
                                    _write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
                                    _return_peer(target, sock)
                                    ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                                    _emit_rpc_metric(self_name, target, op_id, "ok", ms)
                                    if os.environ.get("OCTO_TRACE") == "1":
                                        ctx = getattr(_TLS, "http_ctx", None)
                                        tid = ctx.get("traceId", "") if ctx else ""
                                        tp = f" trace={tid} span={child_span}" if (tid and child_span) else (f" trace={tid}" if tid else "")
                                        print(
                                            f"[ipc] {self_name} -> {target}#{op_id} ({site}){tp} forget in={len(pl)}B {ms:.2f}ms",
                                            file=sys.stderr,
                                            flush=True,
                                        )
                                    on_done()
                                    return None
                                except Exception as exc:
                                    if sock is not None:
                                        try:
                                            sock.close()
                                        except OSError:
                                            pass
                                    msg = str(exc)
                                    if "handshake rejected:" in msg:
                                        on_err(msg)()
                                        return None
                                    _invalidate_peer_pool(target)
                                    last_err = msg
                            on_err(last_err)()
                            return None

                        return _eff

                    return _g5

                return _g4

            return _g3

        return _g2

    return _g1


def callStreamUdsImpl(target):
    def _g1(op_id):
        def _g2(site):
            def _g3(payload):
                def _g4(on_chunk):
                    def _g5(on_err):
                        def _g6(on_done):
                            def _eff():
                                t0 = time.perf_counter_ns()
                                _TLS.last_auto_shm_bytes = 0
                                pl = _to_bytes(payload)
                                wire_flags, wire_pl, child_span = _make_outgoing_trace_payload(0, pl)
                                timeout_s = _call_timeout_s()
                                self_name = os.environ.get("OCTO_SELF") or "python"
                                sock = None
                                req_id = _next_seq()
                                try:
                                    sock = _dial_peer(target, timeout_s)
                                    sock.settimeout(timeout_s)
                                    _write_frame(sock, req_id, op_id, wire_flags, 0, wire_pl)
                                    refill_at = max(_stream_window_size() // 2, 1)
                                    unacked = 0
                                    chunks = 0
                                    total_out = 0
                                    while True:
                                        _rid, _oid, flags, status, body = _read_frame(sock)
                                        if status != 0 or flags == 3:
                                            ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                                            _emit_rpc_metric(self_name, target, op_id, "error", ms)
                                            on_err(body.decode("utf-8", errors="replace"))()
                                            return None
                                        if flags == 1:
                                            chunks += 1
                                            total_out += len(body)
                                            on_chunk(body)()
                                            unacked += 1
                                            if unacked >= refill_at:
                                                _write_frame(sock, req_id, op_id, 5, 0, _U32_LE.pack(unacked))
                                                unacked = 0
                                        else:
                                            ms = (time.perf_counter_ns() - t0) / 1_000_000.0
                                            _emit_rpc_metric(self_name, target, op_id, "ok", ms)
                                            if os.environ.get("OCTO_TRACE") == "1":
                                                ctx = getattr(_TLS, "http_ctx", None)
                                                tid = ctx.get("traceId", "") if ctx else ""
                                                tp = f" trace={tid} span={child_span}" if (tid and child_span) else (f" trace={tid}" if tid else "")
                                                print(
                                                    f"[ipc] {self_name} -> {target}#{op_id} ({site}){tp} stream chunks={chunks} in={len(pl)}B out={total_out}B {ms:.2f}ms",
                                                    file=sys.stderr,
                                                    flush=True,
                                                )
                                            on_done()
                                            return None
                                except TimeoutError:
                                    if sock is not None:
                                        try:
                                            _write_frame(sock, req_id, op_id, 4, 0, b"")
                                        except OSError:
                                            pass
                                    on_err(f"octopurs stream timeout calling {target}#{op_id}")()
                                    return None
                                except Exception as exc:
                                    on_err(str(exc))()
                                    return None
                                finally:
                                    if sock is not None:
                                        try:
                                            sock.close()
                                        except OSError:
                                            pass

                            return _eff

                        return _g6

                    return _g5

                return _g4

            return _g3

        return _g2

    return _g1


# -------------------------------------------------------------------
# Responder & Concurrent Multi-Threaded UDS / TCP Server
# -------------------------------------------------------------------


class _Responder:
    __slots__ = ("req_id", "op_id", "sock", "write_lock", "cancel_ev", "noop", "lock", "replied", "credits", "cv")

    def __init__(
        self,
        req_id: int,
        op_id: int,
        sock: socket.socket,
        write_lock: threading.Lock,
        cancel_ev: threading.Event,
        noop: bool = False,
    ) -> None:
        self.req_id = req_id
        self.op_id = op_id
        self.sock = sock
        self.write_lock = write_lock
        self.cancel_ev = cancel_ev
        self.noop = noop
        self.lock = threading.Lock()
        self.replied = False
        self.credits = _stream_window_size()
        self.cv = threading.Condition(self.lock)

    def cancel(self) -> None:
        self.cancel_ev.set()
        with self.cv:
            self.cv.notify_all()

    def add_credits(self, n: int) -> None:
        if n <= 0:
            return
        with self.cv:
            self.credits += n
            self.cv.notify_all()

    def send_terminal(self, flags: int, status: int, payload: bytes) -> None:
        if self.noop or self.cancel_ev.is_set():
            return
        with self.lock:
            if self.replied:
                return
            self.replied = True
        with self.write_lock:
            try:
                _write_frame(self.sock, self.req_id, self.op_id, flags, status, payload)
            except OSError:
                pass

    def send_chunk(self, payload: bytes) -> None:
        if self.noop:
            return
        with self.cv:
            while self.credits <= 0 and not self.replied and not self.cancel_ev.is_set():
                self.cv.wait(timeout=0.1)
            if self.replied or self.cancel_ev.is_set():
                return
            self.credits -= 1
        with self.write_lock:
            try:
                _write_frame(self.sock, self.req_id, self.op_id, 1, 0, payload)
            except OSError:
                pass


def replyOk(r):
    def _g(payload):
        def _eff():
            r.send_terminal(0, 0, _to_bytes(payload))
            return None

        return _eff

    return _g


def replyErr(r):
    def _g(msg):
        def _eff():
            raw = msg.encode("utf-8") if isinstance(msg, str) else _to_bytes(msg)
            r.send_terminal(0, 1, raw)
            return None

        return _eff

    return _g


def sendStreamChunk(r):
    def _g(payload):
        def _eff():
            r.send_chunk(_to_bytes(payload))
            return None

        return _eff

    return _g


def sendStreamEnd(r):
    def _eff():
        r.send_terminal(2, 0, b"")
        return None

    return _eff


def dispatchEmbeddedImpl(_handler):
    def _f1(_op_id):
        def _f2(_payload):
            def _eff():
                raise RuntimeError("dispatchEmbeddedImpl is only supported on embeddable --lib targets")
            return _eff
        return _f2
    return _f1


def dispatchEmbeddedStreamImpl(_handler):
    def _f1(_op_id):
        def _f2(_payload):
            def _f3(_on_chunk):
                def _eff():
                    raise RuntimeError("dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets")
                return _eff
            return _f3
        return _f2
    return _f1


def servePublicHttpImpl(_handler):
    def _eff():
        raise RuntimeError("@Python is not a public HTTP gateway")

    return _eff


def _current_rss_bytes() -> int:
    if sys.platform.startswith("linux"):
        try:
            with open("/proc/self/statm", "r", encoding="ascii") as f:
                parts = f.read().split()
                if len(parts) >= 2:
                    return int(parts[1]) * os.sysconf("SC_PAGE_SIZE")
        except Exception:
            pass
    try:
        ru = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return int(ru) if sys.platform == "darwin" else int(ru) * 1024
    except Exception:
        return 0


class _RecycleController:
    __slots__ = ("max_requests", "max_mem_bytes", "stop_ev", "srv", "lock", "cv", "handled", "in_flight")

    def __init__(self, max_requests: int, max_mem_mb: int, stop_ev: threading.Event, srv: socket.socket) -> None:
        self.max_requests = max_requests
        self.max_mem_bytes = max_mem_mb * 1024 * 1024 if max_mem_mb > 0 else 0
        self.stop_ev = stop_ev
        self.srv = srv
        self.lock = threading.Lock()
        self.cv = threading.Condition(self.lock)
        self.handled = 0
        self.in_flight = 0

    def begin(self) -> None:
        with self.lock:
            self.in_flight += 1

    def end(self, op_id: int) -> None:
        trigger = False
        with self.cv:
            if self.in_flight > 0:
                self.in_flight -= 1
            if op_id != 0:
                self.handled += 1
                if self.max_requests > 0 and self.handled >= self.max_requests:
                    trigger = True
                elif self.max_mem_bytes > 0 and _current_rss_bytes() >= self.max_mem_bytes:
                    trigger = True
            if self.in_flight == 0:
                self.cv.notify_all()
        if trigger and not self.stop_ev.is_set():
            self.stop_ev.set()
            try:
                self.srv.close()
            except OSError:
                pass

    def wait_drain(self, timeout_s: float = 2.0) -> None:
        deadline = time.monotonic() + timeout_s
        with self.cv:
            while self.in_flight > 0:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    break
                self.cv.wait(timeout=rem)


def _handle_conn(conn: socket.socket, handler, recycle: _RecycleController | None = None) -> None:
    write_lock = threading.Lock()
    active_lock = threading.Lock()
    active: dict[int, _Responder] = {}
    try:
        conn.settimeout(10.0)
        if not _server_handshake(conn):
            return
        conn.settimeout(None)
        while True:
            if recycle is not None and recycle.stop_ev.is_set():
                break
            try:
                req_id, op_id, raw_flags, _status, raw_payload = _read_frame(conn)
            except Exception:
                break
            flags, payload, trace_ctx = _unpack_incoming_trace_payload(raw_flags, raw_payload)
            if flags == 7:
                with write_lock:
                    try:
                        _write_frame(conn, 0, 0, 7, 1, b"uds-only")
                    except OSError:
                        break
                continue
            if flags == 4:
                with active_lock:
                    ar = active.get(req_id)
                if ar is not None:
                    ar.cancel()
                continue
            if flags == 5:
                if len(payload) >= 4:
                    credit = _U32_LE.unpack_from(payload, 0)[0]
                    with active_lock:
                        ar = active.get(req_id)
                    if ar is not None:
                        ar.add_credits(credit)
                continue
            if flags == 6:
                ev = threading.Event()
                resp = _Responder(req_id, op_id, conn, write_lock, ev, noop=True)
                if recycle is not None:
                    recycle.begin()

                def _run_forget(oid=op_id, pl=payload, rp=resp, cev=ev, tctx=trace_ctx) -> None:
                    _TLS.http_ctx = tctx
                    _TLS.cancel_ev = cev
                    _TLS.timeout_ms = 0
                    try:
                        handler(oid)(pl)(rp)()
                    except Exception:
                        pass
                    finally:
                        _TLS.http_ctx = None
                        _TLS.cancel_ev = None
                        _TLS.timeout_ms = 0
                        if recycle is not None:
                            recycle.end(oid)

                threading.Thread(target=_run_forget, daemon=True).start()
                continue

            ev = threading.Event()
            resp = _Responder(req_id, op_id, conn, write_lock, ev, noop=False)
            with active_lock:
                active[req_id] = resp
            if recycle is not None:
                recycle.begin()

            def _run_req(rid=req_id, oid=op_id, pl=payload, rp=resp, cev=ev, tctx=trace_ctx) -> None:
                _TLS.http_ctx = tctx
                _TLS.cancel_ev = cev
                _TLS.timeout_ms = 0
                try:
                    handler(oid)(pl)(rp)()
                except Exception as exc:
                    rp.send_terminal(0, 1, str(exc).encode("utf-8"))
                finally:
                    _TLS.http_ctx = None
                    _TLS.cancel_ev = None
                    _TLS.timeout_ms = 0
                    with active_lock:
                        active.pop(rid, None)
                    if recycle is not None:
                        recycle.end(oid)

            threading.Thread(target=_run_req, daemon=True).start()
    finally:
        with active_lock:
            for ar in active.values():
                ar.cancel()
            active.clear()
        try:
            conn.close()
        except OSError:
            pass


def serveUdsImpl(handler):
    def _eff():
        global _DEFAULT_AUTO_SHM
        ep = _parse_octo_addr("OCTO_LISTEN", "OCTO_LISTEN_SOCK")
        if ep is None:
            raise RuntimeError("OCTO_LISTEN is not set")
        _init_auto_shm_cfg()
        _DEFAULT_AUTO_SHM = (ep[0] == "unix") and _AUTO_SHM_THRESHOLD > 0 and _AUTO_SHM_RUN_DIR_SET
        cleanup_path = None
        if ep[0] == "unix":
            cleanup_path = ep[1]
            try:
                os.unlink(cleanup_path)
            except OSError:
                pass
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            srv.bind(cleanup_path)
            srv.listen(128)
        else:
            srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            srv.bind((ep[1], ep[2]))
            srv.listen(128)

        stop_ev = threading.Event()
        try:
            max_reqs = max(0, int(os.environ.get("OCTO_MAX_REQUESTS", "0") or "0"))
        except ValueError:
            max_reqs = 0
        try:
            max_mem_mb = max(0, int(os.environ.get("OCTO_MAX_MEMORY_MB", "0") or "0"))
        except ValueError:
            max_mem_mb = 0
        recycle = _RecycleController(max_reqs, max_mem_mb, stop_ev, srv) if (max_reqs > 0 or max_mem_mb > 0) else None

        def _on_sig(_signum, _frame) -> None:
            stop_ev.set()
            try:
                srv.close()
            except OSError:
                pass

        try:
            signal.signal(signal.SIGTERM, _on_sig)
            signal.signal(signal.SIGINT, _on_sig)
        except Exception:
            pass

        try:
            while not stop_ev.is_set():
                try:
                    conn, _ = srv.accept()
                except OSError:
                    if stop_ev.is_set():
                        break
                    continue
                if ep[0] == "tcp":
                    try:
                        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    except OSError:
                        pass
                threading.Thread(target=_handle_conn, args=(conn, handler, recycle), daemon=True).start()
        finally:
            if recycle is not None:
                recycle.wait_drain(2.0)
            try:
                srv.close()
            except OSError:
                pass
            _run_shutdown_hooks()
            if cleanup_path:
                try:
                    os.unlink(cleanup_path)
                except OSError:
                    pass
        return None

    return _eff
