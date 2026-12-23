import net from "node:net";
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

export const writeBytes = (w) => (bytes) => () => {
  const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
  const hdr = Buffer.allocUnsafe(4);
  hdr.writeInt32LE(buf.length, 0);
  pushBuf(w, hdr);
  if (buf.length > 0) pushBuf(w, buf);
};

export const writeArrayBufferRaw = (w) => (ab) => () => {
  const buf =
    ab instanceof ArrayBuffer
      ? Buffer.from(ab)
      : ArrayBuffer.isView(ab)
        ? Buffer.from(ab.buffer, ab.byteOffset, ab.byteLength)
        : Buffer.from(ab);
  const hdr = Buffer.allocUnsafe(4);
  hdr.writeInt32LE(buf.length, 0);
  pushBuf(w, hdr);
  if (buf.length > 0) pushBuf(w, buf);
};

export const newReader = (bytes) => () => ({
  buf: Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes),
  pos: 0,
  depth: 0,
});

function need(r, n) {
  if (n < 0 || r.pos + n > r.buf.length) {
    throw new Error(`omnipurs wire EOF: need ${n} bytes at ${r.pos}/${r.buf.length}`);
  }
  const start = r.pos;
  r.pos += n;
  return start;
}

export const readerEnterDepth = (r) => () => {
  r.depth += 1;
  if (r.depth > 64) throw new Error("omnipurs wire max recursion depth exceeded (64)");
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
  const n = r.buf.readInt32LE(need(r, 4));
  const start = need(r, n);
  return Buffer.from(r.buf.subarray(start, start + n));
};

export const readArrayBufferRaw = (r) => () => {
  const n = r.buf.readInt32LE(need(r, 4));
  const start = need(r, n);
  const copy = new Uint8Array(n);
  copy.set(r.buf.subarray(start, start + n));
  return copy.buffer;
};

export const bytesFromUtf8 = (s) => Buffer.from(s, "utf8");
export const bytesToUtf8 = (b) => (Buffer.isBuffer(b) ? b : Buffer.from(b)).toString("utf8");
export const bytesFromHex = (s) => Buffer.from(s.trim(), "hex");
export const bytesToHex = (b) => (Buffer.isBuffer(b) ? b : Buffer.from(b)).toString("hex");
export const bytesLength = (b) => b.length;
export const bytesConcat = (a) => (b) => Buffer.concat([Buffer.from(a), Buffer.from(b)]);

let shmSeq = 1;
function omniShmDir() {
  const dir = process.env.OMNI_RUN_DIR || "/tmp/omnipurs";
  fs.mkdirSync(dir, { recursive: true });
  return dir;
}

export const shmWriteImpl = (bytes) => () => {
  const buf = Buffer.isBuffer(bytes) ? bytes : Buffer.from(bytes);
  const p = path.join(omniShmDir(), `shm-js-${process.pid}-${shmSeq++}.bin`);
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
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const frame = Buffer.allocUnsafe(12 + body.length);
  frame.writeUInt32LE(body.length, 0);
  frame.writeUInt32LE(reqId >>> 0, 4);
  frame.writeUInt16LE(opId & 0xffff, 8);
  frame.writeUInt8(flags & 0xff, 10);
  frame.writeUInt8(status & 0xff, 11);
  if (body.length > 0) body.copy(frame, 12);
  return frame;
}

export const getHttpContextImpl = () => ({
  method: "",
  path: "",
  authBearer: "",
  sessionCookie: "",
  userAgent: "",
  remoteAddr: "",
});

export const setBrowserAuthTokenImpl = () => () => {};

export const servePublicHttpImpl = () => () => {
  throw new Error("servePublicHttpImpl is served by Go or Rust gateway targets");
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
  const endpoint = resolveAddr(`OMNI_ADDR_${upper}`, `OMNI_SOCK_${upper}`);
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

  const hash = Buffer.from(process.env.OMNI_SCHEMA_HASH || "", "utf8");
  const hs = Buffer.allocUnsafe(7 + hash.length);
  hs.write("OMNI", 0, 4, "ascii");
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
          peer.pending.set(q.reqId, q);
          socket.write(encodeFrame(q.reqId, q.opId, 0, 0, q.payload));
        }
        peer.queued = [];
      } else {
        if (peer.buf.length < 3) return;
        const mLen = peer.buf.readUInt16LE(1);
        if (peer.buf.length < 3 + mLen) return;
        const msg = peer.buf.toString("utf8", 3, 3 + mLen);
        failAll(`omnipurs handshake rejected: ${msg}`);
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
          continue;
        }
        peer.pending.delete(reqId);
        if (process.env.OMNI_TRACE === "1") {
          const self = process.env.OMNI_SELF || "js";
          const ms = Number(process.hrtime.bigint() - entry.startNs) / 1e6;
          if (entry.onChunk) {
            process.stderr.write(
              `[ipc] ${self} -> ${target}#${entry.opId} (${entry.site}) stream chunks=${entry.chunks || 0} in=${entry.inBytes}B out=${entry.outBytes || 0}B ${ms.toFixed(2)}ms\n`
            );
          } else {
            process.stderr.write(
              `[ipc] ${self} -> ${target}#${entry.opId} (${entry.site}) in=${entry.inBytes}B out=${payload.length}B ${ms.toFixed(2)}ms\n`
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
      }
    }
  });

  peers.set(target, peer);
  return peer;
}

function callTimeoutMs() {
  const v = Number.parseInt(process.env.OMNI_CALL_TIMEOUT_MS || "", 10);
  return Number.isFinite(v) && v > 0 ? v : 30000;
}

export const callUdsImpl = (target) => (opId) => (site) => (payload) => (onErr) => (onOk) => () => {
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const timeoutMs = callTimeoutMs();

  function attempt(retryLeft) {
    const peer = getOrConnectPeer(target);
    if (!peer) {
      onErr(`missing OMNI_ADDR_${target.toUpperCase()} for target ${target}`)();
      return;
    }
    const reqId = reqSeq++;
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      peer.pending.delete(reqId);
      peer.queued = peer.queued.filter((q) => q.reqId !== reqId);
      onErr(`omnipurs RPC timeout (${timeoutMs}ms) calling ${target}#${opId} (${site})`)();
    }, timeoutMs);

    const entry = {
      reqId,
      opId,
      site,
      payload: body,
      inBytes: body.length,
      startNs: process.hrtime.bigint(),
      onErr: (msg) => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (retryLeft > 0 && (peer.closed || String(msg).includes("closed") || String(msg).includes("ECONN") || String(msg).includes("EPIPE"))) {
          setTimeout(() => attempt(retryLeft - 1), 30 * (3 - retryLeft));
          return;
        }
        onErr(msg)();
      },
      onOk: (res) => () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        onOk(res)();
      },
    };
    if (peer.ready) {
      peer.pending.set(reqId, entry);
      peer.socket.write(encodeFrame(reqId, opId, 0, 0, body));
    } else {
      peer.queued.push(entry);
    }
  }

  attempt(2);
};

export const callStreamUdsImpl =
  (target) => (opId) => (site) => (payload) => (onChunk) => (onErr) => (onDone) => () => {
    const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
    const peer = getOrConnectPeer(target);
    if (!peer) {
      onErr(`missing OMNI_ADDR_${target.toUpperCase()} for target ${target}`)();
      return;
    }
    const reqId = reqSeq++;
    const entry = {
      reqId,
      opId,
      site,
      payload: body,
      inBytes: body.length,
      chunks: 0,
      outBytes: 0,
      startNs: process.hrtime.bigint(),
      onChunk,
      onErr,
      onDone,
    };
    if (peer.ready) {
      peer.pending.set(reqId, entry);
      peer.socket.write(encodeFrame(reqId, opId, 0, 0, body));
    } else {
      peer.queued.push(entry);
    }
  };

export const serveUdsImpl = (handler) => () => {
  const endpoint = resolveAddr("OMNI_LISTEN", "OMNI_LISTEN_SOCK");
  if (!endpoint) {
    throw new Error("OMNI_LISTEN is not set");
  }
  if (endpoint.kind === "unix") {
    try {
      fs.unlinkSync(endpoint.path);
    } catch {}
  }

  const expectedHash = process.env.OMNI_SCHEMA_HASH || "";

  const server = net.createServer((socket) => {
    let buf = Buffer.alloc(0);
    let handshakeDone = false;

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

        if (magic !== "OMNI" || ver !== 1) {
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
        const payload = Buffer.from(buf.subarray(12, 12 + pLen));
        buf = buf.subarray(12 + pLen);

        let replied = false;
        const responder = {
          ok(outBytes) {
            if (replied) return;
            replied = true;
            socket.write(encodeFrame(reqId, opId, 0, 0, outBytes));
          },
          err(msg) {
            if (replied) return;
            replied = true;
            socket.write(encodeFrame(reqId, opId, 0, 1, Buffer.from(String(msg), "utf8")));
          },
          chunk(chunkBytes) {
            if (replied) return;
            socket.write(encodeFrame(reqId, opId, 1, 0, chunkBytes));
          },
          end() {
            if (replied) return;
            replied = true;
            socket.write(encodeFrame(reqId, opId, 2, 0, Buffer.alloc(0)));
          },
        };

        try {
          handler(opId)(payload)(responder)();
        } catch (e) {
          responder.err(e && e.message ? e.message : String(e));
        }
      }
    });
  });

  if (endpoint.kind === "tcp") {
    server.listen(endpoint.port, endpoint.host);
  } else {
    server.listen(endpoint.path);
  }

  const cleanup = () => {
    server.close();
    runShutdownHooks();
    if (endpoint.kind === "unix") {
      try {
        fs.unlinkSync(endpoint.path);
      } catch {}
    }
    process.exit(0);
  };
  process.on("SIGTERM", cleanup);
  process.on("SIGINT", cleanup);
};
