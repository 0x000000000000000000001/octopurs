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
  const hdr = r.view.getUint32(need(r, 4), true);
  if ((hdr >>> 31) === 1) {
    throw new Error("octopurs wire error: unexpected auto-SHM bytes marker in Browser target");
  }
  const start = need(r, hdr);
  return r.buf.slice(start, start + hdr);
};

export const readArrayBufferRaw = (r) => () => {
  const hdr = r.view.getUint32(need(r, 4), true);
  if ((hdr >>> 31) === 1) {
    throw new Error("octopurs wire error: unexpected auto-SHM ArrayBuffer marker in Browser target");
  }
  const start = need(r, hdr);
  return r.buf.slice(start, start + hdr).buffer;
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

function makeClientId() {
  if (typeof globalThis !== "undefined" && globalThis.__OCTO_CLIENT_ID) {
    return String(globalThis.__OCTO_CLIENT_ID);
  }
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return crypto.randomUUID();
  }
  return "c-" + Math.random().toString(36).slice(2) + "-" + Date.now().toString(36);
}

const browserClientId = makeClientId();

export const setBrowserAuthTokenImpl = (tok) => () => {
  authBearerToken = tok || "";
  if (wsConn && !wsConn.closed) {
    const prev = wsConn;
    prev.closed = true;
    wsConn = null;
    try { prev.ws.close(); } catch (_) {}
    if (pushActionHandlers.size > 0 || channelSubscribers.size > 0) {
      ensurePushTransport();
    }
  }
  if (sseController) {
    const prevCtrl = sseController;
    sseController = null;
    sseActive = false;
    try { prevCtrl.abort(); } catch (_) {}
    if (pushActionHandlers.size > 0 || channelSubscribers.size > 0) {
      ensurePushTransport();
    }
  }
};

export const bindClientUserImpl = () => () => {};
export const joinClientTopicImpl = () => () => {};
export const leaveClientTopicImpl = () => () => {};
export const browserPushImpl = () => () => () => () => () => () => {};
export const callForgetUdsImpl = (target) => (opId) => (site) => (payload) => (onErr) => (onDone) => () => {
  const custom = typeof globalThis !== "undefined" ? globalThis.__OCTO_TRANSPORT__ : null;
  if (custom && typeof custom.callForget === "function") {
    const body = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    Promise.resolve(
      custom.callForget(opId, body, {
        target,
        site,
        schemaHash: (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "",
        timeoutMs: currentTimeoutMs,
        clientId: browserClientId,
        authBearer: authBearerToken,
        traceId: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "",
      }),
    )
      .then(() => onDone())
      .catch((err) => onErr(err && err.message ? err.message : String(err))());
    return;
  }
  onDone();
};

export const getHttpContextImpl = () => ({
  method: "BROWSER",
  path: typeof location !== "undefined" ? location.pathname : "/",
  authBearer: authBearerToken,
  sessionCookie: "",
  userAgent: typeof navigator !== "undefined" ? navigator.userAgent : "",
  remoteAddr: "",
  traceId: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "",
  traceparent: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACEPARENT) || "",
  tracestate: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACESTATE) || "",
  clientId: browserClientId,
});

// --- Server-to-Browser real-time push dispatcher (WS + SSE) ---

const pushActionHandlers = new Map();
const channelSubscribers = new Map(); // channelName -> Map<subId, handler>
const subIdToChannel = new Map();
let nextSubId = 1;
let sseController = null;
let sseActive = false;
let sseReconnectAttempt = 0;
let sseReconnectTimer = null;
let wsReconnectTimer = null;

function decodeBase64ToU8(b64) {
  if (typeof Buffer !== "undefined") {
    const b = Buffer.from(b64, "base64");
    return new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
  }
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function dispatchPushAction(pushId, payloadU8) {
  const fn = pushActionHandlers.get(pushId);
  if (fn) {
    try { fn(payloadU8)(); } catch (_) {}
  }
}

function dispatchChannelMessage(chanName, payloadU8) {
  const subs = channelSubscribers.get(chanName);
  if (!subs) return;
  for (const fn of Array.from(subs.values())) {
    try { fn(payloadU8)(); } catch (_) {}
  }
}

function startSseTransport() {
  if (sseActive) return;
  const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || (typeof location !== "undefined" ? location.origin : "");
  const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
  const traceId = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "";
  const traceparent = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACEPARENT) || "";
  const tracestate = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACESTATE) || "";
  const url = `${baseUrl}/_octo/events?clientId=${encodeURIComponent(browserClientId)}&schema=${encodeURIComponent(schemaHash)}${authBearerToken ? `&token=${encodeURIComponent(authBearerToken)}` : ""}${traceId ? `&trace=${encodeURIComponent(traceId)}` : ""}${traceparent ? `&traceparent=${encodeURIComponent(traceparent)}` : ""}`;
  const ctrl = typeof AbortController !== "undefined" ? new AbortController() : null;
  sseController = ctrl;
  sseActive = true;

  const headers = { Accept: "text/event-stream" };
  if (schemaHash) headers["X-Octo-Schema-Hash"] = schemaHash;
  if (authBearerToken) headers["Authorization"] = `Bearer ${authBearerToken}`;
  if (traceId) headers["X-Octo-Trace-Id"] = traceId;
  if (traceparent) headers["traceparent"] = traceparent;
  if (tracestate) headers["tracestate"] = tracestate;
  headers["X-Octo-Client-Id"] = browserClientId;

  (async () => {
    try {
      const resp = await fetch(url, {
        method: "GET",
        headers,
        signal: ctrl ? ctrl.signal : undefined,
      });
      if (!resp.ok || !resp.body) {
        sseActive = false;
        return;
      }
      const reader = resp.body.getReader();
      sseReconnectAttempt = 0;
      const dec = new TextDecoder("utf-8");
      let textBuf = "";
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        textBuf += dec.decode(value, { stream: true });
        let sepIdx;
        while ((sepIdx = textBuf.indexOf("\n\n")) >= 0) {
          const block = textBuf.slice(0, sepIdx);
          textBuf = textBuf.slice(sepIdx + 2);
          for (const line of block.split("\n")) {
            if (line.startsWith("data: ")) {
              const raw = line.slice(6);
              const c1 = raw.indexOf(":");
              const c2 = c1 >= 0 ? raw.indexOf(":", c1 + 1) : -1;
              if (c1 > 0 && c2 > c1) {
                const kind = raw.slice(0, c1);
                const route = raw.slice(c1 + 1, c2);
                const b64 = raw.slice(c2 + 1);
                const u8 = decodeBase64ToU8(b64);
                if (kind === "p") dispatchPushAction(Number.parseInt(route, 10), u8);
                else if (kind === "c") dispatchChannelMessage(route, u8);
              }
            }
          }
        }
      }
    } catch (_) {
    } finally {
      if (sseController === ctrl) {
        sseActive = false;
        sseController = null;
        const aborted = Boolean(ctrl && ctrl.signal && ctrl.signal.aborted);
        if (!aborted && (pushActionHandlers.size > 0 || channelSubscribers.size > 0) && sseReconnectAttempt < 5) {
          const delayMs = Math.min(2000, 50 * Math.pow(2, sseReconnectAttempt));
          sseReconnectAttempt += 1;
          sseReconnectTimer = setTimeout(() => {
            sseReconnectTimer = null;
            if (pushActionHandlers.size > 0 || channelSubscribers.size > 0) {
              startSseTransport();
            }
          }, delayMs);
        }
      }
    }
  })();
}

let customPushSubscribed = false;

function ensurePushTransport() {
  const custom = typeof globalThis !== "undefined" ? globalThis.__OCTO_TRANSPORT__ : null;
  if (custom && typeof custom.subscribePush === "function") {
    if (!customPushSubscribed) {
      customPushSubscribed = true;
      custom.subscribePush({
        dispatchPush: dispatchPushAction,
        dispatchChannel: dispatchChannelMessage,
        clientId: browserClientId,
        authBearer: authBearerToken,
        traceId: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "",
      });
    }
    return;
  }
  const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || (typeof location !== "undefined" ? location.origin : "");
  const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
  const preferSse = (typeof globalThis !== "undefined" && Boolean(globalThis.__OCTO_USE_SSE)) || typeof WebSocket === "undefined";
  if (preferSse) {
    startSseTransport();
  } else {
    ensureWsConnection(baseUrl, schemaHash);
  }
}

if (typeof globalThis !== "undefined") {
  globalThis.__OCTO_CLOSE_PUSH = () => {
    if (wsReconnectTimer) {
      clearTimeout(wsReconnectTimer);
      wsReconnectTimer = null;
    }
    if (sseReconnectTimer) {
      clearTimeout(sseReconnectTimer);
      sseReconnectTimer = null;
    }
    if (wsConn && !wsConn.closed) {
      const prev = wsConn;
      prev.closed = true;
      wsConn = null;
      try { prev.ws.close(); } catch (_) {}
    }
    if (sseController) {
      const prevCtrl = sseController;
      sseController = null;
      sseActive = false;
      try { prevCtrl.abort(); } catch (_) {}
    }
  };
}

export const registerBrowserPushImpl = (pushId) => (handler) => () => {
  pushActionHandlers.set(pushId, handler);
  ensurePushTransport();
};

export const subscribeChannelImpl = (chanName) => (handler) => () => {
  const id = nextSubId++;
  let subs = channelSubscribers.get(chanName);
  if (!subs) {
    subs = new Map();
    channelSubscribers.set(chanName, subs);
  }
  subs.set(id, handler);
  subIdToChannel.set(id, chanName);
  ensurePushTransport();
  return id;
};

export const unsubscribeChannelImpl = (subId) => () => {
  const chanName = subIdToChannel.get(subId);
  if (!chanName) return;
  subIdToChannel.delete(subId);
  const subs = channelSubscribers.get(chanName);
  if (subs) {
    subs.delete(subId);
    if (subs.size === 0) channelSubscribers.delete(chanName);
  }
};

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
  currentTimeoutMs = ms > 0 ? ms : 0;
  return prev;
};
export const popTimeoutMs = (prev) => () => {
  currentTimeoutMs = prev > 0 ? prev : 0;
};
export const getTimeoutMs = () => currentTimeoutMs;
export const runWithTimeoutMs = (ms) => (action) => () => {
  const prev = currentTimeoutMs;
  currentTimeoutMs = ms > 0 ? ms : 0;
  try {
    action();
  } finally {
    currentTimeoutMs = prev;
  }
};
export const pushAutoShmForTarget = () => () => false;
export const popAutoShm = () => () => {};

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
export const dispatchEmbeddedImpl = () => () => () => () => {
  throw new Error("dispatchEmbeddedImpl is not supported in Browser target");
};
export const dispatchEmbeddedStreamImpl = () => () => () => () => () => {
  throw new Error("dispatchEmbeddedStreamImpl is not supported in Browser target");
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
  const traceparent = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACEPARENT) || "";
  const url = `${wsBase}/_octo/ws?clientId=${encodeURIComponent(browserClientId)}&schema=${encodeURIComponent(schemaHash)}${authBearerToken ? `&token=${encodeURIComponent(authBearerToken)}` : ""}${traceId ? `&trace=${encodeURIComponent(traceId)}` : ""}${traceparent ? `&traceparent=${encodeURIComponent(traceparent)}` : ""}`;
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
      const opId = view.getUint16(8, true);
      const flags = view.getUint8(10);
      const status = view.getUint8(11);
      const payload = u8.slice(12, 12 + pLen);
      if (flags === 7) {
        dispatchPushAction(opId, payload);
        return;
      }
      if (flags === 8) {
        if (payload.length >= 2) {
          const pView = new DataView(payload.buffer, payload.byteOffset, payload.byteLength);
          const nameLen = pView.getUint16(0, true);
          if (2 + nameLen <= payload.length) {
            const name = textDecoder.decode(payload.subarray(2, 2 + nameLen));
            const body = payload.slice(2 + nameLen);
            dispatchChannelMessage(name, body);
          }
        }
        return;
      }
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
      if (!state.closed && (state.queued.length > 0 || pushActionHandlers.size > 0 || channelSubscribers.size > 0) && wsReconnectAttempt < 5) {
        const delayMs = Math.min(2000, 50 * Math.pow(2, wsReconnectAttempt));
        wsReconnectAttempt += 1;
        wsReconnectTimer = setTimeout(() => {
          wsReconnectTimer = null;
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
  const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
  const traceId = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "";
  const traceparent = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACEPARENT) || "";
  const tracestate = (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACESTATE) || "";
  const custom = typeof globalThis !== "undefined" ? globalThis.__OCTO_TRANSPORT__ : null;
  if (custom && typeof custom.call === "function") {
    Promise.resolve(
      custom.call(opId, body, {
        target: _target,
        site: _site,
        schemaHash,
        timeoutMs: currentTimeoutMs,
        clientId: browserClientId,
        authBearer: authBearerToken,
        traceId,
        traceparent,
        tracestate,
      }),
    )
      .then((res) => {
        const out = res instanceof Uint8Array ? res : new Uint8Array(res);
        onOk(out)();
      })
      .catch((err) => {
        onErr(err && err.message ? err.message : String(err))();
      });
    return;
  }

  const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || "";

  if (typeof globalThis !== "undefined" && globalThis.__OCTO_USE_WS && typeof WebSocket !== "undefined") {
    callViaWebSocket(baseUrl || location.origin, schemaHash, opId, body, onErr, onOk);
    return;
  }

  const headers = {
    "Content-Type": "application/octet-stream",
    "X-Octo-Client-Id": browserClientId,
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
  if (traceparent) {
    headers["traceparent"] = traceparent;
  }
  if (tracestate) {
    headers["tracestate"] = tracestate;
  }

  const scopedTimeout = currentTimeoutMs;
  const runInTimeout = (fn) => {
    const prev = currentTimeoutMs;
    currentTimeoutMs = scopedTimeout;
    try {
      fn();
    } finally {
      currentTimeoutMs = prev;
    }
  };
  const controller = typeof AbortController !== "undefined" && scopedTimeout > 0 ? new AbortController() : null;
  const timer = controller ? setTimeout(() => controller.abort(), scopedTimeout) : null;

  fetch(`${baseUrl}/_octo/${opId}`, {
    method: "POST",
    headers,
    body,
    signal: controller ? controller.signal : undefined,
  })
    .then(async (resp) => {
      if (timer) clearTimeout(timer);
      const respTp = resp.headers && typeof resp.headers.get === "function" ? resp.headers.get("traceparent") : null;
      if (respTp && typeof globalThis !== "undefined") {
        globalThis.__OCTO_LAST_TRACEPARENT = respTp;
      }
      if (!resp.ok) {
        const msg = await resp.text();
        runInTimeout(() => onErr(msg || `HTTP ${resp.status}`)());
        return;
      }
      const ab = await resp.arrayBuffer();
      runInTimeout(() => onOk(new Uint8Array(ab))());
    })
    .catch((err) => {
      if (timer) clearTimeout(timer);
      runInTimeout(() => onErr(err && err.message ? err.message : String(err))());
    });
};

export const callStreamUdsImpl =
  (_target) => (opId) => (_site) => (payload) => (onChunk) => (onErr) => (onDone) => () => {
    const body = payload instanceof Uint8Array ? payload : new Uint8Array(payload);
    const schemaHash = (typeof globalThis !== "undefined" && globalThis.__OCTO_SCHEMA_HASH) || "";
    const custom = typeof globalThis !== "undefined" ? globalThis.__OCTO_TRANSPORT__ : null;
    if (custom && typeof custom.callStream === "function") {
      Promise.resolve(
        custom.callStream(
          opId,
          body,
          (chunk) => {
            const u8 = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
            onChunk(u8)();
          },
          {
            target: _target,
            site: _site,
            schemaHash,
            timeoutMs: currentTimeoutMs,
            clientId: browserClientId,
            authBearer: authBearerToken,
            traceId: (typeof globalThis !== "undefined" && globalThis.__OCTO_TRACE_ID) || "",
          },
        ),
      )
        .then(() => onDone())
        .catch((err) => onErr(err && err.message ? err.message : String(err))());
      return;
    }
    const baseUrl = (typeof globalThis !== "undefined" && globalThis.__OCTO_API_BASE) || (typeof location !== "undefined" ? location.origin : "");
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
