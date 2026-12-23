// Zero-Node browser runtime for octopurs (standard Uint8Array, DataView, fetch, WebSocket).

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8", { fatal: true });

export const newWriter = () => ({ chunks: [], total: 0 });

export const finishWriter = (w) => () => {
  const out = new Uint8Array(w.total);
  let off = 0;
  for (const c of w.chunks) {
    out.set(c, off);
    off += c.length;
  }
  return out;
};

function pushChunk(w, u8) {
  w.chunks.push(u8);
  w.total += u8.length;
}

export const writeU8 = (w) => (v) => () => {
  const b = new Uint8Array(1);
  b[0] = v & 0xff;
  pushChunk(w, b);
};

export const writeI32 = (w) => (v) => () => {
  const b = new Uint8Array(4);
  new DataView(b.buffer).setInt32(0, v | 0, true);
  pushChunk(w, b);
};

export const writeF64 = (w) => (v) => () => {
  const b = new Uint8Array(8);
  new DataView(b.buffer).setFloat64(0, v, true);
  pushChunk(w, b);
};

export const writeBool = (w) => (v) => () => {
  const b = new Uint8Array(1);
  b[0] = v ? 1 : 0;
  pushChunk(w, b);
};

export const writeString = (w) => (s) => () => {
  const utf8 = textEncoder.encode(s);
  const hdr = new Uint8Array(4);
  new DataView(hdr.buffer).setInt32(0, utf8.length, true);
  pushChunk(w, hdr);
  if (utf8.length > 0) pushChunk(w, utf8);
};

export const writeBytes = (w) => (bytes) => () => {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  const hdr = new Uint8Array(4);
  new DataView(hdr.buffer).setInt32(0, u8.length, true);
  pushChunk(w, hdr);
  if (u8.length > 0) pushChunk(w, u8);
};

export const writeArrayBufferRaw = (w) => (ab) => () => {
  const u8 =
    ab instanceof ArrayBuffer
      ? new Uint8Array(ab)
      : ArrayBuffer.isView(ab)
        ? new Uint8Array(ab.buffer, ab.byteOffset, ab.byteLength)
        : new Uint8Array(ab);
  const hdr = new Uint8Array(4);
  new DataView(hdr.buffer).setInt32(0, u8.length, true);
  pushChunk(w, hdr);
  if (u8.length > 0) pushChunk(w, u8);
};

export const newReader = (bytes) => () => {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  return { buf: u8, view: new DataView(u8.buffer, u8.byteOffset, u8.byteLength), pos: 0, depth: 0 };
};

function need(r, n) {
  if (n < 0 || r.pos + n > r.buf.length) {
    throw new Error(`octopurs wire EOF: need ${n} bytes at ${r.pos}/${r.buf.length}`);
  }
  const start = r.pos;
  r.pos += n;
  return start;
}

export const readerEnterDepth = (r) => () => {
  r.depth += 1;
  if (r.depth > 64) {
    throw new Error("octopurs wire max recursion depth exceeded (64)");
  }
};

export const readerLeaveDepth = (r) => () => {
  if (r.depth > 0) r.depth -= 1;
};

export const readU8 = (r) => () => r.view.getUint8(need(r, 1));
export const readI32 = (r) => () => r.view.getInt32(need(r, 4), true);
export const readF64 = (r) => () => r.view.getFloat64(need(r, 8), true);
export const readBool = (r) => () => r.view.getUint8(need(r, 1)) !== 0;

export const readString = (r) => () => {
  const n = r.view.getInt32(need(r, 4), true);
  const start = need(r, n);
  return textDecoder.decode(r.buf.subarray(start, start + n));
};

export const readBytes = (r) => () => {
  const n = r.view.getInt32(need(r, 4), true);
  const start = need(r, n);
  return r.buf.slice(start, start + n);
};

export const readArrayBufferRaw = (r) => () => {
  const n = r.view.getInt32(need(r, 4), true);
  const start = need(r, n);
  return r.buf.slice(start, start + n).buffer;
};

export const bytesFromUtf8 = (s) => textEncoder.encode(s);
export const bytesToUtf8 = (b) => textDecoder.decode(b instanceof Uint8Array ? b : new Uint8Array(b));

export const bytesFromHex = (s) => {
  const clean = s.trim();
  const out = new Uint8Array(clean.length >> 1);
  for (let i = 0; i < out.length; i++) {
    out[i] = Number.parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
};

export const bytesToHex = (b) => {
  const u8 = b instanceof Uint8Array ? b : new Uint8Array(b);
  let out = "";
  for (let i = 0; i < u8.length; i++) {
    out += u8[i].toString(16).padStart(2, "0");
  }
  return out;
};

export const bytesLength = (b) => b.length;

export const bytesConcat = (a) => (b) => {
  const ua = a instanceof Uint8Array ? a : new Uint8Array(a);
  const ub = b instanceof Uint8Array ? b : new Uint8Array(b);
  const out = new Uint8Array(ua.length + ub.length);
  out.set(ua, 0);
  out.set(ub, ua.length);
  return out;
};

export const shmWriteImpl = () => () => {
  throw new Error("Octo.Shm is only available on server runtimes");
};
export const shmReadImpl = () => () => {
  throw new Error("Octo.Shm is only available on server runtimes");
};
export const shmUnlinkImpl = () => () => {};

let authBearerToken = "";

export const setBrowserAuthTokenImpl = (tok) => () => {
  authBearerToken = tok || "";
  if (wsConn && !wsConn.closed) {
    try { wsConn.ws.close(); } catch (_) {}
    wsConn.closed = true;
    wsConn = null;
  }
};

export const getHttpContextImpl = () => ({
  method: "BROWSER",
  path: typeof location !== "undefined" ? location.pathname : "/",
  authBearer: authBearerToken,
  sessionCookie: "",
  userAgent: typeof navigator !== "undefined" ? navigator.userAgent : "",
  remoteAddr: "",
  traceId: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "",
});

export const newParLatch = (n) => () => ({ rem: n });
export const countDownParLatch = (l) => () => {
  l.rem -= 1;
  return l.rem === 0;
};
export const parRunTwo = (a) => (b) => () => {
  a();
  b();
};

let currentTimeoutMs = 0;
export const isCancelledImpl = () => false;
export const pushTimeoutMs = (ms) => () => {
  const prev = currentTimeoutMs;
  currentTimeoutMs = ms;
  return prev;
};
export const popTimeoutMs = (prev) => () => {
  currentTimeoutMs = prev;
};

export const registerShutdownHook = () => () => {};
export const replyOk = () => () => () => {};
export const replyErr = () => () => () => {};
export const sendStreamChunk = () => () => () => {};
export const sendStreamEnd = () => () => {};
export const serveUdsImpl = () => () => {
  throw new Error("serveUdsImpl is not supported in Browser target");
};
export const servePublicHttpImpl = () => () => {
  throw new Error("servePublicHttpImpl is not supported in Browser target");
};

// Binary WebSocket client cache with exponential-backoff auto-reconnect
// (optional via globalThis.__OCTO_USE_WS = true)
let wsConn = null;
let wsSeq = 1;
let wsReconnectAttempt = 0;

function ensureWsConnection(baseUrl, schemaHash) {
  if (wsConn && !wsConn.closed) return wsConn;
  const wsBase = baseUrl.replace(/^http/, "ws");
  const traceId = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "";
  const url = `${wsBase}/_octo/ws?schema=${encodeURIComponent(schemaHash)}${authBearerToken ? `&token=${encodeURIComponent(authBearerToken)}` : ""}${traceId ? `&trace=${encodeURIComponent(traceId)}` : ""}`;
  const state = {
    ws: null,
    url,
    baseUrl,
    schemaHash,
    ready: false,
    closed: false,
    pending: new Map(),
    queued: [],
  };
  wsConn = state;

  function openSocket() {
    if (state.closed) return;
    const ws = new WebSocket(state.url);
    ws.binaryType = "arraybuffer";
    state.ws = ws;
    ws.onopen = () => {
      wsReconnectAttempt = 0;
      state.ready = true;
      for (const q of state.queued) {
        state.pending.set(q.reqId, q);
        ws.send(q.frame);
      }
      state.queued = [];
    };
    ws.onmessage = (ev) => {
      const u8 = new Uint8Array(ev.data);
      if (u8.length < 12) return;
      const view = new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
      const pLen = view.getUint32(0, true);
      const reqId = view.getUint32(4, true);
      const flags = view.getUint8(10);
      const status = view.getUint8(11);
      const payload = u8.slice(12, 12 + pLen);
      const entry = state.pending.get(reqId);
      if (entry) {
        if (flags === 1 && status === 0 && entry.onChunk) {
          entry.onChunk(payload)();
          return;
        }
        state.pending.delete(reqId);
        if (status !== 0 || flags === 3) entry.onErr(textDecoder.decode(payload))();
        else if (entry.onDone) entry.onDone()();
        else entry.onOk(payload)();
      }
    };
    const handleDrop = () => {
      const wasReady = state.ready;
      state.ready = false;
      for (const p of state.pending.values()) {
        p.onErr("WebSocket disconnected")();
      }
      state.pending.clear();
      if (!state.closed && state.queued.length > 0 && wsReconnectAttempt < 5) {
        const delayMs = Math.min(2000, 50 * Math.pow(2, wsReconnectAttempt));
        wsReconnectAttempt += 1;
        setTimeout(() => {
          if (!state.closed) openSocket();
        }, delayMs);
        return;
      }
      state.closed = true;
      if (wsConn === state) wsConn = null;
      for (const q of state.queued) {
        q.onErr(wasReady ? "WebSocket closed" : "WebSocket error")();
      }
      state.queued = [];
    };
    ws.onerror = () => {
      try { ws.close(); } catch (_) {}
    };
    ws.onclose = handleDrop;
  }

  openSocket();
  return state;
}

function callViaWebSocket(baseUrl, schemaHash, opId, body, onErr, onOk) {
  const conn = ensureWsConnection(baseUrl, schemaHash);
  const reqId = wsSeq++;
  const frame = new Uint8Array(12 + body.length);
  const view = new DataView(frame.buffer);
  view.setUint32(0, body.length, true);
  view.setUint32(4, reqId, true);
  view.setUint16(8, opId & 0xffff, true);
  view.setUint8(10, 0);
  view.setUint8(11, 0);
  frame.set(body, 12);
  const entry = { reqId, frame, onErr, onOk };
  if (conn.ready && conn.ws && conn.ws.readyState === 1) {
    conn.pending.set(reqId, entry);
    conn.ws.send(frame);
  } else {
    conn.queued.push(entry);
  }
}

export const callUdsImpl = (_target) => (opId) => (_site) => (payload) => (onErr) => (onOk) => () => {
  const body = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
  const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || "";
  const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
  const traceId = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "";

  if (typeof globalThis !== "undefined" && globalThis.__OCTO_USE_WS && typeof WebSocket !== "undefined") {
    callViaWebSocket(baseUrl || location.origin, schemaHash, opId, body, onErr, onOk);
    return;
  }

  const headers = {
    "Content-Type": "application/octet-stream",
  };
  if (schemaHash) {
    headers["X-Octo-Schema-Hash"] = schemaHash;
  }
  if (authBearerToken) {
    headers["Authorization"] = `Bearer ${authBearerToken}`;
  }
  if (traceId) {
    headers["X-Octo-Trace-Id"] = traceId;
  }

  const controller = typeof AbortController !== "undefined" && currentTimeoutMs > 0 ? new AbortController() : null;
  const timer = controller ? setTimeout(() => controller.abort(), currentTimeoutMs) : null;

  fetch(`${baseUrl}/_octo/${opId}`, {
    method: "POST",
    headers,
    body,
    signal: controller ? controller.signal : undefined,
  })
    .then(async (resp) => {
      if (timer) clearTimeout(timer);
      if (!resp.ok) {
        const msg = await resp.text();
        onErr(msg || `HTTP ${resp.status}`)();
        return;
      }
      const ab = await resp.arrayBuffer();
      onOk(new Uint8Array(ab))();
    })
    .catch((err) => {
      if (timer) clearTimeout(timer);
      onErr(err && err.message ? err.message : String(err))();
    });
};

export const callStreamUdsImpl =
  (_target) => (opId) => (_site) => (payload) => (onChunk) => (onErr) => (onDone) => () => {
    const body = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || (typeof location !== "undefined" ? location.origin : "");
    const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
    if (typeof WebSocket === "undefined") {
      onErr("WebSocket is required for Browser streaming RPC")();
      return;
    }
    const conn = ensureWsConnection(baseUrl, schemaHash);
    const reqId = wsSeq++;
    const frame = new Uint8Array(12 + body.length);
    const view = new DataView(frame.buffer);
    view.setUint32(0, body.length, true);
    view.setUint32(4, reqId, true);
    view.setUint16(8, opId & 0xffff, true);
    view.setUint8(10, 0);
    view.setUint8(11, 0);
    frame.set(body, 12);
    const entry = { reqId, frame, onChunk, onErr, onDone };
    if (conn.ready && conn.ws && conn.ws.readyState === 1) {
      conn.pending.set(reqId, entry);
      conn.ws.send(frame);
    } else {
      conn.queued.push(entry);
    }
  };
