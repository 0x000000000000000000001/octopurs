import net from "node:net";
import dgram from "node:dgram";
import http from "node:http";
import crypto from "node:crypto";
import { AsyncLocalStorage, AsyncResource } from "node:async_hooks";
import fs from "node:fs";
import path from "node:path";

// --- Binary Wire Writer & Reader (little-endian) ---

export const newWriter = () => ({ chunks: [], total: 0 });

export const finishWriter = (w) => () => {
  return Buffer.concat(w.chunks, w.total);
};

function pushBuf(w, buf) {
  w.chunks.push(buf);
  w.total += buf.length;
}

export const writeU8 = (w) => (v) => () => {
  const b = Buffer.allocUnsafe(1);
  b.writeUInt8(v & 0xff, 0);
  pushBuf(w, b);
};

export const writeI32 = (w) => (v) => () => {
  const b = Buffer.allocUnsafe(4);
  b.writeInt32LE(v | 0, 0);
  pushBuf(w, b);
};

export const writeF64 = (w) => (v) => () => {
  const b = Buffer.allocUnsafe(8);
  b.writeDoubleLE(v, 0);
  pushBuf(w, b);
};

export const writeBool = (w) => (v) => () => {
  const b = Buffer.allocUnsafe(1);
  b.writeUInt8(v ? 1 : 0, 0);
  pushBuf(w, b);
};

export const writeString = (w) => (s) => () => {
  const utf8 = Buffer.from(s, "utf8");
  const hdr = Buffer.allocUnsafe(4);
  hdr.writeInt32LE(utf8.length, 0);
  pushBuf(w, hdr);
  if (utf8.length > 0) pushBuf(w, utf8);
};

function asBuf(bytes) {
  if (Buffer.isBuffer(bytes)) return bytes;
  if (ArrayBuffer.isView(bytes)) {
    return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  if (bytes instanceof ArrayBuffer) return Buffer.from(bytes);
  return Buffer.from(bytes);
}

const AUTO_SHM_FLAG_BIT = 0x80000000;
let autoShmInit = false;
let autoShmThreshold = 65536;
let autoShmRunDirSet = false;
let defaultAutoShm = false;
const autoShmStack = [];
const targetUnixCache = new Map();
let lastAutoShmBytes = 0;

function initAutoShmCfg() {
  if (autoShmInit) return;
  const raw = (process.env.OCTO_SHM_AUTO_BYTES || "").trim();
  if (raw) {
    const n = Number.parseInt(raw, 10);
    autoShmThreshold = Number.isFinite(n) ? (n > 0 ? n : 0) : 65536;
  } else {
    autoShmThreshold = 65536;
  }
  autoShmRunDirSet = Boolean(process.env.OCTO_RUN_DIR);
  defaultAutoShm = autoShmThreshold > 0 && autoShmRunDirSet;
  autoShmInit = true;
}

function targetIsLocalUnix(target) {
  if (!target) return false;
  if (targetUnixCache.has(target)) return targetUnixCache.get(target);
  const upper = target.toUpperCase();
  const ep = resolveAddr(`OCTO_ADDR_${upper}`, `OCTO_SOCK_${upper}`);
  const ok = Boolean(ep && ep.kind === "unix");
  targetUnixCache.set(target, ok);
  return ok;
}

function isAutoShmAllowed() {
  initAutoShmCfg();
  if (autoShmThreshold <= 0 || !autoShmRunDirSet) return false;
  if (autoShmStack.length > 0) return autoShmStack[autoShmStack.length - 1];
  return defaultAutoShm;
}

export const pushAutoShmForTarget = (target) => () => {
  initAutoShmCfg();
  if (autoShmThreshold <= 0 || !autoShmRunDirSet) return false;
  const prev = isAutoShmAllowed();
  autoShmStack.push(targetIsLocalUnix(target));
  return prev;
};

export const popAutoShm = () => () => {
  if (autoShmStack.length > 0) autoShmStack.pop();
};

function isValidAutoShmPath(p) {
  if (!p || p.includes("..")) return false;
  const cleanP = path.resolve(p);
  const cleanDir = path.resolve(octoShmDir());
  if (path.dirname(cleanP) !== cleanDir) return false;
  const base = path.basename(cleanP);
  return base.startsWith("octo-abuf-") && base.endsWith(".shm");
}

function writeAutoShmBuf(w, buf) {
  initAutoShmCfg();
  if (autoShmThreshold > 0 && buf.length >= autoShmThreshold && isAutoShmAllowed()) {
    const p = path.join(octoShmDir(), `octo-abuf-js-${process.pid}-${shmSeq++}.shm`);
    const pBuf = Buffer.from(p, "utf8");
    if (pBuf.length > 0 && pBuf.length <= 4096) {
      try {
        fs.writeFileSync(p, buf, { mode: 0o600 });
        const hdr = Buffer.allocUnsafe(4);
        hdr.writeUInt32LE((AUTO_SHM_FLAG_BIT | pBuf.length) >>> 0, 0);
        const lenBuf = Buffer.allocUnsafe(4);
        lenBuf.writeUInt32LE(buf.length >>> 0, 0);
        pushBuf(w, hdr);
        pushBuf(w, pBuf);
        pushBuf(w, lenBuf);
        if (process.env.OCTO_TRACE === "1") lastAutoShmBytes += buf.length;
        return true;
      } catch {
        try { fs.unlinkSync(p); } catch {}
      }
    }
  }
  return false;
}

function readAndUnlinkAutoShmBuf(p, byteLen) {
  if (!isValidAutoShmPath(p)) {
    throw new Error(`octopurs wire invalid auto-SHM path: ${p}`);
  }
  try {
    if (byteLen === 0) return Buffer.alloc(0);
    const data = fs.readFileSync(p);
    if (data.length !== byteLen) {
      throw new Error(`octopurs auto-SHM size mismatch ${p}: got ${data.length} want ${byteLen}`);
    }
    return data;
  } finally {
    try { fs.unlinkSync(p); } catch {}
  }
}

export const writeBytes = (w) => (bytes) => () => {
  const buf = asBuf(bytes);
  if (writeAutoShmBuf(w, buf)) return;
  const hdr = Buffer.allocUnsafe(4);
  hdr.writeInt32LE(buf.length, 0);
  pushBuf(w, hdr);
  if (buf.length > 0) pushBuf(w, buf);
};

export const writeArrayBufferRaw = (w) => (ab) => () => {
  const buf = asBuf(ab);
  if (writeAutoShmBuf(w, buf)) return;
  const hdr = Buffer.allocUnsafe(4);
  hdr.writeInt32LE(buf.length, 0);
  pushBuf(w, hdr);
  if (buf.length > 0) pushBuf(w, buf);
};

export const newReader = (bytes) => () => ({
  buf: asBuf(bytes),
  pos: 0,
  depth: 0,
});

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
  if (r.depth > 64) throw new Error("octopurs wire max recursion depth exceeded (64)");
};

export const readerLeaveDepth = (r) => () => {
  if (r.depth > 0) r.depth -= 1;
};

export const readU8 = (r) => () => r.buf.readUInt8(need(r, 1));
export const readI32 = (r) => () => r.buf.readInt32LE(need(r, 4));
export const readF64 = (r) => () => r.buf.readDoubleLE(need(r, 8));
export const readBool = (r) => () => r.buf.readUInt8(need(r, 1)) !== 0;

export const readString = (r) => () => {
  const n = r.buf.readInt32LE(need(r, 4));
  const start = need(r, n);
  return r.buf.toString("utf8", start, start + n);
};

export const readBytes = (r) => () => {
  const hdr = r.buf.readUInt32LE(need(r, 4));
  if ((hdr >>> 31) === 1) {
    const pLen = hdr & 0x7fffffff;
    if (pLen <= 0 || pLen > 4096) {
      throw new Error(`octopurs wire invalid auto-SHM path length: ${pLen}`);
    }
    const pStart = need(r, pLen);
    const p = r.buf.toString("utf8", pStart, pStart + pLen);
    const byteLen = r.buf.readUInt32LE(need(r, 4));
    return readAndUnlinkAutoShmBuf(p, byteLen);
  }
  const n = hdr | 0;
  const start = need(r, n);
  return Buffer.from(r.buf.subarray(start, start + n));
};

export const readArrayBufferRaw = (r) => () => {
  const hdr = r.buf.readUInt32LE(need(r, 4));
  if ((hdr >>> 31) === 1) {
    const pLen = hdr & 0x7fffffff;
    if (pLen <= 0 || pLen > 4096) {
      throw new Error(`octopurs wire invalid auto-SHM path length: ${pLen}`);
    }
    const pStart = need(r, pLen);
    const p = r.buf.toString("utf8", pStart, pStart + pLen);
    const byteLen = r.buf.readUInt32LE(need(r, 4));
    const data = readAndUnlinkAutoShmBuf(p, byteLen);
    const copy = new Uint8Array(data.length);
    copy.set(data);
    return copy.buffer;
  }
  const n = hdr | 0;
  const start = need(r, n);
  const copy = new Uint8Array(n);
  copy.set(r.buf.subarray(start, start + n));
  return copy.buffer;
};

export const bytesFromUtf8 = (s) => Buffer.from(s, "utf8");
export const bytesToUtf8 = (b) => asBuf(b).toString("utf8");
export const bytesFromHex = (s) => Buffer.from(s.trim(), "hex");
export const bytesToHex = (b) => asBuf(b).toString("hex");
export const bytesLength = (b) => (b.byteLength ?? b.length);
export const bytesConcat = (a) => (b) => Buffer.concat([asBuf(a), asBuf(b)]);

let shmSeq = 1;
function octoShmDir() {
  const dir = process.env.OCTO_RUN_DIR || "/tmp/octopurs";
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

export const shmWriteImpl = (bytes) => () => {
  const buf = asBuf(bytes);
  const p = path.join(octoShmDir(), `shm-js-${process.pid}-${shmSeq++}.bin`);
  fs.writeFileSync(p, buf, { mode: 0o600 });
  return { path: p, byteLen: buf.length };
};

export const shmReadImpl = (ref) => () => {
  if (!ref || ref.byteLen <= 0) return Buffer.alloc(0);
  return fs.readFileSync(ref.path);
};

export const shmUnlinkImpl = (ref) => () => {
  if (ref && ref.path) {
    try { fs.unlinkSync(ref.path); } catch {}
  }
};

// --- Framed UDS protocol (v1) ---

function encodeFrame(reqId, opId, flags, status, payload) {
  const body = asBuf(payload);
  const frame = Buffer.allocUnsafe(12 + body.length);
  frame.writeUInt32LE(body.length, 0);
  frame.writeUInt32LE(reqId >>> 0, 4);
  frame.writeUInt16LE(opId & 0xffff, 8);
  frame.writeUInt8(flags & 0xff, 10);
  frame.writeUInt8(status & 0xff, 11);
  if (body.length > 0) body.copy(frame, 12);
  return frame;
}

const FLAG_TRACE_CTX = 0x40;

function parseW3cTraceparent(raw) {
  if (!raw) return null;
  const s = String(raw).trim().toLowerCase();
  const parts = s.split("-");
  if (parts.length !== 4) return null;
  const [ver, tid, pid, fl] = parts;
  if (!/^[0-9a-f]{2}$/.test(ver) || ver === "ff") return null;
  if (!/^[0-9a-f]{32}$/.test(tid) || /^0+$/.test(tid)) return null;
  if (!/^[0-9a-f]{16}$/.test(pid) || /^0+$/.test(pid)) return null;
  if (!/^[0-9a-f]{2}$/.test(fl)) return null;
  return { ver, tid, pid, fl };
}

function randomHexBytes(n) {
  const b = crypto.randomBytes(n);
  let allZero = true;
  for (let i = 0; i < b.length; i++) {
    if (b[i] !== 0) { allZero = false; break; }
  }
  if (allZero && b.length > 0) b[b.length - 1] = 1;
  return b.toString("hex");
}

function makeOutgoingTracePayload(baseFlags, body) {
  const curCtx = httpCtxStore.getStore();
  let tp = (curCtx && curCtx.traceparent) || "";
  let ts = (curCtx && curCtx.tracestate) || "";
  if (!tp && process.env.OCTO_TRACEPARENT) {
    tp = process.env.OCTO_TRACEPARENT.trim();
    if (!ts && process.env.OCTO_TRACESTATE) ts = process.env.OCTO_TRACESTATE.trim();
  }
  const parsed = parseW3cTraceparent(tp);
  if (!parsed) return { flags: baseFlags, body, childSpan: "" };
  const childSpan = randomHexBytes(8);
  const childTp = `00-${parsed.tid}-${childSpan}-${parsed.fl}`;
  const tpBuf = Buffer.from(childTp, "utf8");
  const tsBuf = Buffer.from(ts.slice(0, 4096), "utf8");
  const out = Buffer.allocUnsafe(4 + tpBuf.length + tsBuf.length + body.length);
  out.writeUInt16LE(tpBuf.length, 0);
  tpBuf.copy(out, 2);
  const off = 2 + tpBuf.length;
  out.writeUInt16LE(tsBuf.length, off);
  tsBuf.copy(out, off + 2);
  body.copy(out, off + 2 + tsBuf.length);
  return { flags: baseFlags | FLAG_TRACE_CTX, body: out, childSpan };
}

function unpackIncomingTracePayload(flags, payload) {
  if ((flags & FLAG_TRACE_CTX) === 0) return { flags, payload, traceCtx: null };
  const baseFlags = flags & ~FLAG_TRACE_CTX;
  if (payload.length < 4) return { flags: baseFlags, payload, traceCtx: null };
  const tpLen = payload.readUInt16LE(0);
  if (2 + tpLen + 2 > payload.length) return { flags: baseFlags, payload, traceCtx: null };
  const tp = payload.toString("utf8", 2, 2 + tpLen);
  const off = 2 + tpLen;
  const tsLen = payload.readUInt16LE(off);
  if (off + 2 + tsLen > payload.length) return { flags: baseFlags, payload, traceCtx: null };
  const ts = payload.toString("utf8", off + 2, off + 2 + tsLen);
  const body = Buffer.from(payload.subarray(off + 2 + tsLen));
  const parsed = parseW3cTraceparent(tp);
  const traceCtx = {
    method: "",
    path: "",
    authBearer: "",
    sessionCookie: "",
    userAgent: "",
    remoteAddr: "",
    traceId: parsed ? parsed.tid : "",
    traceparent: tp,
    tracestate: ts,
    clientId: "",
  };
  return { flags: baseFlags, payload: body, traceCtx };
}

const httpCtxStore = new AsyncLocalStorage();
const cancelStore = new AsyncLocalStorage();
const timeoutStore = new AsyncLocalStorage();
const EMPTY_HTTP_CTX = Object.freeze({
  method: "",
  path: "",
  authBearer: "",
  sessionCookie: "",
  userAgent: "",
  remoteAddr: "",
  traceId: "",
  traceparent: "",
  tracestate: "",
  clientId: "",
});

export const getHttpContextImpl = () => httpCtxStore.getStore() || EMPTY_HTTP_CTX;

export const newParLatch = (n) => () => ({ rem: n });
export const countDownParLatch = (l) => () => {
  l.rem -= 1;
  return l.rem === 0;
};
export const parRunTwo = (a) => (b) => () => {
  const parentTimeout = timeoutStore.getStore() || 0;
  timeoutStore.run(parentTimeout, () => a());
  timeoutStore.run(parentTimeout, () => b());
};

export const isCancelledImpl = () => {
  const flag = cancelStore.getStore();
  return Boolean(flag && flag.cancelled);
};
export const getTimeoutMs = () => timeoutStore.getStore() || 0;
export const runWithTimeoutMs = (ms) => (action) => () => {
  timeoutStore.run(ms > 0 ? ms : 0, () => action());
};
export const pushTimeoutMs = (ms) => () => {
  const prev = timeoutStore.getStore() || 0;
  timeoutStore.enterWith(ms > 0 ? ms : 0);
  return prev;
};
export const popTimeoutMs = (prev) => () => {
  timeoutStore.enterWith(prev > 0 ? prev : 0);
};

export const setBrowserAuthTokenImpl = () => () => {};
export const registerBrowserPushImpl = () => () => () => {};
export const subscribeChannelImpl = () => () => () => 0;
export const unsubscribeChannelImpl = () => () => {};

// --- Gateway Push Hub (WS + SSE) & Cross-Worker UDS Push Relay ---

let pushHubActive = false;
let pushSinkSeq = 1;
const pushSinks = new Map();
const pushUserByCid = new Map();
const pushTopicsByCid = new Map();

function registerPushSink(clientId, sendFn) {
  const id = pushSinkSeq++;
  pushSinks.set(id, { id, clientId: clientId || "", send: sendFn });
  return id;
}

function unregisterPushSink(id) {
  const removed = pushSinks.get(id);
  if (!removed) return;
  pushSinks.delete(id);
  const cid = removed.clientId;
  if (cid) {
    let hasOther = false;
    for (const s of pushSinks.values()) {
      if (s.clientId === cid) {
        hasOther = true;
        break;
      }
    }
    if (!hasOther) {
      pushUserByCid.delete(cid);
      pushTopicsByCid.delete(cid);
    }
  }
}

export const bindClientUserImpl = (uid) => () => {
  const cid = (httpCtxStore.getStore() || EMPTY_HTTP_CTX).clientId;
  if (!cid) return;
  if (!uid) pushUserByCid.delete(cid);
  else pushUserByCid.set(cid, uid);
};

export const joinClientTopicImpl = (topic) => () => {
  const cid = (httpCtxStore.getStore() || EMPTY_HTTP_CTX).clientId;
  if (!cid || !topic) return;
  let set = pushTopicsByCid.get(cid);
  if (!set) {
    set = new Set();
    pushTopicsByCid.set(cid, set);
  }
  set.add(topic);
};

export const leaveClientTopicImpl = (topic) => () => {
  const cid = (httpCtxStore.getStore() || EMPTY_HTTP_CTX).clientId;
  if (!cid || !topic) return;
  const set = pushTopicsByCid.get(cid);
  if (set) set.delete(topic);
};

function deliverPushLocal(audKind, audKey, frameKind, routeKey, payloadBuf) {
  for (const s of Array.from(pushSinks.values())) {
    let match = false;
    if (audKind === 0) match = true;
    else if (audKind === 1) match = Boolean(s.clientId && s.clientId === audKey);
    else if (audKind === 2) match = Boolean(s.clientId && pushUserByCid.get(s.clientId) === audKey);
    else if (audKind === 3) {
      const ts = pushTopicsByCid.get(s.clientId);
      match = Boolean(ts && ts.has(audKey));
    }
    if (match) {
      try {
        s.send(frameKind, routeKey, payloadBuf);
      } catch {
        pushSinks.delete(s.id);
      }
    }
  }
}

function encodePushRelayPacket(audKind, audKey, frameKind, routeKey, payloadBuf) {
  const ak = Buffer.from(audKey || "", "utf8");
  const rk = Buffer.from(routeKey || "", "utf8");
  const buf = Buffer.allocUnsafe(1 + 2 + ak.length + 1 + 2 + rk.length + 4 + payloadBuf.length);
  let off = 0;
  buf.writeUInt8(audKind & 0xff, off++);
  buf.writeUInt16LE(ak.length, off);
  off += 2;
  ak.copy(buf, off);
  off += ak.length;
  buf.writeUInt8(frameKind & 0xff, off++);
  buf.writeUInt16LE(rk.length, off);
  off += 2;
  rk.copy(buf, off);
  off += rk.length;
  buf.writeUInt32LE(payloadBuf.length, off);
  off += 4;
  payloadBuf.copy(buf, off);
  return buf;
}

function decodePushRelayPacket(buf) {
  if (buf.length < 3) return null;
  const audKind = buf.readUInt8(0);
  const audLen = buf.readUInt16LE(1);
  if (buf.length < 3 + audLen + 3) return null;
  const audKey = buf.toString("utf8", 3, 3 + audLen);
  const off2 = 3 + audLen;
  const frameKind = buf.readUInt8(off2);
  const routeLen = buf.readUInt16LE(off2 + 1);
  if (buf.length < off2 + 3 + routeLen + 4) return null;
  const routeKey = buf.toString("utf8", off2 + 3, off2 + 3 + routeLen);
  const off3 = off2 + 3 + routeLen;
  const pLen = buf.readUInt32LE(off3);
  if (buf.length < off3 + 4 + pLen) return null;
  const payload = Buffer.from(buf.subarray(off3 + 4, off3 + 4 + pLen));
  return { audKind, audKey, frameKind, routeKey, payload };
}

// --- Multi-replica Push Pub-Sub Bridge (Redis RESP2 over pure Node net) ---

const pushReplicaId = crypto.randomBytes(8).toString("hex");
let pushPubSocket = null;
let pushPubReady = false;
let pushPubQueue = [];

function parsePushBrokerUri() {
  const raw = (process.env.OCTO_PUSH_BROKER || "").trim();
  if (!raw || !raw.startsWith("redis://")) return null;
  let rest = raw.slice(8);
  let user = "";
  let pass = "";
  const at = rest.lastIndexOf("@");
  if (at >= 0) {
    const auth = rest.slice(0, at);
    rest = rest.slice(at + 1);
    const col = auth.indexOf(":");
    if (col >= 0) {
      user = auth.slice(0, col);
      pass = auth.slice(col + 1);
    } else {
      pass = auth;
    }
  }
  let channel = "";
  const sl = rest.indexOf("/");
  if (sl >= 0) {
    channel = rest.slice(sl + 1).replace(/^\/+/, "");
    rest = rest.slice(0, sl);
  }
  let host = rest;
  let port = 6379;
  const col = rest.lastIndexOf(":");
  if (col >= 0) {
    host = rest.slice(0, col) || "127.0.0.1";
    port = Number.parseInt(rest.slice(col + 1), 10) || 6379;
  }
  if (!channel) {
    const h = (process.env.OCTO_SCHEMA_HASH || "").slice(0, 12);
    channel = h ? `octo:push:${h}` : "octo:push";
  }
  return { host, port, user, pass, channel };
}

function encodeRespCmd(args) {
  let s = `*${args.length}\r\n`;
  for (const a of args) {
    const b = Buffer.from(String(a), "utf8");
    s += `$${b.length}\r\n${b.toString("utf8")}\r\n`;
  }
  return Buffer.from(s, "utf8");
}

function tryParseResp(buf, offset) {
  if (offset >= buf.length) return null;
  const crlf = buf.indexOf("\r\n", offset);
  if (crlf < 0) return null;
  const prefix = buf[offset];
  const line = buf.toString("utf8", offset + 1, crlf);
  let next = crlf + 2;
  if (prefix === 43 || prefix === 45 || prefix === 58) {
    return { val: line, next };
  }
  if (prefix === 36) {
    const len = Number.parseInt(line, 10);
    if (len < 0) return { val: "", next };
    if (buf.length < next + len + 2) return null;
    const val = buf.toString("utf8", next, next + len);
    return { val, next: next + len + 2 };
  }
  if (prefix === 42) {
    const count = Number.parseInt(line, 10);
    if (count < 0) return { val: [], next };
    const arr = [];
    for (let i = 0; i < count; i++) {
      const item = tryParseResp(buf, next);
      if (!item) return null;
      arr.push(item.val);
      next = item.next;
    }
    return { val: arr, next };
  }
  return { val: line, next };
}

function publishPushToBroker(audKind, audKey, frameKind, routeKey, payloadBuf) {
  const cfg = parsePushBrokerUri();
  if (!cfg) return;
  const pkt = encodePushRelayPacket(audKind, audKey, frameKind, routeKey, payloadBuf);
  const env = `${pushReplicaId}:${pkt.toString("base64")}`;
  const cmd = encodeRespCmd(["PUBLISH", cfg.channel, env]);

  if (pushPubSocket && pushPubReady && !pushPubSocket.destroyed) {
    try {
      pushPubSocket.write(cmd);
      return;
    } catch {
      try { pushPubSocket.destroy(); } catch {}
      pushPubSocket = null;
      pushPubReady = false;
    }
  }
  pushPubQueue.push(cmd);
  if (pushPubSocket && !pushPubSocket.destroyed) return;

  const sock = net.createConnection({ host: cfg.host, port: cfg.port });
  pushPubSocket = sock;
  pushPubReady = false;
  sock.unref();
  sock.on("connect", () => {
    if (cfg.pass) {
      sock.write(encodeRespCmd(cfg.user ? ["AUTH", cfg.user, cfg.pass] : ["AUTH", cfg.pass]));
    }
    pushPubReady = true;
    for (const q of pushPubQueue) sock.write(q);
    pushPubQueue = [];
  });
  sock.on("data", () => {});
  const reset = () => {
    if (pushPubSocket === sock) {
      pushPubSocket = null;
      pushPubReady = false;
    }
  };
  sock.on("error", reset);
  sock.on("close", reset);
}

function deliverPushAndBroadcast(audKind, audKey, frameKind, routeKey, payloadBuf) {
  deliverPushLocal(audKind, audKey, frameKind, routeKey, payloadBuf);
  publishPushToBroker(audKind, audKey, frameKind, routeKey, payloadBuf);
}

function startPushBrokerSubscriber() {
  const cfg = parsePushBrokerUri();
  if (!cfg) return () => {};
  let stopped = false;
  let activeSock = null;
  let timer = null;

  function connect() {
    if (stopped) return;
    const sock = net.createConnection({ host: cfg.host, port: cfg.port });
    activeSock = sock;
    let buf = Buffer.alloc(0);
    sock.on("connect", () => {
      if (cfg.pass) {
        sock.write(encodeRespCmd(cfg.user ? ["AUTH", cfg.user, cfg.pass] : ["AUTH", cfg.pass]));
      }
      sock.write(encodeRespCmd(["SUBSCRIBE", cfg.channel]));
    });
    sock.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      while (true) {
        const parsed = tryParseResp(buf, 0);
        if (!parsed) break;
        buf = buf.subarray(parsed.next);
        if (Array.isArray(parsed.val) && parsed.val.length >= 3 && parsed.val[0] === "message") {
          const msg = String(parsed.val[2] || "");
          const sep = msg.indexOf(":");
          if (sep > 0 && msg.slice(0, sep) !== pushReplicaId) {
            const pkt = Buffer.from(msg.slice(sep + 1), "base64");
            const dec = decodePushRelayPacket(pkt);
            if (dec) {
              deliverPushLocal(dec.audKind, dec.audKey, dec.frameKind, dec.routeKey, dec.payload);
            }
          }
        }
      }
    });
    const scheduleReconnect = () => {
      if (activeSock === sock) activeSock = null;
      if (!stopped && !timer) {
        timer = setTimeout(() => {
          timer = null;
          connect();
        }, 250);
        timer.unref();
      }
    };
    sock.on("error", () => {});
    sock.on("close", scheduleReconnect);
  }

  connect();
  return () => {
    stopped = true;
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
    if (activeSock) {
      try { activeSock.destroy(); } catch {}
      activeSock = null;
    }
    if (pushPubSocket) {
      try { pushPubSocket.destroy(); } catch {}
      pushPubSocket = null;
      pushPubReady = false;
    }
  };
}

export const browserPushImpl = (audKind) => (audKey) => (frameKind) => (routeKey) => (payload) => () => {
  const body = asBuf(payload);
  if (pushHubActive) {
    deliverPushAndBroadcast(audKind, audKey, frameKind, routeKey, body);
    return;
  }
  const ep = resolveAddr("OCTO_PUSH_ADDR", "");
  if (!ep) return;
  const sock =
    ep.kind === "tcp"
      ? net.createConnection({ host: ep.host, port: ep.port })
      : net.createConnection(ep.path);
  sock.on("error", () => {});
  sock.on("connect", () => {
    sock.end(encodePushRelayPacket(audKind, audKey, frameKind, routeKey, body));
  });
};

function startPushRelayListener() {
  const ep = resolveAddr("OCTO_PUSH_LISTEN", "");
  if (!ep) return () => {};
  if (ep.kind === "unix") {
    try { fs.unlinkSync(ep.path); } catch {}
  }
  const srv = net.createServer((socket) => {
    let buf = Buffer.alloc(0);
    socket.on("error", () => {});
    socket.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      while (true) {
        if (buf.length < 3) break;
        const audKind = buf.readUInt8(0);
        const audLen = buf.readUInt16LE(1);
        if (buf.length < 3 + audLen + 3) break;
        const audKey = buf.toString("utf8", 3, 3 + audLen);
        const off2 = 3 + audLen;
        const frameKind = buf.readUInt8(off2);
        const routeLen = buf.readUInt16LE(off2 + 1);
        if (buf.length < off2 + 3 + routeLen + 4) break;
        const routeKey = buf.toString("utf8", off2 + 3, off2 + 3 + routeLen);
        const off3 = off2 + 3 + routeLen;
        const pLen = buf.readUInt32LE(off3);
        if (buf.length < off3 + 4 + pLen) break;
        const payload = Buffer.from(buf.subarray(off3 + 4, off3 + 4 + pLen));
        buf = buf.subarray(off3 + 4 + pLen);
        deliverPushAndBroadcast(audKind, audKey, frameKind, routeKey, payload);
      }
    });
  });
  if (ep.kind === "tcp") srv.listen(ep.port, ep.host);
  else srv.listen(ep.path);
  return () => {
    try { srv.close(); } catch {}
    if (ep.kind === "unix") {
      try { fs.unlinkSync(ep.path); } catch {}
    }
  };
}

function streamWindowSize() {
  const n = Number.parseInt(process.env.OCTO_STREAM_WINDOW || "", 10);
  return Number.isFinite(n) && n > 0 ? n : 64;
}

function isAllowedCorsOrigin(origin) {
  const raw = (process.env.OCTO_CORS_ORIGINS || "").trim();
  if (!raw || !origin) return null;
  for (const item of raw.split(",")) {
    const cand = item.trim();
    if (cand === "*" || cand === origin) return origin;
  }
  return null;
}

function applyCorsHeaders(req, res) {
  const origin = String(req.headers["origin"] || "").trim();
  const allow = isAllowedCorsOrigin(origin);
  if (allow) {
    res.setHeader("Access-Control-Allow-Origin", allow);
    res.setHeader("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
    res.setHeader("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Octo-Schema-Hash, X-Octo-Trace-Id, X-Octo-Client-Id, traceparent, tracestate");
    res.setHeader("Access-Control-Expose-Headers", "X-Octo-Trace-Id, traceparent");
    res.setHeader("Access-Control-Allow-Credentials", "true");
    res.setHeader("Vary", "Origin");
  }
}

function checkCsrfOrigin(req, ctx) {
  if (!ctx.sessionCookie || ctx.authBearer) return true;
  const origin = String(req.headers["origin"] || "").trim();
  if (!origin) return true;
  const host = String(req.headers["host"] || "").trim();
  if (origin === `http://${host}` || origin === `https://${host}`) return true;
  return isAllowedCorsOrigin(origin) !== null;
}

function maxPublicFrameBytes() {
  const n = Number.parseInt(process.env.OCTO_MAX_PUBLIC_FRAME_BYTES || "", 10);
  return Number.isFinite(n) && n > 0 ? n : 4 * 1024 * 1024;
}

function parseHttpAddr(raw) {
  const addr = raw || "127.0.0.1:8080";
  const idx = addr.lastIndexOf(":");
  if (idx < 0) {
    return { host: "127.0.0.1", port: Number.parseInt(addr, 10) || 8080 };
  }
  let host = addr.slice(0, idx);
  if (host.startsWith("[") && host.endsWith("]")) {
    host = host.slice(1, -1);
  }
  const port = Number.parseInt(addr.slice(idx + 1), 10) || 8080;
  return { host: host || "0.0.0.0", port };
}

function parseCookieValue(cookieHeader, name) {
  if (!cookieHeader) return "";
  const parts = String(cookieHeader).split(";");
  for (const part of parts) {
    const eq = part.indexOf("=");
    if (eq < 0) continue;
    const k = part.slice(0, eq).trim();
    if (k === name) return part.slice(eq + 1).trim();
  }
  return "";
}

function extractHttpCtx(req, parsedUrl) {
  const auth = String(req.headers["authorization"] || "");
  let bearer = "";
  if (auth.startsWith("Bearer ")) {
    bearer = auth.slice(7).trim();
  } else {
    bearer = parsedUrl.searchParams.get("token") || "";
  }
  const remoteAddr =
    req.socket && req.socket.remoteAddress
      ? `${req.socket.remoteAddress}:${req.socket.remotePort || 0}`
      : "";
  const rawTp =
    String(req.headers["traceparent"] || "").trim() ||
    String(parsedUrl.searchParams.get("traceparent") || "").trim();
  const tracestate =
    String(req.headers["tracestate"] || "").trim() ||
    String(parsedUrl.searchParams.get("tracestate") || "").trim();
  const parsedTp = parseW3cTraceparent(rawTp);
  const w3cTid = parsedTp ? parsedTp.tid : randomHexBytes(16);
  const traceparent = `00-${w3cTid}-${randomHexBytes(8)}-${parsedTp ? parsedTp.fl : "01"}`;
  const traceId =
    String(req.headers["x-octo-trace-id"] || "").trim() ||
    String(parsedUrl.searchParams.get("trace") || "").trim() ||
    w3cTid;
  const clientId =
    String(req.headers["x-octo-client-id"] || "").trim() ||
    String(parsedUrl.searchParams.get("clientId") || "").trim();
  return {
    method: req.method || "GET",
    path: parsedUrl.pathname || "/",
    authBearer: bearer,
    sessionCookie: parseCookieValue(req.headers["cookie"], "octo_session"),
    userAgent: String(req.headers["user-agent"] || ""),
    remoteAddr,
    traceId,
    traceparent,
    tracestate,
    clientId,
  };
}

function writeWsFrame(socket, opcode, payload) {
  if (socket.destroyed) return;
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const n = body.length;
  let hdr;
  if (n < 126) {
    hdr = Buffer.allocUnsafe(2);
    hdr[0] = 0x80 | (opcode & 0x0f);
    hdr[1] = n;
  } else if (n <= 65535) {
    hdr = Buffer.allocUnsafe(4);
    hdr[0] = 0x80 | (opcode & 0x0f);
    hdr[1] = 126;
    hdr.writeUInt16BE(n, 2);
  } else {
    hdr = Buffer.allocUnsafe(10);
    hdr[0] = 0x80 | (opcode & 0x0f);
    hdr[1] = 127;
    hdr.writeBigUInt64BE(BigInt(n), 2);
  }
  socket.write(Buffer.concat([hdr, body]));
}

function staticMimeType(filePath) {
  switch (path.extname(filePath).toLowerCase()) {
    case ".html": return "text/html; charset=utf-8";
    case ".mjs":
    case ".js": return "application/javascript; charset=utf-8";
    case ".css": return "text/css; charset=utf-8";
    case ".json": return "application/json; charset=utf-8";
    case ".svg": return "image/svg+xml";
    case ".png": return "image/png";
    case ".jpg":
    case ".jpeg": return "image/jpeg";
    case ".wasm": return "application/wasm";
    case ".wgsl": return "text/plain; charset=utf-8";
    default: return "application/octet-stream";
  }
}

export const dispatchEmbeddedImpl = () => () => () => () => {
  throw new Error("dispatchEmbeddedImpl is only supported on embeddable --lib targets");
};

export const dispatchEmbeddedStreamImpl = () => () => () => () => () => {
  throw new Error("dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets");
};

export const servePublicHttpImpl = (handler) => () => {
  initAutoShmCfg();
  defaultAutoShm = false;
  const { host, port } = parseHttpAddr(process.env.OCTO_HTTP_ADDR);
  const staticDir = process.env.OCTO_STATIC_DIR || "";
  const resolvedStaticDir = staticDir ? path.resolve(staticDir) : "";
  const expectedHash = process.env.OCTO_SCHEMA_HASH || "";
  const maxBytes = maxPublicFrameBytes();

  pushHubActive = true;
  const stopRelay = startPushRelayListener();
  const stopBroker = startPushBrokerSubscriber();

  const server = http.createServer((req, res) => {
    const parsedUrl = new URL(req.url || "/", "http://localhost");
    const pathname = parsedUrl.pathname;

    if (pathname === "/healthz") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end('{"status":"ok","gateway":"js"}');
      return;
    }

    if (pathname === "/_octo/events") {
      applyCorsHeaders(req, res);
      if (req.method === "OPTIONS") {
        res.writeHead(204);
        res.end();
        return;
      }
      if (req.method !== "GET") {
        res.writeHead(405, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("method not allowed");
        return;
      }
      const ctx = extractHttpCtx(req, parsedUrl);
      res.setHeader("X-Octo-Trace-Id", ctx.traceId);
      if (ctx.traceparent) res.setHeader("traceparent", ctx.traceparent);
      if (!checkCsrfOrigin(req, ctx)) {
        res.writeHead(403, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("forbidden cross-origin cookie request (CSRF)");
        return;
      }
      if (expectedHash) {
        const got = String(req.headers["x-octo-schema-hash"] || parsedUrl.searchParams.get("schema") || "");
        if (got !== expectedHash) {
          res.writeHead(409, { "Content-Type": "text/plain; charset=utf-8" });
          res.end("schema hash mismatch");
          return;
        }
      }
      res.writeHead(200, {
        "Content-Type": "text/event-stream",
        "Cache-Control": "no-cache",
        "Connection": "keep-alive",
        "X-Accel-Buffering": "no",
      });
      res.write(": ready\n\n");
      const sinkId = registerPushSink(ctx.clientId, (frameKind, routeKey, payloadBuf) => {
        if (res.writableEnded || res.destroyed) throw new Error("sse closed");
        const tag = frameKind === 1 ? "c" : "p";
        const b64 = payloadBuf.toString("base64");
        res.write(`event: octo\ndata: ${tag}:${routeKey}:${b64}\n\n`);
      });
      const pingTimer = setInterval(() => {
        if (!res.writableEnded && !res.destroyed) res.write(": ping\n\n");
      }, 25000);
      req.on("close", () => {
        clearInterval(pingTimer);
        unregisterPushSink(sinkId);
      });
      return;
    }

    if (pathname.startsWith("/_octo/")) {
      applyCorsHeaders(req, res);
      if (req.method === "OPTIONS") {
        res.writeHead(204);
        res.end();
        return;
      }
      if (req.method !== "POST") {
        res.writeHead(405, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("method not allowed");
        return;
      }
      const preCtx = extractHttpCtx(req, parsedUrl);
      res.setHeader("X-Octo-Trace-Id", preCtx.traceId);
      if (preCtx.traceparent) res.setHeader("traceparent", preCtx.traceparent);
      if (!checkCsrfOrigin(req, preCtx)) {
        res.writeHead(403, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("forbidden cross-origin cookie request (CSRF)");
        return;
      }
      if (expectedHash) {
        const got = String(req.headers["x-octo-schema-hash"] || "");
        if (got !== expectedHash) {
          res.writeHead(409, { "Content-Type": "text/plain; charset=utf-8" });
          res.end(`schema hash mismatch: got ${got} expected ${expectedHash}`);
          return;
        }
      }
      const opStr = pathname.slice("/_octo/".length);
      if (!/^\d+$/.test(opStr)) {
        res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("invalid public endpoint opId");
        return;
      }
      const opId = Number.parseInt(opStr, 10);
      if (!Number.isSafeInteger(opId) || opId <= 0) {
        res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("invalid public endpoint opId");
        return;
      }

      const contentLen = Number.parseInt(String(req.headers["content-length"] || ""), 10);
      if (Number.isFinite(contentLen) && contentLen > maxBytes) {
        res.writeHead(413, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("payload exceeds OCTO_MAX_PUBLIC_FRAME_BYTES");
        req.resume();
        return;
      }

      const chunks = [];
      let total = 0;
      let tooLarge = false;
      req.on("data", (chunk) => {
        if (tooLarge) return;
        total += chunk.length;
        if (total > maxBytes) {
          tooLarge = true;
          if (!res.writableEnded) {
            res.writeHead(413, { "Content-Type": "text/plain; charset=utf-8" });
            res.end("payload exceeds OCTO_MAX_PUBLIC_FRAME_BYTES");
          }
          req.resume();
          return;
        }
        chunks.push(chunk);
      });

      req.on("end", () => {
        if (tooLarge || res.writableEnded) return;
        const body = Buffer.concat(chunks, total);
        const ctx = preCtx;
        const cancelState = { cancelled: false };
        res.on("close", () => {
          if (!res.writableEnded) cancelState.cancelled = true;
        });

        let replied = false;
        const responder = {
          ok(outBytes) {
            if (replied || res.writableEnded || cancelState.cancelled) return;
            replied = true;
            const out = Buffer.isBuffer(outBytes) ? outBytes : Buffer.from(outBytes);
            res.writeHead(200, { "Content-Type": "application/octet-stream" });
            res.end(out);
          },
          err(msg) {
            if (replied || res.writableEnded || cancelState.cancelled) return;
            replied = true;
            res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
            res.end(String(msg));
          },
          chunk() {},
          end() {},
        };

        httpCtxStore.run(ctx, () => {
          timeoutStore.run(0, () => {
            cancelStore.run(cancelState, () => {
              try {
                handler(opId)(body)(responder)();
              } catch (e) {
                responder.err(`invalid binary payload: ${e && e.message ? e.message : String(e)}`);
              }
            });
          });
        });
      });
      return;
    }

    if (resolvedStaticDir) {
      let decodedPath;
      try {
        decodedPath = decodeURIComponent(pathname);
      } catch {
        res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("bad path");
        return;
      }
      const rel = decodedPath === "/" ? "index.html" : decodedPath.replace(/^\/+/, "");
      const candidate = path.resolve(resolvedStaticDir, rel);
      const insideRoot =
        candidate === resolvedStaticDir ||
        candidate.startsWith(resolvedStaticDir + path.sep);
      if (insideRoot) {
        try {
          const st = fs.statSync(candidate);
          if (st.isFile()) {
            res.writeHead(200, { "Content-Type": staticMimeType(candidate) });
            fs.createReadStream(candidate).pipe(res);
            return;
          }
        } catch {}
      }
    }

    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
    res.end("not found");
  });

  server.on("upgrade", (req, socket, head) => {
    const parsedUrl = new URL(req.url || "/", "http://localhost");
    if (parsedUrl.pathname !== "/_octo/ws") {
      socket.write("HTTP/1.1 404 Not Found\r\n\r\n");
      socket.destroy();
      return;
    }
    const ctx = extractHttpCtx(req, parsedUrl);
    if (!checkCsrfOrigin(req, ctx)) {
      socket.write("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n\r\nforbidden cross-origin cookie request (CSRF)");
      socket.destroy();
      return;
    }
    if (expectedHash) {
      const got = parsedUrl.searchParams.get("schema") || "";
      if (got !== expectedHash) {
        socket.write("HTTP/1.1 409 Conflict\r\nContent-Type: text/plain\r\n\r\nschema hash mismatch");
        socket.destroy();
        return;
      }
    }
    const key = String(req.headers["sec-websocket-key"] || "");
    if (!key) {
      socket.write("HTTP/1.1 400 Bad Request\r\n\r\nmissing Sec-WebSocket-Key");
      socket.destroy();
      return;
    }
    const accept = crypto
      .createHash("sha1")
      .update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      .digest("base64");
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\n" +
        "Upgrade: websocket\r\n" +
        "Connection: Upgrade\r\n" +
        `Sec-WebSocket-Accept: ${accept}\r\n\r\n`
    );

    let wsBuf = head && head.length > 0 ? Buffer.from(head) : Buffer.alloc(0);

    const wsSinkId = registerPushSink(ctx.clientId, (frameKind, routeKey, payloadBuf) => {
      if (socket.destroyed) throw new Error("ws closed");
      if (frameKind === 0) {
        const pid = Number.parseInt(routeKey, 10) || 0;
        writeWsFrame(socket, 0x02, encodeFrame(0, pid, 7, 0, payloadBuf));
      } else {
        const rk = Buffer.from(routeKey, "utf8");
        const body = Buffer.allocUnsafe(2 + rk.length + payloadBuf.length);
        body.writeUInt16LE(rk.length, 0);
        rk.copy(body, 2);
        payloadBuf.copy(body, 2 + rk.length);
        writeWsFrame(socket, 0x02, encodeFrame(0, 0, 8, 0, body));
      }
    });
    socket.on("close", () => unregisterPushSink(wsSinkId));

    function processWsBuf() {
      while (wsBuf.length >= 2) {
        const b0 = wsBuf[0];
        const b1 = wsBuf[1];
        const opcode = b0 & 0x0f;
        const masked = (b1 & 0x80) !== 0;
        let payloadLen = b1 & 0x7f;
        let offset = 2;
        if (payloadLen === 126) {
          if (wsBuf.length < 4) return;
          payloadLen = wsBuf.readUInt16BE(2);
          offset = 4;
        } else if (payloadLen === 127) {
          if (wsBuf.length < 10) return;
          const bigLen = wsBuf.readBigUInt64BE(2);
          if (bigLen > BigInt(maxBytes)) {
            socket.destroy();
            return;
          }
          payloadLen = Number(bigLen);
          offset = 10;
        }
        if (payloadLen > maxBytes) {
          socket.destroy();
          return;
        }
        const maskLen = masked ? 4 : 0;
        if (wsBuf.length < offset + maskLen + payloadLen) return;

        let payload = Buffer.from(wsBuf.subarray(offset + maskLen, offset + maskLen + payloadLen));
        if (masked) {
          const maskKey = wsBuf.subarray(offset, offset + 4);
          for (let i = 0; i < payload.length; i++) {
            payload[i] ^= maskKey[i & 3];
          }
        }
        wsBuf = wsBuf.subarray(offset + maskLen + payloadLen);

        if (opcode === 0x08) {
          socket.end();
          return;
        }
        if (opcode === 0x09) {
          writeWsFrame(socket, 0x0a, payload);
          continue;
        }
        if (opcode !== 0x02 || payload.length < 12) {
          continue;
        }
        const pLen = payload.readUInt32LE(0);
        const reqId = payload.readUInt32LE(4);
        const opId = payload.readUInt16LE(8);
        if (12 + pLen > payload.length) continue;
        const body = Buffer.from(payload.subarray(12, 12 + pLen));

        let replied = false;
        const responder = {
          ok(outBytes) {
            if (replied) return;
            replied = true;
            writeWsFrame(socket, 0x02, encodeFrame(reqId, opId, 0, 0, outBytes));
          },
          err(msg) {
            if (replied) return;
            replied = true;
            writeWsFrame(socket, 0x02, encodeFrame(reqId, opId, 0, 1, Buffer.from(String(msg), "utf8")));
          },
          chunk(chunkBytes) {
            if (replied) return;
            writeWsFrame(socket, 0x02, encodeFrame(reqId, opId, 1, 0, chunkBytes));
          },
          end() {
            if (replied) return;
            replied = true;
            writeWsFrame(socket, 0x02, encodeFrame(reqId, opId, 2, 0, Buffer.alloc(0)));
          },
        };

        httpCtxStore.run(ctx, () => {
          timeoutStore.run(0, () => {
            try {
              handler(opId)(body)(responder)();
            } catch (e) {
              responder.err(`decode error: ${e && e.message ? e.message : String(e)}`);
            }
          });
        });
      }
    }

    socket.on("data", (chunk) => {
      wsBuf = Buffer.concat([wsBuf, chunk]);
      processWsBuf();
    });
    socket.on("error", () => {});
    if (wsBuf.length > 0) processWsBuf();
  });

  server.listen(port, host, () => {
    process.stderr.write(`[js] public HTTP/WS gateway listening on http://${host}:${port}\n`);
  });

  const cleanup = () => {
    stopBroker();
    stopRelay();
    server.close();
    runShutdownHooks();
    process.exit(0);
  };
  process.on("SIGTERM", cleanup);
  process.on("SIGINT", cleanup);
};

export const replyOk = (responder) => (payload) => () => {
  responder.ok(payload);
};

export const replyErr = (responder) => (msg) => () => {
  responder.err(msg);
};

export const sendStreamChunk = (responder) => (payload) => () => {
  responder.chunk(payload);
};

export const sendStreamEnd = (responder) => () => {
  responder.end();
};

const peers = new Map();
let reqSeq = 1;
const shutdownHooks = [];

export const registerShutdownHook = (fn) => () => {
  shutdownHooks.push(fn);
};

function runShutdownHooks() {
  for (let i = shutdownHooks.length - 1; i >= 0; i--) {
    try {
      shutdownHooks[i]();
    } catch {}
  }
  shutdownHooks.length = 0;
}

function resolveAddr(primaryEnv, legacyEnv) {
  const v = process.env[primaryEnv] || (legacyEnv ? process.env[legacyEnv] : "") || "";
  if (!v) return null;
  if (v.startsWith("tcp://")) {
    const rest = v.slice(6);
    const idx = rest.lastIndexOf(":");
    if (idx < 0) return null;
    const host = rest.slice(0, idx) || "127.0.0.1";
    const port = Number.parseInt(rest.slice(idx + 1), 10);
    return { kind: "tcp", host, port };
  }
  const path = v.startsWith("unix://") ? v.slice(7) : v;
  return { kind: "unix", path };
}

function getOrConnectPeer(target) {
  const existing = peers.get(target);
  if (existing && !existing.closed) return existing;

  const upper = target.toUpperCase();
  const endpoint = resolveAddr(`OCTO_ADDR_${upper}`, `OCTO_SOCK_${upper}`);
  if (!endpoint) {
    return null;
  }

  const peer = {
    socket: null,
    ready: false,
    closed: false,
    buf: Buffer.alloc(0),
    pending: new Map(),
    queued: [],
    handshakeDone: false,
  };

  const socket =
    endpoint.kind === "tcp"
      ? net.createConnection({ host: endpoint.host, port: endpoint.port })
      : net.createConnection(endpoint.path);
  peer.socket = socket;

  const hash = Buffer.from(process.env.OCTO_SCHEMA_HASH || "", "utf8");
  const hs = Buffer.allocUnsafe(7 + hash.length);
  hs.write("OCTO", 0, 4, "ascii");
  hs.writeUInt8(1, 4);
  hs.writeUInt16LE(hash.length, 5);
  hash.copy(hs, 7);

  socket.on("connect", () => {
    socket.write(hs);
  });

  function failAll(msg) {
    peer.closed = true;
    peers.delete(target);
    for (const q of peer.queued) q.onErr(msg)();
    peer.queued = [];
    for (const p of peer.pending.values()) p.onErr(msg)();
    peer.pending.clear();
  }

  socket.on("error", (err) => failAll(err.message));
  socket.on("close", () => {
    if (!peer.closed) failAll(`UDS peer ${target} closed`);
  });

  socket.on("data", (chunk) => {
    peer.buf = Buffer.concat([peer.buf, chunk]);
    if (!peer.handshakeDone) {
      if (peer.buf.length < 1) return;
      const st = peer.buf.readUInt8(0);
      if (st === 0) {
        peer.buf = peer.buf.subarray(1);
        peer.handshakeDone = true;
        peer.ready = true;
        for (const q of peer.queued) {
          if (q.isForget) {
            socket.write(encodeFrame(q.reqId, q.opId, q.wireFlags ?? 6, 0, q.payload));
            q.onDone()();
          } else {
            peer.pending.set(q.reqId, q);
            socket.write(encodeFrame(q.reqId, q.opId, q.wireFlags ?? 0, 0, q.payload));
          }
        }
        peer.queued = [];
        syncPeerRef(peer);
      } else {
        if (peer.buf.length < 3) return;
        const mLen = peer.buf.readUInt16LE(1);
        if (peer.buf.length < 3 + mLen) return;
        const msg = peer.buf.toString("utf8", 3, 3 + mLen);
        failAll(`octopurs handshake rejected: ${msg}`);
        socket.destroy();
        return;
      }
    }

    while (peer.buf.length >= 12) {
      const pLen = peer.buf.readUInt32LE(0);
      if (peer.buf.length < 12 + pLen) break;
      const reqId = peer.buf.readUInt32LE(4);
      const flags = peer.buf.readUInt8(10);
      const status = peer.buf.readUInt8(11);
      const payload = Buffer.from(peer.buf.subarray(12, 12 + pLen));
      peer.buf = peer.buf.subarray(12 + pLen);

      const entry = peer.pending.get(reqId);
      if (entry) {
        if (flags === 1 && status === 0 && entry.onChunk) {
          entry.chunks = (entry.chunks || 0) + 1;
          entry.outBytes = (entry.outBytes || 0) + payload.length;
          entry.onChunk(payload)();
          entry.unacked = (entry.unacked || 0) + 1;
          const refillAt = Math.max(1, Math.floor(streamWindowSize() / 2));
          if (entry.unacked >= refillAt && !peer.closed) {
            const cbuf = Buffer.allocUnsafe(4);
            cbuf.writeUInt32LE(entry.unacked >>> 0, 0);
            socket.write(encodeFrame(reqId, entry.opId, 5, 0, cbuf));
            entry.unacked = 0;
          }
          continue;
        }
        peer.pending.delete(reqId);
        const self = process.env.OCTO_SELF || "js";
        const ms = Number(process.hrtime.bigint() - entry.startNs) / 1e6;
        const okStatus = status === 0 && flags !== 3 ? "ok" : "error";
        emitRpcMetric(self, target, entry.opId, okStatus, ms);
        if (process.env.OCTO_TRACE === "1") {
          const tracePart = entry.traceId
            ? (entry.childSpan ? ` trace=${entry.traceId} span=${entry.childSpan}` : ` trace=${entry.traceId}`)
            : (entry.childSpan ? ` span=${entry.childSpan}` : "");
          const abPart = entry.autoShmBytes > 0 ? ` [auto-shm=${entry.autoShmBytes}B]` : "";
          if (entry.onChunk) {
            process.stderr.write(
              `[ipc] ${self} -> ${target}#${entry.opId} (${entry.site})${tracePart}${abPart} stream chunks=${entry.chunks || 0} in=${entry.inBytes}B out=${entry.outBytes || 0}B ${ms.toFixed(2)}ms\n`
            );
          } else {
            process.stderr.write(
              `[ipc] ${self} -> ${target}#${entry.opId} (${entry.site})${tracePart}${abPart} in=${entry.inBytes}B out=${payload.length}B ${ms.toFixed(2)}ms\n`
            );
          }
        }
        if (status !== 0 || flags === 3) {
          entry.onErr(payload.toString("utf8"))();
        } else if (entry.onDone) {
          entry.onDone()();
        } else {
          entry.onOk(payload)();
        }
        syncPeerRef(peer);
      }
    }
  });

  peers.set(target, peer);
  return peer;
}

let metricsUdpSock = null;
let metricsUdpTarget = null;
function emitRpcMetric(from, to, opId, status, ms) {
  const addr = process.env.OCTO_METRICS_UDP || "";
  if (!addr) return;
  if (!metricsUdpTarget) {
    const idx = addr.lastIndexOf(":");
    if (idx <= 0) return;
    metricsUdpTarget = { host: addr.slice(0, idx), port: Number.parseInt(addr.slice(idx + 1), 10) };
    metricsUdpSock = dgram.createSocket("udp4");
    metricsUdpSock.unref();
  }
  if (metricsUdpSock && metricsUdpTarget.port > 0) {
    const line = `${from} ${to} ${opId} ${status} ${ms.toFixed(4)}\n`;
    try { metricsUdpSock.send(line, metricsUdpTarget.port, metricsUdpTarget.host); } catch {}
  }
}

function syncPeerRef(peer) {
  if (!peer || peer.closed || !peer.socket) return;
  if (peer.pending.size > 0 || peer.queued.length > 0) peer.socket.ref();
  else peer.socket.unref();
}

function callTimeoutMs() {
  const v = Number.parseInt(process.env.OCTO_CALL_TIMEOUT_MS || "", 10);
  const base = Number.isFinite(v) && v > 0 ? v : 30000;
  const scoped = timeoutStore.getStore() || 0;
  return scoped > 0 && scoped < base ? scoped : base;
}

export const callUdsImpl = (target) => (opId) => (site) => (payload) => (onErr) => (onOk) => () => {
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const timeoutMs = callTimeoutMs();
  const deadlineMs = Date.now() + timeoutMs;
  const curCtx = httpCtxStore.getStore();
  const traceId = curCtx && curCtx.traceId ? curCtx.traceId : "";
  const autoShmBytes = lastAutoShmBytes;
  lastAutoShmBytes = 0;
  const wrapped = makeOutgoingTracePayload(0, body);
  const boundOnErr = AsyncResource.bind((msg) => onErr(msg)());
  const boundOnOk = AsyncResource.bind((res) => onOk(res)());

  function attempt(retryLeft) {
    const remMs = deadlineMs - Date.now();
    if (remMs <= 0) {
      boundOnErr(`octopurs RPC timeout (${timeoutMs}ms) calling ${target}#${opId} (${site})`);
      return;
    }
    const peer = getOrConnectPeer(target);
    if (!peer) {
      boundOnErr(`missing OCTO_ADDR_${target.toUpperCase()} for target ${target}`);
      return;
    }
    const reqId = reqSeq++;
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      peer.pending.delete(reqId);
      peer.queued = peer.queued.filter((q) => q.reqId !== reqId);
      if (peer.ready && !peer.closed) {
        peer.socket.write(encodeFrame(reqId, opId, 4, 0, Buffer.alloc(0)));
      }
      boundOnErr(`octopurs RPC timeout (${timeoutMs}ms) calling ${target}#${opId} (${site})`);
      syncPeerRef(peer);
    }, remMs);

    const entry = {
      reqId,
      opId,
      site,
      traceId,
      childSpan: wrapped.childSpan,
      autoShmBytes,
      wireFlags: wrapped.flags,
      payload: wrapped.body,
      inBytes: body.length,
      startNs: process.hrtime.bigint(),
      onErr: (msg) => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (
          retryLeft > 0 &&
          !String(msg).includes("handshake rejected:") &&
          (peer.closed ||
            String(msg).includes("closed") ||
            String(msg).includes("ENOENT") ||
            String(msg).includes("ECONN") ||
            String(msg).includes("EPIPE"))
        ) {
          const delay = Math.min(250, 50 * (9 - retryLeft));
          const leftMs = deadlineMs - Date.now();
          if (leftMs <= 0) {
            boundOnErr(`octopurs RPC timeout (${timeoutMs}ms) calling ${target}#${opId} (${site})`);
            return;
          }
          setTimeout(() => attempt(retryLeft - 1), Math.min(delay, leftMs));
          return;
        }
        boundOnErr(msg);
      },
      onOk: (res) => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        boundOnOk(res);
      },
    };
    if (peer.ready) {
      peer.pending.set(reqId, entry);
      syncPeerRef(peer);
      peer.socket.write(encodeFrame(reqId, opId, wrapped.flags, 0, wrapped.body));
    } else {
      peer.queued.push(entry);
      syncPeerRef(peer);
    }
  }

  attempt(8);
};

export const callForgetUdsImpl = (target) => (opId) => (site) => (payload) => (onErr) => (onDone) => () => {
  const body = asBuf(payload);
  lastAutoShmBytes = 0;
  const curCtx = httpCtxStore.getStore();
  const traceId = curCtx && curCtx.traceId ? curCtx.traceId : "";
  const wrapped = makeOutgoingTracePayload(6, body);
  const startNs = process.hrtime.bigint();
  const boundOnErr = AsyncResource.bind((msg) => onErr(msg)());
  const boundOnDone = AsyncResource.bind(() => onDone()());

  function attempt(retryLeft) {
    const peer = getOrConnectPeer(target);
    if (!peer) {
      boundOnErr(`missing OCTO_ADDR_${target.toUpperCase()} for target ${target}`);
      return;
    }
    const reqId = reqSeq++;
    const traceDone = () => {
      const self = process.env.OCTO_SELF || "js";
      const ms = Number(process.hrtime.bigint() - startNs) / 1e6;
      emitRpcMetric(self, target, opId, "ok", ms);
      if (process.env.OCTO_TRACE === "1") {
        const tracePart = traceId
          ? (wrapped.childSpan ? ` trace=${traceId} span=${wrapped.childSpan}` : ` trace=${traceId}`)
          : (wrapped.childSpan ? ` span=${wrapped.childSpan}` : "");
        process.stderr.write(`[ipc] ${self} -> ${target}#${opId} (${site})${tracePart} forget in=${body.length}B\n`);
      }
      boundOnDone();
    };
    if (peer.ready) {
      peer.socket.write(encodeFrame(reqId, opId, wrapped.flags, 0, wrapped.body));
      traceDone();
    } else {
      peer.queued.push({
        reqId,
        opId,
        site,
        isForget: true,
        wireFlags: wrapped.flags,
        payload: wrapped.body,
        onErr: (msg) => () => {
          if (retryLeft > 0 && !String(msg).includes("handshake rejected:")) {
            const delay = Math.min(250, 50 * (9 - retryLeft));
            setTimeout(() => attempt(retryLeft - 1), delay);
            return;
          }
          boundOnErr(msg);
        },
        onDone: () => traceDone,
      });
      syncPeerRef(peer);
    }
  }

  attempt(8);
};

export const callStreamUdsImpl =
  (target) => (opId) => (site) => (payload) => (onChunk) => (onErr) => (onDone) => () => {
    const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
    const autoShmBytes = lastAutoShmBytes;
    lastAutoShmBytes = 0;
    const timeoutMs = callTimeoutMs();
    const curCtx = httpCtxStore.getStore();
    const traceId = curCtx && curCtx.traceId ? curCtx.traceId : "";
    const wrapped = makeOutgoingTracePayload(0, body);
    const boundOnChunk = AsyncResource.bind((c) => onChunk(c)());
    const boundOnErr = AsyncResource.bind((e) => onErr(e)());
    const boundOnDone = AsyncResource.bind(() => onDone()());
    const peer = getOrConnectPeer(target);
    if (!peer) {
      boundOnErr(`missing OCTO_ADDR_${target.toUpperCase()} for target ${target}`);
      return;
    }
    const reqId = reqSeq++;
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      peer.pending.delete(reqId);
      peer.queued = peer.queued.filter((q) => q.reqId !== reqId);
      if (peer.ready && !peer.closed) {
        peer.socket.write(encodeFrame(reqId, opId, 4, 0, Buffer.alloc(0)));
      }
      boundOnErr(`octopurs stream timeout (${timeoutMs}ms) calling ${target}#${opId} (${site})`);
      syncPeerRef(peer);
    }, timeoutMs);
    const entry = {
      reqId,
      opId,
      site,
      traceId,
      childSpan: wrapped.childSpan,
      autoShmBytes,
      wireFlags: wrapped.flags,
      payload: wrapped.body,
      inBytes: body.length,
      chunks: 0,
      outBytes: 0,
      startNs: process.hrtime.bigint(),
      onChunk: (c) => () => {
        if (!settled) boundOnChunk(c);
      },
      onErr: (e) => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        boundOnErr(e);
      },
      onDone: () => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        boundOnDone();
      },
    };
    if (peer.ready) {
      peer.pending.set(reqId, entry);
      syncPeerRef(peer);
      peer.socket.write(encodeFrame(reqId, opId, wrapped.flags, 0, wrapped.body));
    } else {
      peer.queued.push(entry);
      syncPeerRef(peer);
    }
  };

export const serveUdsImpl = (handler) => () => {
  const endpoint = resolveAddr("OCTO_LISTEN", "OCTO_LISTEN_SOCK");
  if (!endpoint) {
    throw new Error("OCTO_LISTEN is not set");
  }
  initAutoShmCfg();
  defaultAutoShm = endpoint.kind === "unix" && autoShmThreshold > 0 && autoShmRunDirSet;
  if (endpoint.kind === "unix") {
    try {
      fs.unlinkSync(endpoint.path);
    } catch {}
  }

  const expectedHash = process.env.OCTO_SCHEMA_HASH || "";
  const maxRequests = Math.max(0, Number.parseInt(process.env.OCTO_MAX_REQUESTS || "0", 10) || 0);
  const maxMemMb = Math.max(0, Number.parseInt(process.env.OCTO_MAX_MEMORY_MB || "0", 10) || 0);
  const maxMemBytes = maxMemMb > 0 ? maxMemMb * 1024 * 1024 : 0;
  let handledCount = 0;
  let inFlight = 0;
  let recycling = false;
  let cleanedUp = false;
  const openSockets = new Set();

  const cleanup = () => {
    if (cleanedUp) return;
    cleanedUp = true;
    try { server.close(); } catch {}
    for (const s of openSockets) {
      try { s.end(); } catch {}
    }
    runShutdownHooks();
    if (endpoint.kind === "unix") {
      try {
        fs.unlinkSync(endpoint.path);
      } catch {}
    }
    process.exit(0);
  };

  function maybeFinishRecycle() {
    if (recycling && inFlight <= 0) {
      setImmediate(() => {
        if (inFlight <= 0) cleanup();
      });
    }
  }

  function onRequestDone(opId) {
    if (inFlight > 0) inFlight -= 1;
    if (opId !== 0) {
      handledCount += 1;
      if (
        !recycling &&
        ((maxRequests > 0 && handledCount >= maxRequests) ||
          (maxMemBytes > 0 && process.memoryUsage.rss() >= maxMemBytes))
      ) {
        recycling = true;
        try { server.close(); } catch {}
      }
    }
    maybeFinishRecycle();
  }

  const server = net.createServer((socket) => {
    openSockets.add(socket);
    let buf = Buffer.alloc(0);
    let handshakeDone = false;
    const activeReqs = new Map();
    const safeWrite = (frame, cb) => {
      if (!socket.destroyed && socket.writable) {
        try {
          if (cb) {
            socket.write(frame, cb);
          } else {
            socket.write(frame);
          }
          return;
        } catch {}
      }
      if (cb) cb();
    };

    socket.on("error", () => {
      for (const st of activeReqs.values()) st.cancelled = true;
      activeReqs.clear();
    });

    socket.on("close", () => {
      openSockets.delete(socket);
      for (const st of activeReqs.values()) st.cancelled = true;
      activeReqs.clear();
    });

    socket.on("data", (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (!handshakeDone) {
        if (buf.length < 7) return;
        const magic = buf.toString("ascii", 0, 4);
        const ver = buf.readUInt8(4);
        const hLen = buf.readUInt16LE(5);
        if (buf.length < 7 + hLen) return;
        const hash = buf.toString("utf8", 7, 7 + hLen);
        buf = buf.subarray(7 + hLen);

        if (magic !== "OCTO" || ver !== 1) {
          const msg = Buffer.from("invalid protocol magic or version", "utf8");
          const resp = Buffer.allocUnsafe(3 + msg.length);
          resp.writeUInt8(1, 0);
          resp.writeUInt16LE(msg.length, 1);
          msg.copy(resp, 3);
          socket.end(resp);
          return;
        }
        if (expectedHash && hash !== expectedHash) {
          const msg = Buffer.from(`schema hash mismatch: got ${hash} expected ${expectedHash}`, "utf8");
          const resp = Buffer.allocUnsafe(3 + msg.length);
          resp.writeUInt8(1, 0);
          resp.writeUInt16LE(msg.length, 1);
          msg.copy(resp, 3);
          socket.end(resp);
          return;
        }
        handshakeDone = true;
        socket.write(Buffer.from([0]));
      }

      while (buf.length >= 12) {
        const pLen = buf.readUInt32LE(0);
        if (buf.length < 12 + pLen) break;
        const reqId = buf.readUInt32LE(4);
        const opId = buf.readUInt16LE(8);
        const rawFlags = buf.readUInt8(10);
        const rawPayload = Buffer.from(buf.subarray(12, 12 + pLen));
        buf = buf.subarray(12 + pLen);

        const { flags, payload, traceCtx } = unpackIncomingTracePayload(rawFlags, rawPayload);

        if (flags === 4) {
          const st = activeReqs.get(reqId);
          if (st) {
            st.cancelled = true;
            st.pendingChunks.length = 0;
            activeReqs.delete(reqId);
          }
          continue;
        }
        if (flags === 5) {
          const st = activeReqs.get(reqId);
          if (st && payload.length >= 4) {
            const credit = payload.readUInt32LE(0);
            st.credits += credit;
            st.flushChunks();
          }
          continue;
        }
        if (flags === 7) {
          safeWrite(encodeFrame(0, 0, 7, 1, Buffer.from("uds-only", "utf8")));
          continue;
        }

        const runInCtx = (fn) => (traceCtx ? httpCtxStore.run(traceCtx, fn) : fn());

        if (flags === 6) {
          // Fire-and-forget request: invoke asynchronously with a no-op responder.
          inFlight += 1;
          const noopResponder = { ok() {}, err() {}, chunk() {}, end() {} };
          runInCtx(() => {
            timeoutStore.run(0, () => {
              try {
                handler(opId)(payload)(noopResponder)();
              } catch {}
            });
          });
          onRequestDone(opId);
          continue;
        }

        inFlight += 1;
        let doneNotified = false;
        const notifyDone = () => {
          if (doneNotified) return;
          doneNotified = true;
          onRequestDone(opId);
        };

        const cancelState = {
          cancelled: false,
          credits: streamWindowSize(),
          pendingChunks: [],
          ended: false,
          flushChunks() {
            while (!this.cancelled && this.credits > 0 && this.pendingChunks.length > 0) {
              const nextChunk = this.pendingChunks.shift();
              this.credits -= 1;
              safeWrite(encodeFrame(reqId, opId, 1, 0, nextChunk));
            }
            if (!this.cancelled && this.ended && this.pendingChunks.length === 0) {
              safeWrite(encodeFrame(reqId, opId, 2, 0, Buffer.alloc(0)));
              activeReqs.delete(reqId);
              notifyDone();
            }
          },
        };
        activeReqs.set(reqId, cancelState);

        let replied = false;
        const responder = {
          ok(outBytes) {
            if (replied || cancelState.cancelled) {
              notifyDone();
              return;
            }
            replied = true;
            activeReqs.delete(reqId);
            safeWrite(encodeFrame(reqId, opId, 0, 0, outBytes), () => notifyDone());
          },
          err(msg) {
            if (replied || cancelState.cancelled) {
              notifyDone();
              return;
            }
            replied = true;
            activeReqs.delete(reqId);
            safeWrite(encodeFrame(reqId, opId, 0, 1, Buffer.from(String(msg), "utf8")), () => notifyDone());
          },
          chunk(chunkBytes) {
            if (replied || cancelState.cancelled) return;
            const copy = Buffer.isBuffer(chunkBytes) ? chunkBytes : Buffer.from(chunkBytes);
            if (cancelState.credits > 0 && cancelState.pendingChunks.length === 0) {
              cancelState.credits -= 1;
              safeWrite(encodeFrame(reqId, opId, 1, 0, copy));
            } else {
              cancelState.pendingChunks.push(copy);
            }
          },
          end() {
            if (replied || cancelState.cancelled) {
              notifyDone();
              return;
            }
            replied = true;
            cancelState.ended = true;
            cancelState.flushChunks();
          },
        };

        runInCtx(() => {
          timeoutStore.run(0, () => {
            cancelStore.run(cancelState, () => {
              try {
                handler(opId)(payload)(responder)();
              } catch (e) {
                responder.err(e && e.message ? e.message : String(e));
              }
            });
          });
        });
      }
    });
  });

  if (endpoint.kind === "tcp") {
    server.listen(endpoint.port, endpoint.host);
  } else {
    server.listen(endpoint.path);
  }

  process.on("SIGTERM", cleanup);
  process.on("SIGINT", cleanup);
};
