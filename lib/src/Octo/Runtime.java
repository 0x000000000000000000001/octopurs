package ffi.Octo;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.SocketAddress;
import java.net.StandardProtocolFamily;
import java.net.StandardSocketOptions;
import java.net.UnixDomainSocketAddress;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.DatagramChannel;
import java.nio.channels.SelectionKey;
import java.nio.channels.Selector;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ConcurrentLinkedDeque;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;
import java.util.concurrent.locks.Condition;
import java.util.concurrent.locks.ReentrantLock;
import java.util.function.Function;
import java.util.function.Supplier;

/**
 * Standalone zero-leak Java 17+ / 21+ runtime for the octopurs v1 binary wire protocol.
 *
 * Implements:
 * - Handshake ("OCTO" + v1 + u16 LE hashLen + OCTO_SCHEMA_HASH -> 0x00 / 0x01 + u16 LE msgLen + msg)
 * - 12-byte little-endian multiplexed framing (u32 payload_len, u32 req_id, u16 op_id, u8 flags, u8 status)
 * - Unix Domain Sockets (JDK 16+ StandardProtocolFamily.UNIX) and TCP (INET)
 * - Virtual Threads on JDK 21+ with automatic fallback to cached daemon thread pool on JDK 17
 * - Unary RPCs, fire-and-forget (0x06), credited streaming (0x01/0x02/0x03/0x05), cancellation (0x04),
 *   W3C OpenTelemetry traceparent propagation (0x40), transparent auto-SHM bytes (0x80000000),
 *   and thread-safe Octo.Resource warm singleton + handle registry.
 */
public final class Runtime {
    private static final byte[] MAGIC = new byte[] { 'O', 'C', 'T', 'O' };
    private static final byte PROTO_VERSION = 1;
    private static final int FRAME_HEADER_BYTES = 12;

    private static final int FLAG_UNARY = 0x00;
    private static final int FLAG_STREAM_CHUNK = 0x01;
    private static final int FLAG_STREAM_END = 0x02;
    private static final int FLAG_STREAM_ERR = 0x03;
    private static final int FLAG_CANCEL = 0x04;
    private static final int FLAG_STREAM_CREDIT = 0x05;
    private static final int FLAG_FORGET = 0x06;
    private static final int FLAG_SHM_NEGOTIATE = 0x07;
    private static final int FLAG_TRACE_CTX = 0x40;

    private static final int AUTO_SHM_FLAG_BIT = 0x80000000;
    private static final int MAX_WIRE_DEPTH = 64;
    private static final int MAX_POOL_PER_TARGET = 16;

    private static final ExecutorService WORKER_EXECUTOR;
    private static final boolean VIRTUAL_THREADS_ACTIVE;

    private static final AtomicInteger SEQ = new AtomicInteger(0);
    private static final SecureRandom RNG = new SecureRandom();
    private static final List<Runnable> SHUTDOWN_HOOKS = new ArrayList<>();
    private static final Object HOOKS_LOCK = new Object();

    private static final ConcurrentHashMap<String, ConcurrentLinkedDeque<SocketChannel>> PEER_POOL =
        new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<String, Boolean> TARGET_UNIX_CACHE =
        new ConcurrentHashMap<>();

    private static final ConcurrentHashMap<String, NamedResourceEntry> NAMED_RESOURCES =
        new ConcurrentHashMap<>();
    private static final ConcurrentHashMap<String, ConcurrentHashMap<Integer, HandleEntry>> HANDLE_POOLS =
        new ConcurrentHashMap<>();
    private static final AtomicInteger NEXT_HANDLE_ID = new AtomicInteger(1);

    private static final AtomicReference<ActiveServer> ACTIVE_SERVER = new AtomicReference<>(null);

    private static final Object METRICS_LOCK = new Object();
    private static volatile boolean metricsInit = false;
    private static volatile DatagramChannel metricsChannel = null;
    private static volatile InetSocketAddress metricsAddr = null;

    private static volatile boolean autoShmInit = false;
    private static volatile int autoShmThreshold = 65536;
    private static volatile boolean autoShmRunDirSet = false;
    private static volatile boolean defaultAutoShm = false;

    private static final ThreadLocal<RequestContext> REQUEST_CTX = new ThreadLocal<>();

    static {
        ExecutorService exec = null;
        boolean virtualActive = false;
        if (java.lang.Runtime.version().feature() >= 21) {
            try {
                java.lang.reflect.Method factory =
                    Executors.class.getMethod("newVirtualThreadPerTaskExecutor");
                exec = (ExecutorService) factory.invoke(null);
                virtualActive = true;
            } catch (Throwable ignored) {
                exec = null;
                virtualActive = false;
            }
        }
        if (exec == null) {
            AtomicInteger threadIdx = new AtomicInteger(1);
            exec = Executors.newCachedThreadPool(runnable -> {
                Thread t = new Thread(runnable, "octo-java-worker-" + threadIdx.getAndIncrement());
                t.setDaemon(true);
                return t;
            });
        }
        WORKER_EXECUTOR = exec;
        VIRTUAL_THREADS_ACTIVE = virtualActive;

        java.lang.Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            ActiveServer srv = ACTIVE_SERVER.get();
            if (srv != null) {
                srv.requestStop();
            }
            runShutdownHooks();
        }, "octo-java-shutdown"));
    }

    private Runtime() {}

    public static boolean isUsingVirtualThreads() {
        return VIRTUAL_THREADS_ACTIVE;
    }

    public static String executorMode() {
        return VIRTUAL_THREADS_ACTIVE ? "virtual-threads" : "cached-thread-pool";
    }

    public static void requestShutdown() {
        ActiveServer srv = ACTIVE_SERVER.get();
        if (srv != null) {
            srv.requestStop();
        }
    }

    // -------------------------------------------------------------------
    // Internal callback helpers (zero compiler-runtime imports)
    // -------------------------------------------------------------------

    @SuppressWarnings("unchecked")
    private static Object call1(Object fn, Object arg) {
        return ((Function<Object, Object>) fn).apply(arg);
    }

    private static Object runEff(Object eff) {
        if (eff instanceof Supplier<?> sup) {
            return sup.get();
        }
        if (eff instanceof Function<?, ?> fn) {
            return call1(fn, null);
        }
        return eff;
    }

    private static RequestContext currentCtx() {
        RequestContext ctx = REQUEST_CTX.get();
        if (ctx == null) {
            ctx = new RequestContext();
            REQUEST_CTX.set(ctx);
        }
        return ctx;
    }

    private static String envOr(String key, String fallback) {
        String prop = System.getProperty(key);
        if (prop != null && !prop.isEmpty()) return prop;
        String val = System.getenv(key);
        return (val != null && !val.isEmpty()) ? val : fallback;
    }

    private static int nextSeq() {
        int v = SEQ.incrementAndGet();
        return v == 0 ? SEQ.incrementAndGet() : v;
    }

    private static byte[] toBytes(Object obj) {
        if (obj == null) return new byte[0];
        if (obj instanceof byte[] arr) return arr;
        if (obj instanceof ByteBuffer bb) {
            ByteBuffer dup = bb.slice();
            byte[] out = new byte[dup.remaining()];
            dup.get(out);
            return out;
        }
        if (obj instanceof String s) return s.getBytes(StandardCharsets.UTF_8);
        throw new IllegalArgumentException("Expected byte[] for Octo.Bytes, got: " + obj.getClass().getName());
    }

    // -------------------------------------------------------------------
    // RequestContext, Auto-SHM & Trace Context
    // -------------------------------------------------------------------

    private static final class RequestContext {
        Map<String, Object> httpCtx;
        AtomicBoolean cancelFlag;
        int timeoutMs;
        Boolean autoShmOverride;
        long lastAutoShmBytes;

        RequestContext copyForChild() {
            RequestContext child = new RequestContext();
            child.httpCtx = this.httpCtx;
            child.cancelFlag = this.cancelFlag;
            child.timeoutMs = this.timeoutMs;
            child.autoShmOverride = this.autoShmOverride;
            child.lastAutoShmBytes = 0L;
            return child;
        }
    }

    private static void initAutoShmCfg() {
        if (autoShmInit) return;
        String raw = envOr("OCTO_SHM_AUTO_BYTES", "").trim();
        if (!raw.isEmpty()) {
            try {
                int parsed = Integer.parseInt(raw);
                autoShmThreshold = parsed > 0 ? parsed : 0;
            } catch (NumberFormatException ignored) {
                autoShmThreshold = 65536;
            }
        } else {
            autoShmThreshold = 65536;
        }
        autoShmRunDirSet = !envOr("OCTO_RUN_DIR", "").isEmpty();
        defaultAutoShm = autoShmThreshold > 0 && autoShmRunDirSet;
        autoShmInit = true;
    }

    private static Path octoShmDir() throws IOException {
        Path dir = Path.of(envOr("OCTO_RUN_DIR", "/tmp/octopurs"));
        Files.createDirectories(dir);
        return dir;
    }

    private static boolean isAutoShmAllowed() {
        initAutoShmCfg();
        if (autoShmThreshold <= 0 || !autoShmRunDirSet) return false;
        RequestContext ctx = REQUEST_CTX.get();
        Boolean ov = ctx == null ? null : ctx.autoShmOverride;
        return ov == null ? defaultAutoShm : ov;
    }

    private static boolean targetIsLocalUnix(String target) {
        if (target == null || target.isEmpty()) return false;
        return TARGET_UNIX_CACHE.computeIfAbsent(target, t -> {
            String upper = t.toUpperCase(java.util.Locale.ROOT);
            Endpoint ep = parseOctoAddr("OCTO_ADDR_" + upper, "OCTO_SOCK_" + upper);
            return ep != null && ep.isUnix;
        });
    }

    public static boolean pushAutoShmForTarget(String target) {
        initAutoShmCfg();
        if (autoShmThreshold <= 0 || !autoShmRunDirSet) return false;
        RequestContext ctx = currentCtx();
        boolean prev = ctx.autoShmOverride == null ? defaultAutoShm : ctx.autoShmOverride;
        boolean want = targetIsLocalUnix(target);
        ctx.autoShmOverride = (want == defaultAutoShm) ? null : want;
        return prev;
    }

    public static void popAutoShm(boolean prev) {
        initAutoShmCfg();
        if (autoShmThreshold <= 0 || !autoShmRunDirSet) return;
        RequestContext ctx = currentCtx();
        ctx.autoShmOverride = (prev == defaultAutoShm) ? null : prev;
    }

    private static boolean isValidAutoShmPath(String rawPath) {
        if (rawPath == null || rawPath.isEmpty() || rawPath.contains("..")) return false;
        try {
            Path clean = Path.of(rawPath).normalize();
            Path expectedDir = octoShmDir().normalize();
            Path parent = clean.getParent();
            if (parent == null || !parent.equals(expectedDir)) return false;
            Path fileName = clean.getFileName();
            if (fileName == null) return false;
            String base = fileName.toString();
            return base.startsWith("octo-abuf-") && base.endsWith(".shm");
        } catch (Exception ignored) {
            return false;
        }
    }

    private static String writeAutoShmFile(byte[] raw) {
        try {
            Path dir = octoShmDir();
            long pid = ProcessHandle.current().pid();
            Path path = dir.resolve("octo-abuf-java-" + pid + "-" + nextSeq() + ".shm");
            Files.write(path, raw, StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING);
            try {
                Files.setPosixFilePermissions(path, PosixFilePermissions.fromString("rw-------"));
            } catch (UnsupportedOperationException | IOException ignored) {
                // Non-POSIX filesystem fallback.
            }
            return path.toString();
        } catch (IOException ignored) {
            return null;
        }
    }

    private static byte[] readAndUnlinkAutoShmFile(String rawPath, int byteLen) {
        if (!isValidAutoShmPath(rawPath)) {
            throw new IllegalStateException("octopurs wire invalid auto-SHM path: " + rawPath);
        }
        Path path = Path.of(rawPath);
        try {
            if (byteLen == 0) return new byte[0];
            byte[] data = Files.readAllBytes(path);
            if (data.length != byteLen) {
                throw new IllegalStateException(
                    "octopurs auto-SHM size mismatch " + rawPath + ": got " + data.length + " want " + byteLen
                );
            }
            return data;
        } catch (IOException e) {
            throw new RuntimeException("octopurs auto-SHM read failed: " + rawPath, e);
        } finally {
            try {
                Files.deleteIfExists(path);
            } catch (IOException ignored) {
                // Best-effort unlink.
            }
        }
    }

    // -------------------------------------------------------------------
    // Binary Writer / Reader (exact Octo.Wire little-endian layout)
    // -------------------------------------------------------------------

    public static final class OctoWriter {
        private byte[] buf = new byte[256];
        private int len = 0;

        private void ensure(int extra) {
            int need = len + extra;
            if (need <= buf.length) return;
            int nextCap = Math.max(buf.length << 1, need);
            buf = Arrays.copyOf(buf, nextCap);
        }

        void writeU8(int v) {
            ensure(1);
            buf[len++] = (byte) (v & 0xFF);
        }

        void writeU16(int v) {
            ensure(2);
            buf[len++] = (byte) (v & 0xFF);
            buf[len++] = (byte) ((v >>> 8) & 0xFF);
        }

        void writeI32(int v) {
            ensure(4);
            buf[len++] = (byte) (v & 0xFF);
            buf[len++] = (byte) ((v >>> 8) & 0xFF);
            buf[len++] = (byte) ((v >>> 16) & 0xFF);
            buf[len++] = (byte) ((v >>> 24) & 0xFF);
        }

        void writeF64(double v) {
            long bits = Double.doubleToRawLongBits(v);
            ensure(8);
            for (int i = 0; i < 8; i++) {
                buf[len++] = (byte) ((bits >>> (i * 8)) & 0xFFL);
            }
        }

        void writeRaw(byte[] raw) {
            if (raw.length == 0) return;
            ensure(raw.length);
            System.arraycopy(raw, 0, buf, len, raw.length);
            len += raw.length;
        }

        byte[] finish() {
            return Arrays.copyOf(buf, len);
        }
    }

    public static final class OctoReader {
        private final byte[] buf;
        private int pos = 0;
        private int depth = 0;

        OctoReader(byte[] data) {
            this.buf = data;
        }

        private void need(int n) {
            if (n < 0 || pos + n > buf.length) {
                throw new IllegalStateException(
                    "octopurs wire EOF: need " + n + " bytes at " + pos + "/" + buf.length
                );
            }
        }

        int readU8() {
            need(1);
            return buf[pos++] & 0xFF;
        }

        int readI32() {
            need(4);
            int b0 = buf[pos++] & 0xFF;
            int b1 = buf[pos++] & 0xFF;
            int b2 = buf[pos++] & 0xFF;
            int b3 = buf[pos++] & 0xFF;
            return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24);
        }

        double readF64() {
            need(8);
            long bits = 0L;
            for (int i = 0; i < 8; i++) {
                bits |= ((long) (buf[pos++] & 0xFF)) << (i * 8);
            }
            return Double.longBitsToDouble(bits);
        }

        byte[] take(int n) {
            need(n);
            byte[] slice = Arrays.copyOfRange(buf, pos, pos + n);
            pos += n;
            return slice;
        }

        void enterDepth() {
            depth++;
            if (depth > MAX_WIRE_DEPTH) {
                throw new IllegalStateException("octopurs wire max recursion depth exceeded (64)");
            }
        }

        void leaveDepth() {
            if (depth > 0) depth--;
        }
    }

    public static OctoWriter newWriter() {
        return new OctoWriter();
    }

    public static byte[] finishWriter(OctoWriter w) {
        return w.finish();
    }

    public static void writeU8(OctoWriter w, int v) {
        w.writeU8(v);
    }

    public static void writeI32(OctoWriter w, int v) {
        w.writeI32(v);
    }

    public static void writeF64(OctoWriter w, double v) {
        w.writeF64(v);
    }

    public static void writeBool(OctoWriter w, boolean v) {
        w.writeU8(v ? 1 : 0);
    }

    public static void writeString(OctoWriter w, String s) {
        byte[] raw = s.getBytes(StandardCharsets.UTF_8);
        w.writeI32(raw.length);
        w.writeRaw(raw);
    }

    public static void writeBytes(OctoWriter w, Object b) {
        byte[] raw = toBytes(b);
        int n = raw.length;
        initAutoShmCfg();
        if (autoShmThreshold > 0 && n >= autoShmThreshold && isAutoShmAllowed()) {
            String shmPath = writeAutoShmFile(raw);
            if (shmPath != null) {
                byte[] pathBytes = shmPath.getBytes(StandardCharsets.UTF_8);
                if (pathBytes.length > 0 && pathBytes.length <= 4096) {
                    w.writeI32(AUTO_SHM_FLAG_BIT | pathBytes.length);
                    w.writeRaw(pathBytes);
                    w.writeI32(n);
                    if ("1".equals(envOr("OCTO_TRACE", ""))) {
                        currentCtx().lastAutoShmBytes += n;
                    }
                    return;
                }
            }
        }
        w.writeI32(n);
        w.writeRaw(raw);
    }

    public static void writeArrayBufferRaw(OctoWriter w, Object b) {
        writeBytes(w, b);
    }

    public static OctoReader newReader(Object b) {
        return new OctoReader(toBytes(b));
    }

    public static void readerEnterDepth(OctoReader r) {
        r.enterDepth();
    }

    public static void readerLeaveDepth(OctoReader r) {
        r.leaveDepth();
    }

    public static int readU8(OctoReader r) {
        return r.readU8();
    }

    public static int readI32(OctoReader r) {
        return r.readI32();
    }

    public static double readF64(OctoReader r) {
        return r.readF64();
    }

    public static boolean readBool(OctoReader r) {
        return r.readU8() != 0;
    }

    public static String readString(OctoReader r) {
        int n = r.readI32();
        if (n < 0) throw new IllegalStateException("octopurs negative string length: " + n);
        return new String(r.take(n), StandardCharsets.UTF_8);
    }

    public static byte[] readBytes(OctoReader r) {
        int hdr = r.readI32();
        if ((hdr & AUTO_SHM_FLAG_BIT) != 0) {
            int pLen = hdr & 0x7FFFFFFF;
            if (pLen <= 0 || pLen > 4096) {
                throw new IllegalStateException("octopurs invalid auto-SHM path length: " + pLen);
            }
            String path = new String(r.take(pLen), StandardCharsets.UTF_8);
            int bLen = r.readI32();
            if (bLen < 0) {
                throw new IllegalStateException("octopurs invalid auto-SHM byte length: " + bLen);
            }
            return readAndUnlinkAutoShmFile(path, bLen);
        }
        if (hdr < 0) throw new IllegalStateException("octopurs negative bytes length: " + hdr);
        return r.take(hdr);
    }

    public static byte[] readArrayBufferRaw(OctoReader r) {
        return readBytes(r);
    }

    // -------------------------------------------------------------------
    // Bytes helpers (pure static methods: eligible for ForeignDirectCalls)
    // -------------------------------------------------------------------

    public static byte[] bytesFromUtf8(String s) {
        return s.getBytes(StandardCharsets.UTF_8);
    }

    public static String bytesToUtf8(Object b) {
        return new String(toBytes(b), StandardCharsets.UTF_8);
    }

    public static byte[] bytesFromHex(String s) {
        String clean = s.trim();
        int n = clean.length() & ~1;
        byte[] out = new byte[n / 2];
        for (int i = 0; i < n; i += 2) {
            int hi = Character.digit(clean.charAt(i), 16);
            int lo = Character.digit(clean.charAt(i + 1), 16);
            if (hi < 0 || lo < 0) {
                throw new IllegalArgumentException("Invalid hex character in bytesFromHex");
            }
            out[i / 2] = (byte) ((hi << 4) | lo);
        }
        return out;
    }

    public static String bytesToHex(Object b) {
        byte[] raw = toBytes(b);
        char[] hex = "0123456789abcdef".toCharArray();
        char[] out = new char[raw.length * 2];
        for (int i = 0; i < raw.length; i++) {
            int v = raw[i] & 0xFF;
            out[i * 2] = hex[v >>> 4];
            out[i * 2 + 1] = hex[v & 0x0F];
        }
        return new String(out);
    }

    public static int bytesLength(Object b) {
        return toBytes(b).length;
    }

    public static byte[] bytesConcat(Object a, Object b) {
        byte[] ba = toBytes(a);
        byte[] bb = toBytes(b);
        byte[] out = Arrays.copyOf(ba, ba.length + bb.length);
        System.arraycopy(bb, 0, out, ba.length, bb.length);
        return out;
    }

    // -------------------------------------------------------------------
    // Octo.Shm file-backed shared buffers
    // -------------------------------------------------------------------

    public static Map<String, Object> shmWriteImpl(Object b) {
        byte[] raw = toBytes(b);
        try {
            Path dir = octoShmDir();
            long pid = ProcessHandle.current().pid();
            Path path = dir.resolve("shm-java-" + pid + "-" + nextSeq() + ".bin");
            Files.write(path, raw, StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING);
            Map<String, Object> ref = new LinkedHashMap<>();
            ref.put("path", path.toString());
            ref.put("byteLen", raw.length);
            return ref;
        } catch (IOException e) {
            throw new RuntimeException("octopurs shmWrite failed", e);
        }
    }

    public static byte[] shmReadImpl(Object refObj) {
        Map<?, ?> ref = (Map<?, ?>) refObj;
        int byteLen = ((Number) ref.get("byteLen")).intValue();
        if (byteLen <= 0) return new byte[0];
        String path = (String) ref.get("path");
        try {
            byte[] all = Files.readAllBytes(Path.of(path));
            return all.length == byteLen ? all : Arrays.copyOf(all, byteLen);
        } catch (IOException e) {
            throw new RuntimeException("octopurs shmRead failed: " + path, e);
        }
    }

    public static void shmUnlinkImpl(Object refObj) {
        Map<?, ?> ref = (Map<?, ?>) refObj;
        Object p = ref.get("path");
        if (p instanceof String s && !s.isEmpty()) {
            try {
                Files.deleteIfExists(Path.of(s));
            } catch (IOException ignored) {
                // Best-effort unlink.
            }
        }
    }

    // -------------------------------------------------------------------
    // W3C Trace Context, HttpContext, Push Relay & Shutdown Hooks
    // -------------------------------------------------------------------

    private static boolean isLowerHex(String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            boolean ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            if (!ok) return false;
        }
        return true;
    }

    private static boolean isAllZero(String s) {
        for (int i = 0; i < s.length(); i++) {
            if (s.charAt(i) != '0') return false;
        }
        return true;
    }

    private static String[] parseW3cTraceparent(String raw) {
        if (raw == null || raw.isEmpty()) return null;
        String[] parts = raw.trim().toLowerCase(java.util.Locale.ROOT).split("-");
        if (parts.length != 4) return null;
        String ver = parts[0], tid = parts[1], pid = parts[2], fl = parts[3];
        if (ver.length() != 2 || "ff".equals(ver) || !isLowerHex(ver)) return null;
        if (tid.length() != 32 || !isLowerHex(tid) || isAllZero(tid)) return null;
        if (pid.length() != 16 || !isLowerHex(pid) || isAllZero(pid)) return null;
        if (fl.length() != 2 || !isLowerHex(fl)) return null;
        return parts;
    }

    private static String randomHexBytes(int count) {
        byte[] b = new byte[count];
        RNG.nextBytes(b);
        boolean allZero = true;
        for (byte x : b) {
            if (x != 0) {
                allZero = false;
                break;
            }
        }
        if (allZero && count > 0) b[count - 1] = 1;
        return bytesToHex(b);
    }

    private static final class TracePayload {
        final int flags;
        final byte[] payload;
        final String childSpan;
        final Map<String, Object> httpCtx;

        TracePayload(int flags, byte[] payload, String childSpan, Map<String, Object> httpCtx) {
            this.flags = flags;
            this.payload = payload;
            this.childSpan = childSpan;
            this.httpCtx = httpCtx;
        }
    }

    private static Map<String, Object> emptyHttpContext() {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("method", "");
        map.put("path", "");
        map.put("authBearer", "");
        map.put("sessionCookie", "");
        map.put("userAgent", "");
        map.put("remoteAddr", "");
        map.put("traceId", "");
        map.put("traceparent", "");
        map.put("tracestate", "");
        map.put("clientId", "");
        return map;
    }

    private static TracePayload makeOutgoingTracePayload(int baseFlags, byte[] payload) {
        RequestContext ctx = REQUEST_CTX.get();
        Map<String, Object> http = ctx == null ? null : ctx.httpCtx;
        String tp = (http != null && http.get("traceparent") instanceof String s && !s.isEmpty())
            ? s
            : envOr("OCTO_TRACEPARENT", "").trim();
        String ts = (http != null && http.get("tracestate") instanceof String s && !s.isEmpty())
            ? s
            : (!tp.isEmpty() ? envOr("OCTO_TRACESTATE", "").trim() : "");
        String[] parsed = parseW3cTraceparent(tp);
        if (parsed == null) {
            return new TracePayload(baseFlags, payload, "", http);
        }
        String tid = parsed[1];
        String fl = parsed[3];
        String childSpan = randomHexBytes(8);
        byte[] childTp = ("00-" + tid + "-" + childSpan + "-" + fl).getBytes(StandardCharsets.UTF_8);
        byte[] tsBytes = ts.getBytes(StandardCharsets.UTF_8);
        if (tsBytes.length > 4096) tsBytes = Arrays.copyOf(tsBytes, 4096);
        ByteBuffer out = ByteBuffer.allocate(2 + childTp.length + 2 + tsBytes.length + payload.length)
            .order(ByteOrder.LITTLE_ENDIAN);
        out.putShort((short) childTp.length);
        out.put(childTp);
        out.putShort((short) tsBytes.length);
        out.put(tsBytes);
        out.put(payload);
        return new TracePayload(baseFlags | FLAG_TRACE_CTX, out.array(), childSpan, http);
    }

    private static TracePayload unpackIncomingTracePayload(int flags, byte[] payload) {
        if ((flags & FLAG_TRACE_CTX) == 0) {
            return new TracePayload(flags, payload, "", null);
        }
        int baseFlags = flags & (~FLAG_TRACE_CTX);
        if (payload.length < 4) {
            return new TracePayload(baseFlags, payload, "", null);
        }
        ByteBuffer bb = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN);
        int tpLen = bb.getShort(0) & 0xFFFF;
        if (2 + tpLen + 2 > payload.length) {
            return new TracePayload(baseFlags, payload, "", null);
        }
        String tp = new String(payload, 2, tpLen, StandardCharsets.UTF_8);
        int off = 2 + tpLen;
        int tsLen = bb.getShort(off) & 0xFFFF;
        if (off + 2 + tsLen > payload.length) {
            return new TracePayload(baseFlags, payload, "", null);
        }
        String ts = new String(payload, off + 2, tsLen, StandardCharsets.UTF_8);
        byte[] body = Arrays.copyOfRange(payload, off + 2 + tsLen, payload.length);
        String[] parsed = parseW3cTraceparent(tp);
        String tid = parsed != null ? parsed[1] : "";
        Map<String, Object> http = emptyHttpContext();
        http.put("traceId", tid);
        http.put("traceparent", tp);
        http.put("tracestate", ts);
        return new TracePayload(baseFlags, body, "", http);
    }

    public static Map<String, Object> getHttpContextImpl() {
        RequestContext ctx = REQUEST_CTX.get();
        if (ctx != null && ctx.httpCtx != null) {
            return Collections.unmodifiableMap(ctx.httpCtx);
        }
        return emptyHttpContext();
    }

    public static void setBrowserAuthTokenImpl(String ignored) {}
    public static void bindClientUserImpl(String ignored) {}
    public static void joinClientTopicImpl(String ignored) {}
    public static void leaveClientTopicImpl(String ignored) {}
    public static void registerBrowserPushImpl(int ignoredPushId, Object ignoredHandler) {}
    public static int subscribeChannelImpl(String ignoredChannel, Object ignoredHandler) { return 0; }
    public static void unsubscribeChannelImpl(int ignoredSubId) {}

    public static void browserPushImpl(int audKind, String audKey, int frameKind, String routeKey, Object payload) {
        Endpoint ep = parseOctoAddr("OCTO_PUSH_ADDR", "");
        if (ep == null) return;
        byte[] ak = audKey.getBytes(StandardCharsets.UTF_8);
        byte[] rk = routeKey.getBytes(StandardCharsets.UTF_8);
        byte[] pl = toBytes(payload);
        ByteBuffer pkt = ByteBuffer.allocate(1 + 2 + ak.length + 1 + 2 + rk.length + 4 + pl.length)
            .order(ByteOrder.LITTLE_ENDIAN);
        pkt.put((byte) (audKind & 0xFF));
        pkt.putShort((short) ak.length);
        pkt.put(ak);
        pkt.put((byte) (frameKind & 0xFF));
        pkt.putShort((short) rk.length);
        pkt.put(rk);
        pkt.putInt(pl.length);
        pkt.put(pl);
        pkt.flip();
        try (SocketChannel ch = connectAddr(ep)) {
            writeAll(ch, pkt);
        } catch (IOException ignored) {
            // Best-effort relay push.
        }
    }

    public static void registerShutdownHook(Object hook) {
        synchronized (HOOKS_LOCK) {
            SHUTDOWN_HOOKS.add(() -> runEff(hook));
        }
    }

    private static void addInternalShutdownHook(Runnable r) {
        synchronized (HOOKS_LOCK) {
            SHUTDOWN_HOOKS.add(r);
        }
    }

    private static void runShutdownHooks() {
        List<Runnable> snapshot;
        synchronized (HOOKS_LOCK) {
            snapshot = new ArrayList<>(SHUTDOWN_HOOKS);
            SHUTDOWN_HOOKS.clear();
        }
        for (int i = snapshot.size() - 1; i >= 0; i--) {
            try {
                snapshot.get(i).run();
            } catch (Throwable ignored) {
                // Keep running remaining shutdown destructors.
            }
        }
        closeAllResourceHandles();
        closeAllNamedResources();
    }

    // -------------------------------------------------------------------
    // Parallel Latch, parRunTwo, Cancellation & Scoped Timeouts
    // -------------------------------------------------------------------

    public static final class ParLatch {
        private final AtomicInteger remaining;

        ParLatch(int n) {
            this.remaining = new AtomicInteger(n);
        }

        boolean countDown() {
            return remaining.decrementAndGet() == 0;
        }
    }

    public static ParLatch newParLatch(int n) {
        return new ParLatch(n);
    }

    public static boolean countDownParLatch(ParLatch latch) {
        return latch.countDown();
    }

    public static void parRunTwo(Object actionA, Object actionB) {
        RequestContext parent = REQUEST_CTX.get();
        RequestContext childCtxA = parent == null ? new RequestContext() : parent.copyForChild();
        RequestContext childCtxB = parent == null ? new RequestContext() : parent.copyForChild();
        AtomicReference<Throwable> firstError = new AtomicReference<>(null);
        CountDownLatch done = new CountDownLatch(2);
        WORKER_EXECUTOR.execute(() -> {
            REQUEST_CTX.set(childCtxA);
            try {
                runEff(actionA);
            } catch (Throwable t) {
                firstError.compareAndSet(null, t);
            } finally {
                REQUEST_CTX.remove();
                done.countDown();
            }
        });
        WORKER_EXECUTOR.execute(() -> {
            REQUEST_CTX.set(childCtxB);
            try {
                runEff(actionB);
            } catch (Throwable t) {
                firstError.compareAndSet(null, t);
            } finally {
                REQUEST_CTX.remove();
                done.countDown();
            }
        });
        try {
            done.await();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new RuntimeException("parRunTwo interrupted", e);
        }
        Throwable err = firstError.get();
        if (err != null) {
            if (err instanceof RuntimeException re) throw re;
            if (err instanceof Error er) throw er;
            throw new RuntimeException(err);
        }
    }

    public static boolean isCancelledImpl() {
        RequestContext ctx = REQUEST_CTX.get();
        return ctx != null && ctx.cancelFlag != null && ctx.cancelFlag.get();
    }

    public static int pushTimeoutMs(int ms) {
        RequestContext ctx = currentCtx();
        int prev = ctx.timeoutMs;
        ctx.timeoutMs = Math.max(0, ms);
        return prev;
    }

    public static void popTimeoutMs(int prev) {
        RequestContext ctx = currentCtx();
        ctx.timeoutMs = Math.max(0, prev);
    }

    public static int getTimeoutMs() {
        RequestContext ctx = REQUEST_CTX.get();
        return ctx == null ? 0 : ctx.timeoutMs;
    }

    public static void runWithTimeoutMs(int ms, Object action) {
        int prev = pushTimeoutMs(ms);
        try {
            runEff(action);
        } finally {
            popTimeoutMs(prev);
        }
    }

    // -------------------------------------------------------------------
    // Octo.Resource: Warm Singleton Cache & Handle Registry
    // -------------------------------------------------------------------

    private static final class NamedResourceEntry {
        final Object value;
        final Object releaseFn;
        final AtomicBoolean closed = new AtomicBoolean(false);

        NamedResourceEntry(Object value, Object releaseFn) {
            this.value = value;
            this.releaseFn = releaseFn;
        }

        void closeOnce() {
            if (releaseFn != null && closed.compareAndSet(false, true)) {
                runEff(call1(releaseFn, value));
            }
        }
    }

    private static final class HandleEntry {
        final Object value;
        final Object releaseFn;
        final AtomicBoolean closed = new AtomicBoolean(false);

        HandleEntry(Object value, Object releaseFn) {
            this.value = value;
            this.releaseFn = releaseFn;
        }

        void closeOnce() {
            if (releaseFn != null && closed.compareAndSet(false, true)) {
                runEff(call1(releaseFn, value));
            }
        }
    }

    public static Object acquireNamedResource(String name, Object acquireEff, Object releaseFn) {
        NamedResourceEntry entry = NAMED_RESOURCES.computeIfAbsent(name, ignored -> {
            Object val = runEff(acquireEff);
            return new NamedResourceEntry(val, releaseFn);
        });
        return entry.value;
    }

    public static int allocResourceHandle(String poolName, Object value, Object releaseFn) {
        int id = NEXT_HANDLE_ID.getAndIncrement();
        ConcurrentHashMap<Integer, HandleEntry> pool =
            HANDLE_POOLS.computeIfAbsent(poolName, ignored -> new ConcurrentHashMap<>());
        pool.put(id, new HandleEntry(value, releaseFn));
        return id;
    }

    public static Object derefResourceHandle(String poolName, int handleId) {
        ConcurrentHashMap<Integer, HandleEntry> pool = HANDLE_POOLS.get(poolName);
        HandleEntry entry = pool == null ? null : pool.get(handleId);
        if (entry == null || entry.closed.get()) {
            throw new IllegalStateException(
                "Invalid or released octopurs handle #" + handleId + " in pool " + poolName
            );
        }
        return entry.value;
    }

    public static boolean closeResourceHandle(String poolName, int handleId) {
        ConcurrentHashMap<Integer, HandleEntry> pool = HANDLE_POOLS.get(poolName);
        if (pool == null) return false;
        HandleEntry removed = pool.remove(handleId);
        if (removed == null) return false;
        removed.closeOnce();
        return true;
    }

    public static int activeResourceHandleCount(String poolName) {
        ConcurrentHashMap<Integer, HandleEntry> pool = HANDLE_POOLS.get(poolName);
        return pool == null ? 0 : pool.size();
    }

    private static void closeAllResourceHandles() {
        for (ConcurrentHashMap<Integer, HandleEntry> pool : HANDLE_POOLS.values()) {
            for (Integer id : new ArrayList<>(pool.keySet())) {
                HandleEntry removed = pool.remove(id);
                if (removed != null) {
                    try {
                        removed.closeOnce();
                    } catch (Throwable ignored) {
                        // Continue closing remaining handles.
                    }
                }
            }
        }
    }

    private static void closeAllNamedResources() {
        for (String name : new ArrayList<>(NAMED_RESOURCES.keySet())) {
            NamedResourceEntry removed = NAMED_RESOURCES.remove(name);
            if (removed != null) {
                try {
                    removed.closeOnce();
                } catch (Throwable ignored) {
                    // Continue closing remaining named resources.
                }
            }
        }
    }

    // -------------------------------------------------------------------
    // Endpoint Parsing, Low-Level Framing & Handshake
    // -------------------------------------------------------------------

    private static final class Endpoint {
        final boolean isUnix;
        final String unixPath;
        final String host;
        final int port;

        private Endpoint(boolean isUnix, String unixPath, String host, int port) {
            this.isUnix = isUnix;
            this.unixPath = unixPath;
            this.host = host;
            this.port = port;
        }

        static Endpoint unix(String path) {
            return new Endpoint(true, path, "", 0);
        }

        static Endpoint tcp(String host, int port) {
            return new Endpoint(false, "", host, port);
        }
    }

    private static Endpoint parseOctoAddr(String primaryEnv, String legacyEnv) {
        String raw = envOr(primaryEnv, "");
        if (raw.isEmpty() && legacyEnv != null && !legacyEnv.isEmpty()) {
            raw = envOr(legacyEnv, "");
        }
        if (raw.isEmpty()) return null;
        if (raw.startsWith("tcp://")) {
            String rest = raw.substring(6);
            int idx = rest.lastIndexOf(':');
            if (idx < 0 || idx + 1 >= rest.length()) return null;
            String host = rest.substring(0, idx);
            if (host.isEmpty()) host = "127.0.0.1";
            int port = Integer.parseInt(rest.substring(idx + 1));
            return Endpoint.tcp(host, port);
        }
        if (raw.startsWith("unix://")) {
            return Endpoint.unix(raw.substring(7));
        }
        return Endpoint.unix(raw);
    }

    private static SocketChannel connectAddr(Endpoint ep) throws IOException {
        if (ep.isUnix) {
            SocketChannel ch = SocketChannel.open(StandardProtocolFamily.UNIX);
            ch.connect(UnixDomainSocketAddress.of(Path.of(ep.unixPath)));
            return ch;
        }
        SocketChannel ch = SocketChannel.open(StandardProtocolFamily.INET);
        try {
            ch.setOption(StandardSocketOptions.TCP_NODELAY, true);
        } catch (UnsupportedOperationException | IOException ignored) {
            // Optional socket hint.
        }
        ch.connect(new InetSocketAddress(ep.host, ep.port));
        return ch;
    }

    private static void writeAll(SocketChannel ch, ByteBuffer buf) throws IOException {
        while (buf.hasRemaining()) {
            int n = ch.write(buf);
            if (n < 0) throw new IOException("octopurs socket closed during write");
            if (n == 0) Thread.yield();
        }
    }

    private static byte[] readExactBlocking(SocketChannel ch, int n) throws IOException {
        if (n == 0) return new byte[0];
        ByteBuffer buf = ByteBuffer.allocate(n);
        while (buf.hasRemaining()) {
            int read = ch.read(buf);
            if (read < 0) throw new IOException("octopurs socket closed (EOF)");
        }
        return buf.array();
    }

    private static byte[] readExactWithDeadline(SocketChannel ch, int n, long deadlineNanos) throws IOException {
        if (n == 0) return new byte[0];
        if (deadlineNanos <= 0L) {
            return readExactBlocking(ch, n);
        }
        ByteBuffer buf = ByteBuffer.allocate(n);
        boolean wasBlocking = ch.isBlocking();
        if (wasBlocking) {
            ch.configureBlocking(false);
        }
        try (Selector selector = Selector.open()) {
            ch.register(selector, SelectionKey.OP_READ);
            while (buf.hasRemaining()) {
                int read = ch.read(buf);
                if (read < 0) throw new IOException("octopurs socket closed (EOF)");
                if (!buf.hasRemaining()) break;
                long remMs = (deadlineNanos - System.nanoTime()) / 1_000_000L;
                if (remMs <= 0L) {
                    throw new java.net.SocketTimeoutException("octopurs read timed out");
                }
                selector.selectedKeys().clear();
                selector.select(remMs);
            }
        } finally {
            if (wasBlocking && ch.isOpen()) {
                try {
                    ch.configureBlocking(true);
                } catch (IOException ignored) {
                    // Channel closing.
                }
            }
        }
        return buf.array();
    }

    private static final class Frame {
        final int reqId;
        final int opId;
        final int flags;
        final int status;
        final byte[] payload;

        Frame(int reqId, int opId, int flags, int status, byte[] payload) {
            this.reqId = reqId;
            this.opId = opId;
            this.flags = flags;
            this.status = status;
            this.payload = payload;
        }
    }

    private static void writeFrame(SocketChannel ch, int reqId, int opId, int flags, int status, byte[] payload)
        throws IOException {
        int plen = payload == null ? 0 : payload.length;
        ByteBuffer buf = ByteBuffer.allocate(FRAME_HEADER_BYTES + plen).order(ByteOrder.LITTLE_ENDIAN);
        buf.putInt(plen);
        buf.putInt(reqId);
        buf.putShort((short) (opId & 0xFFFF));
        buf.put((byte) (flags & 0xFF));
        buf.put((byte) (status & 0xFF));
        if (plen > 0) {
            buf.put(payload);
        }
        buf.flip();
        writeAll(ch, buf);
    }

    private static Frame readFrame(SocketChannel ch, long deadlineNanos) throws IOException {
        byte[] hdr = readExactWithDeadline(ch, FRAME_HEADER_BYTES, deadlineNanos);
        ByteBuffer bb = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN);
        int plen = bb.getInt(0);
        if (plen < 0) {
            throw new IOException("octopurs invalid frame length: " + plen);
        }
        int reqId = bb.getInt(4);
        int opId = bb.getShort(8) & 0xFFFF;
        int flags = bb.get(10) & 0xFF;
        int status = bb.get(11) & 0xFF;
        byte[] body = plen > 0 ? readExactWithDeadline(ch, plen, deadlineNanos) : new byte[0];
        return new Frame(reqId, opId, flags, status, body);
    }

    private static void clientHandshake(SocketChannel ch, long deadlineNanos) throws IOException {
        byte[] hash = envOr("OCTO_SCHEMA_HASH", "").getBytes(StandardCharsets.UTF_8);
        ByteBuffer out = ByteBuffer.allocate(7 + hash.length).order(ByteOrder.LITTLE_ENDIAN);
        out.put(MAGIC);
        out.put(PROTO_VERSION);
        out.putShort((short) hash.length);
        out.put(hash);
        out.flip();
        writeAll(ch, out);

        byte[] st = readExactWithDeadline(ch, 1, deadlineNanos);
        if (st[0] != 0) {
            byte[] lenBytes = readExactWithDeadline(ch, 2, deadlineNanos);
            int msgLen = ByteBuffer.wrap(lenBytes).order(ByteOrder.LITTLE_ENDIAN).getShort(0) & 0xFFFF;
            String msg = msgLen > 0
                ? new String(readExactWithDeadline(ch, msgLen, deadlineNanos), StandardCharsets.UTF_8)
                : "";
            throw new IllegalStateException("octopurs handshake rejected: " + msg);
        }
    }

    private static boolean serverHandshake(SocketChannel ch) {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(10);
        try {
            byte[] hdr = readExactWithDeadline(ch, 7, deadline);
            int hashLen = ByteBuffer.wrap(hdr).order(ByteOrder.LITTLE_ENDIAN).getShort(5) & 0xFFFF;
            byte[] hashBytes = hashLen > 0 ? readExactWithDeadline(ch, hashLen, deadline) : new byte[0];
            boolean magicOk = hdr[0] == MAGIC[0] && hdr[1] == MAGIC[1]
                && hdr[2] == MAGIC[2] && hdr[3] == MAGIC[3]
                && hdr[4] == PROTO_VERSION;
            if (!magicOk) {
                sendHandshakeError(ch, "invalid protocol magic or version");
                return false;
            }
            String expected = envOr("OCTO_SCHEMA_HASH", "");
            String got = new String(hashBytes, StandardCharsets.UTF_8);
            if (!expected.isEmpty() && !expected.equals(got)) {
                sendHandshakeError(ch, "schema hash mismatch: got " + got + " expected " + expected);
                return false;
            }
            writeAll(ch, ByteBuffer.wrap(new byte[] { 0x00 }));
            return true;
        } catch (IOException ignored) {
            return false;
        }
    }

    private static void sendHandshakeError(SocketChannel ch, String message) {
        try {
            byte[] msg = message.getBytes(StandardCharsets.UTF_8);
            ByteBuffer out = ByteBuffer.allocate(3 + msg.length).order(ByteOrder.LITTLE_ENDIAN);
            out.put((byte) 0x01);
            out.putShort((short) msg.length);
            out.put(msg);
            out.flip();
            writeAll(ch, out);
        } catch (IOException ignored) {
            // Peer already closed.
        }
    }

    private static long callTimeoutMs() {
        long baseMs = 30000L;
        String raw = envOr("OCTO_CALL_TIMEOUT_MS", "");
        if (!raw.isEmpty()) {
            try {
                long parsed = Long.parseLong(raw.trim());
                if (parsed > 0L) baseMs = parsed;
            } catch (NumberFormatException ignored) {
                // Keep default timeout.
            }
        }
        RequestContext ctx = REQUEST_CTX.get();
        int scoped = ctx == null ? 0 : ctx.timeoutMs;
        if (scoped > 0 && scoped < baseMs) {
            return scoped;
        }
        return baseMs;
    }

    private static int streamWindowSize() {
        String raw = envOr("OCTO_STREAM_WINDOW", "");
        if (!raw.isEmpty()) {
            try {
                int parsed = Integer.parseInt(raw.trim());
                if (parsed > 0) return parsed;
            } catch (NumberFormatException ignored) {
                // Keep default window.
            }
        }
        return 64;
    }

    private static void emitRpcMetric(String selfName, String target, int opId, String status, double ms) {
        if (!metricsInit) {
            synchronized (METRICS_LOCK) {
                if (!metricsInit) {
                    String raw = envOr("OCTO_METRICS_UDP", "").trim();
                    int idx = raw.lastIndexOf(':');
                    if (idx > 0 && idx + 1 < raw.length()) {
                        try {
                            String host = raw.substring(0, idx);
                            int port = Integer.parseInt(raw.substring(idx + 1));
                            DatagramChannel dc = DatagramChannel.open();
                            dc.configureBlocking(false);
                            metricsChannel = dc;
                            metricsAddr = new InetSocketAddress(host.isEmpty() ? "127.0.0.1" : host, port);
                        } catch (Exception ignored) {
                            metricsChannel = null;
                            metricsAddr = null;
                        }
                    }
                    metricsInit = true;
                }
            }
        }
        DatagramChannel dc = metricsChannel;
        InetSocketAddress addr = metricsAddr;
        if (dc != null && addr != null) {
            try {
                String line = String.format(
                    java.util.Locale.ROOT,
                    "%s %s %d %s %.4f%n",
                    selfName, target, opId, status, ms
                );
                dc.send(ByteBuffer.wrap(line.getBytes(StandardCharsets.UTF_8)), addr);
            } catch (IOException ignored) {
                // Non-blocking UDP metric drop is acceptable.
            }
        }
    }

    // -------------------------------------------------------------------
    // Client Connection Pool & RPCs
    // -------------------------------------------------------------------

    private static void closeQuietly(SocketChannel ch) {
        if (ch != null) {
            try {
                ch.close();
            } catch (IOException ignored) {
                // Ignore close error.
            }
        }
    }

    private static void invalidatePeerPool(String target) {
        ConcurrentLinkedDeque<SocketChannel> deque = PEER_POOL.remove(target);
        if (deque != null) {
            SocketChannel ch;
            while ((ch = deque.poll()) != null) {
                closeQuietly(ch);
            }
        }
    }

    private static SocketChannel dialPeer(String target, long timeoutMs) throws IOException {
        String upper = target.toUpperCase(java.util.Locale.ROOT);
        Endpoint ep = parseOctoAddr("OCTO_ADDR_" + upper, "OCTO_SOCK_" + upper);
        if (ep == null) {
            throw new IllegalStateException("missing OCTO_ADDR_" + upper);
        }
        String lastErr = "unknown error";
        long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(Math.min(timeoutMs, 5000L));
        for (int i = 0; i < 100; i++) {
            SocketChannel ch = null;
            try {
                ch = connectAddr(ep);
                clientHandshake(ch, Math.max(deadline, System.nanoTime() + TimeUnit.SECONDS.toNanos(2)));
                return ch;
            } catch (IllegalStateException handshakeErr) {
                closeQuietly(ch);
                if (handshakeErr.getMessage() != null
                    && handshakeErr.getMessage().contains("handshake rejected:")) {
                    throw handshakeErr;
                }
                lastErr = String.valueOf(handshakeErr.getMessage());
            } catch (IOException ioErr) {
                closeQuietly(ch);
                lastErr = String.valueOf(ioErr.getMessage());
            }
            try {
                Thread.sleep(25L);
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                throw new IOException("connect interrupted (" + target + ")", ie);
            }
        }
        throw new IOException("connect (" + target + "): " + lastErr);
    }

    private static SocketChannel borrowPeer(String target, long timeoutMs) throws IOException {
        ConcurrentLinkedDeque<SocketChannel> deque = PEER_POOL.get(target);
        if (deque != null) {
            SocketChannel ch = deque.pollFirst();
            if (ch != null && ch.isOpen()) {
                return ch;
            }
        }
        return dialPeer(target, timeoutMs);
    }

    private static void returnPeer(String target, SocketChannel ch) {
        if (ch == null || !ch.isOpen()) return;
        ConcurrentLinkedDeque<SocketChannel> deque =
            PEER_POOL.computeIfAbsent(target, ignored -> new ConcurrentLinkedDeque<>());
        if (deque.size() < MAX_POOL_PER_TARGET) {
            deque.offerFirst(ch);
            return;
        }
        closeQuietly(ch);
    }

    public static void callUdsImpl(
        String target,
        int opId,
        String site,
        Object payloadObj,
        Object onErr,
        Object onOk
    ) {
        long t0 = System.nanoTime();
        RequestContext ctx = REQUEST_CTX.get();
        long autoShmBytes = ctx == null ? 0L : ctx.lastAutoShmBytes;
        if (ctx != null) ctx.lastAutoShmBytes = 0L;
        byte[] pl = toBytes(payloadObj);
        TracePayload outgoing = makeOutgoingTracePayload(FLAG_UNARY, pl);
        long timeoutMs = callTimeoutMs();
        String selfName = envOr("OCTO_SELF", "java");
        String lastErr = "unknown error";

        for (int attempt = 0; attempt < 6; attempt++) {
            if (attempt > 0) {
                try {
                    Thread.sleep(Math.min(50L * attempt, 250L));
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    runEff(call1(onErr, "octopurs call interrupted"));
                    return;
                }
            }
            SocketChannel ch = null;
            int reqId = 0;
            try {
                ch = borrowPeer(target, timeoutMs);
                reqId = nextSeq();
                long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs);
                writeFrame(ch, reqId, opId, outgoing.flags, 0, outgoing.payload);
                Frame reply = readFrame(ch, deadline);
                returnPeer(target, ch);
                double ms = (System.nanoTime() - t0) / 1_000_000.0;
                if (reply.status != 0) {
                    emitRpcMetric(selfName, target, opId, "error", ms);
                    runEff(call1(onErr, new String(reply.payload, StandardCharsets.UTF_8)));
                    return;
                }
                emitRpcMetric(selfName, target, opId, "ok", ms);
                if ("1".equals(envOr("OCTO_TRACE", ""))) {
                    String tid = outgoing.httpCtx != null && outgoing.httpCtx.get("traceId") instanceof String s ? s : "";
                    String traceTag = !tid.isEmpty() && !outgoing.childSpan.isEmpty()
                        ? " trace=" + tid + " span=" + outgoing.childSpan
                        : (!tid.isEmpty() ? " trace=" + tid : (!outgoing.childSpan.isEmpty() ? " span=" + outgoing.childSpan : ""));
                    String abTag = autoShmBytes > 0L ? " [auto-shm=" + autoShmBytes + "B]" : "";
                    System.err.printf(
                        java.util.Locale.ROOT,
                        "[ipc] %s -> %s#%d (%s)%s%s in=%dB out=%dB %.3fms%n",
                        selfName, target, opId, site, traceTag, abTag, pl.length, reply.payload.length, ms
                    );
                }
                runEff(call1(onOk, reply.payload));
                return;
            } catch (java.net.SocketTimeoutException timeout) {
                if (ch != null && reqId != 0) {
                    try {
                        writeFrame(ch, reqId, opId, FLAG_CANCEL, 0, new byte[0]);
                    } catch (IOException ignored) {
                        // Best-effort cancel frame.
                    }
                }
                closeQuietly(ch);
                double ms = (System.nanoTime() - t0) / 1_000_000.0;
                emitRpcMetric(selfName, target, opId, "error", ms);
                runEff(call1(onErr, "octopurs RPC timeout calling " + target + "#" + opId));
                return;
            } catch (Exception exc) {
                closeQuietly(ch);
                String msg = exc.getMessage() != null ? exc.getMessage() : exc.toString();
                if (msg.contains("handshake rejected:")) {
                    runEff(call1(onErr, msg));
                    return;
                }
                invalidatePeerPool(target);
                lastErr = msg;
            }
        }
        double ms = (System.nanoTime() - t0) / 1_000_000.0;
        emitRpcMetric(selfName, target, opId, "error", ms);
        runEff(call1(onErr, lastErr));
    }

    public static void callForgetUdsImpl(
        String target,
        int opId,
        String site,
        Object payloadObj,
        Object onErr,
        Object onDone
    ) {
        long t0 = System.nanoTime();
        RequestContext ctx = REQUEST_CTX.get();
        if (ctx != null) ctx.lastAutoShmBytes = 0L;
        byte[] pl = toBytes(payloadObj);
        TracePayload outgoing = makeOutgoingTracePayload(FLAG_FORGET, pl);
        long timeoutMs = callTimeoutMs();
        String selfName = envOr("OCTO_SELF", "java");
        String lastErr = "unknown error";

        for (int attempt = 0; attempt < 6; attempt++) {
            if (attempt > 0) {
                try {
                    Thread.sleep(Math.min(50L * attempt, 250L));
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    runEff(call1(onErr, "octopurs fire-and-forget interrupted"));
                    return;
                }
            }
            SocketChannel ch = null;
            try {
                ch = borrowPeer(target, timeoutMs);
                int reqId = nextSeq();
                writeFrame(ch, reqId, opId, outgoing.flags, 0, outgoing.payload);
                returnPeer(target, ch);
                double ms = (System.nanoTime() - t0) / 1_000_000.0;
                emitRpcMetric(selfName, target, opId, "ok", ms);
                if ("1".equals(envOr("OCTO_TRACE", ""))) {
                    String tid = outgoing.httpCtx != null && outgoing.httpCtx.get("traceId") instanceof String s ? s : "";
                    String traceTag = !tid.isEmpty() && !outgoing.childSpan.isEmpty()
                        ? " trace=" + tid + " span=" + outgoing.childSpan
                        : (!tid.isEmpty() ? " trace=" + tid : (!outgoing.childSpan.isEmpty() ? " span=" + outgoing.childSpan : ""));
                    System.err.printf(
                        java.util.Locale.ROOT,
                        "[ipc] %s -> %s#%d (%s)%s forget in=%dB %.3fms%n",
                        selfName, target, opId, site, traceTag, pl.length, ms
                    );
                }
                runEff(onDone);
                return;
            } catch (Exception exc) {
                closeQuietly(ch);
                String msg = exc.getMessage() != null ? exc.getMessage() : exc.toString();
                if (msg.contains("handshake rejected:")) {
                    runEff(call1(onErr, msg));
                    return;
                }
                invalidatePeerPool(target);
                lastErr = msg;
            }
        }
        runEff(call1(onErr, lastErr));
    }

    public static void callStreamUdsImpl(
        String target,
        int opId,
        String site,
        Object payloadObj,
        Object onChunk,
        Object onErr,
        Object onDone
    ) {
        long t0 = System.nanoTime();
        RequestContext ctx = REQUEST_CTX.get();
        if (ctx != null) ctx.lastAutoShmBytes = 0L;
        byte[] pl = toBytes(payloadObj);
        TracePayload outgoing = makeOutgoingTracePayload(FLAG_UNARY, pl);
        long timeoutMs = callTimeoutMs();
        String selfName = envOr("OCTO_SELF", "java");
        int reqId = nextSeq();
        SocketChannel ch = null;
        try {
            ch = dialPeer(target, timeoutMs);
            long deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs);
            writeFrame(ch, reqId, opId, outgoing.flags, 0, outgoing.payload);
            int refillAt = Math.max(streamWindowSize() / 2, 1);
            int unacked = 0;
            int chunks = 0;
            long totalOut = 0L;
            while (true) {
                Frame frame = readFrame(ch, deadline);
                if (frame.status != 0 || frame.flags == FLAG_STREAM_ERR) {
                    double ms = (System.nanoTime() - t0) / 1_000_000.0;
                    emitRpcMetric(selfName, target, opId, "error", ms);
                    runEff(call1(onErr, new String(frame.payload, StandardCharsets.UTF_8)));
                    return;
                }
                if (frame.flags == FLAG_STREAM_CHUNK) {
                    chunks++;
                    totalOut += frame.payload.length;
                    runEff(call1(onChunk, frame.payload));
                    unacked++;
                    if (unacked >= refillAt) {
                        byte[] creditPayload = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
                            .putInt(unacked).array();
                        writeFrame(ch, reqId, opId, FLAG_STREAM_CREDIT, 0, creditPayload);
                        unacked = 0;
                    }
                } else {
                    double ms = (System.nanoTime() - t0) / 1_000_000.0;
                    emitRpcMetric(selfName, target, opId, "ok", ms);
                    if ("1".equals(envOr("OCTO_TRACE", ""))) {
                        String tid = outgoing.httpCtx != null && outgoing.httpCtx.get("traceId") instanceof String s ? s : "";
                        String traceTag = !tid.isEmpty() && !outgoing.childSpan.isEmpty()
                            ? " trace=" + tid + " span=" + outgoing.childSpan
                            : (!tid.isEmpty() ? " trace=" + tid : (!outgoing.childSpan.isEmpty() ? " span=" + outgoing.childSpan : ""));
                        System.err.printf(
                            java.util.Locale.ROOT,
                            "[ipc] %s -> %s#%d (%s)%s stream chunks=%d in=%dB out=%dB %.3fms%n",
                            selfName, target, opId, site, traceTag, chunks, pl.length, totalOut, ms
                        );
                    }
                    runEff(onDone);
                    return;
                }
            }
        } catch (java.net.SocketTimeoutException timeout) {
            if (ch != null) {
                try {
                    writeFrame(ch, reqId, opId, FLAG_CANCEL, 0, new byte[0]);
                } catch (IOException ignored) {
                    // Best-effort cancel.
                }
            }
            runEff(call1(onErr, "octopurs stream timeout calling " + target + "#" + opId));
        } catch (Exception exc) {
            String msg = exc.getMessage() != null ? exc.getMessage() : exc.toString();
            runEff(call1(onErr, msg));
        } finally {
            closeQuietly(ch);
        }
    }

    // -------------------------------------------------------------------
    // Responder & Concurrent Virtual-Thread UDS / TCP Server
    // -------------------------------------------------------------------

    public static final class Responder {
        private final int reqId;
        private final int opId;
        private final SocketChannel channel;
        private final ReentrantLock writeLock;
        private final AtomicBoolean cancelFlag;
        private final boolean noop;
        private final ReentrantLock stateLock = new ReentrantLock();
        private final Condition creditsAvailable = stateLock.newCondition();
        private boolean replied = false;
        private int credits;

        Responder(
            int reqId,
            int opId,
            SocketChannel channel,
            ReentrantLock writeLock,
            AtomicBoolean cancelFlag,
            boolean noop
        ) {
            this.reqId = reqId;
            this.opId = opId;
            this.channel = channel;
            this.writeLock = writeLock;
            this.cancelFlag = cancelFlag;
            this.noop = noop;
            this.credits = streamWindowSize();
        }

        void cancel() {
            cancelFlag.set(true);
            stateLock.lock();
            try {
                creditsAvailable.signalAll();
            } finally {
                stateLock.unlock();
            }
        }

        void addCredits(int n) {
            if (n <= 0) return;
            stateLock.lock();
            try {
                credits += n;
                creditsAvailable.signalAll();
            } finally {
                stateLock.unlock();
            }
        }

        void sendTerminal(int flags, int status, byte[] payload) {
            if (noop || cancelFlag.get()) return;
            stateLock.lock();
            try {
                if (replied) return;
                replied = true;
                creditsAvailable.signalAll();
            } finally {
                stateLock.unlock();
            }
            writeLock.lock();
            try {
                writeFrame(channel, reqId, opId, flags, status, payload);
            } catch (IOException ignored) {
                // Client disconnected.
            } finally {
                writeLock.unlock();
            }
        }

        void sendChunk(byte[] payload) {
            if (noop) return;
            stateLock.lock();
            try {
                while (credits <= 0 && !replied && !cancelFlag.get()) {
                    try {
                        creditsAvailable.await(100, TimeUnit.MILLISECONDS);
                    } catch (InterruptedException ie) {
                        Thread.currentThread().interrupt();
                        return;
                    }
                }
                if (replied || cancelFlag.get()) return;
                credits--;
            } finally {
                stateLock.unlock();
            }
            writeLock.lock();
            try {
                writeFrame(channel, reqId, opId, FLAG_STREAM_CHUNK, 0, payload);
            } catch (IOException ignored) {
                // Client disconnected.
            } finally {
                writeLock.unlock();
            }
        }
    }

    public static void replyOk(Responder r, Object payload) {
        r.sendTerminal(FLAG_UNARY, 0, toBytes(payload));
    }

    public static void replyErr(Responder r, String message) {
        byte[] raw = (message == null ? "" : message).getBytes(StandardCharsets.UTF_8);
        r.sendTerminal(FLAG_UNARY, 1, raw);
    }

    public static void sendStreamChunk(Responder r, Object payload) {
        r.sendChunk(toBytes(payload));
    }

    public static void sendStreamEnd(Responder r) {
        r.sendTerminal(FLAG_STREAM_END, 0, new byte[0]);
    }

    public static void servePublicHttpImpl(Object ignoredHandler) {
        throw new UnsupportedOperationException("@Java is not a public HTTP gateway");
    }

    public static byte[] dispatchEmbeddedImpl(Object ignoredHandler, int ignoredOpId, Object ignoredPayload) {
        throw new UnsupportedOperationException("dispatchEmbeddedImpl is only supported on embeddable --lib targets");
    }

    public static void dispatchEmbeddedStreamImpl(
        Object ignoredHandler,
        int ignoredOpId,
        Object ignoredPayload,
        Object ignoredOnChunk
    ) {
        throw new UnsupportedOperationException("dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets");
    }

    private static final class ActiveServer {
        final ServerSocketChannel server;
        final AtomicBoolean stopping = new AtomicBoolean(false);
        final AtomicInteger inFlight = new AtomicInteger(0);
        final AtomicLong handled = new AtomicLong(0);
        final long maxRequests;
        final Object drainLock = new Object();

        ActiveServer(ServerSocketChannel server, long maxRequests) {
            this.server = server;
            this.maxRequests = maxRequests;
        }

        void beginRequest() {
            inFlight.incrementAndGet();
        }

        void endRequest(int opId) {
            if (opId != 0 && maxRequests > 0L) {
                if (handled.incrementAndGet() >= maxRequests) {
                    requestStop();
                }
            }
            if (inFlight.decrementAndGet() <= 0) {
                synchronized (drainLock) {
                    drainLock.notifyAll();
                }
            }
        }

        void requestStop() {
            if (stopping.compareAndSet(false, true)) {
                try {
                    server.close();
                } catch (IOException ignored) {
                    // Already closed.
                }
            }
        }

        void waitDrain(long maxWaitMs) {
            long deadline = System.currentTimeMillis() + maxWaitMs;
            synchronized (drainLock) {
                while (inFlight.get() > 0) {
                    long rem = deadline - System.currentTimeMillis();
                    if (rem <= 0L) break;
                    try {
                        drainLock.wait(rem);
                    } catch (InterruptedException ie) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                }
            }
        }
    }

    private static void handleConnection(SocketChannel conn, Object handler, ActiveServer activeServer) {
        ReentrantLock writeLock = new ReentrantLock();
        ConcurrentHashMap<Integer, Responder> activeReqs = new ConcurrentHashMap<>();
        try {
            if (!serverHandshake(conn)) {
                return;
            }
            while (!activeServer.stopping.get()) {
                Frame frame;
                try {
                    frame = readFrame(conn, 0L);
                } catch (IOException eof) {
                    break;
                }
                TracePayload unpacked = unpackIncomingTracePayload(frame.flags, frame.payload);
                int flags = unpacked.flags;
                byte[] payload = unpacked.payload;

                if (flags == FLAG_SHM_NEGOTIATE) {
                    writeLock.lock();
                    try {
                        writeFrame(conn, 0, 0, FLAG_SHM_NEGOTIATE, 1, "uds-only".getBytes(StandardCharsets.UTF_8));
                    } catch (IOException ignored) {
                        break;
                    } finally {
                        writeLock.unlock();
                    }
                    continue;
                }
                if (flags == FLAG_CANCEL) {
                    Responder target = activeReqs.get(frame.reqId);
                    if (target != null) {
                        target.cancel();
                    }
                    continue;
                }
                if (flags == FLAG_STREAM_CREDIT) {
                    if (payload.length >= 4) {
                        int credit = ByteBuffer.wrap(payload).order(ByteOrder.LITTLE_ENDIAN).getInt(0);
                        Responder target = activeReqs.get(frame.reqId);
                        if (target != null) {
                            target.addCredits(credit);
                        }
                    }
                    continue;
                }

                boolean isForget = (flags == FLAG_FORGET);
                AtomicBoolean cancelFlag = new AtomicBoolean(false);
                Responder responder = new Responder(frame.reqId, frame.opId, conn, writeLock, cancelFlag, isForget);
                if (!isForget) {
                    activeReqs.put(frame.reqId, responder);
                }
                activeServer.beginRequest();

                final int reqId = frame.reqId;
                final int opId = frame.opId;
                final Map<String, Object> traceHttpCtx = unpacked.httpCtx;

                WORKER_EXECUTOR.execute(() -> {
                    RequestContext rctx = new RequestContext();
                    rctx.httpCtx = traceHttpCtx;
                    rctx.cancelFlag = cancelFlag;
                    rctx.timeoutMs = 0;
                    REQUEST_CTX.set(rctx);
                    try {
                        Object step1 = call1(handler, opId);
                        Object step2 = call1(step1, payload);
                        Object eff = call1(step2, responder);
                        runEff(eff);
                    } catch (Throwable exc) {
                        String msg = exc.getMessage() != null ? exc.getMessage() : exc.toString();
                        responder.sendTerminal(FLAG_UNARY, 1, msg.getBytes(StandardCharsets.UTF_8));
                    } finally {
                        REQUEST_CTX.remove();
                        if (!isForget) {
                            activeReqs.remove(reqId);
                        }
                        activeServer.endRequest(opId);
                    }
                });
            }
        } finally {
            for (Responder r : activeReqs.values()) {
                r.cancel();
            }
            activeReqs.clear();
            closeQuietly(conn);
        }
    }

    public static void serveUdsImpl(Object handler) {
        Endpoint ep = parseOctoAddr("OCTO_LISTEN", "OCTO_LISTEN_SOCK");
        if (ep == null) {
            throw new IllegalStateException("OCTO_LISTEN is not set");
        }
        initAutoShmCfg();
        defaultAutoShm = ep.isUnix && autoShmThreshold > 0 && autoShmRunDirSet;

        Path cleanupPath = null;
        ServerSocketChannel server = null;
        try {
            if (ep.isUnix) {
                cleanupPath = Path.of(ep.unixPath);
                Path parent = cleanupPath.getParent();
                if (parent != null) Files.createDirectories(parent);
                Files.deleteIfExists(cleanupPath);
                server = ServerSocketChannel.open(StandardProtocolFamily.UNIX);
                SocketAddress addr = UnixDomainSocketAddress.of(cleanupPath);
                server.bind(addr, 128);
            } else {
                server = ServerSocketChannel.open(StandardProtocolFamily.INET);
                server.setOption(StandardSocketOptions.SO_REUSEADDR, true);
                server.bind(new InetSocketAddress(ep.host, ep.port), 128);
            }

            long maxReqs = 0L;
            String rawMax = envOr("OCTO_MAX_REQUESTS", "");
            if (!rawMax.isEmpty()) {
                try {
                    maxReqs = Math.max(0L, Long.parseLong(rawMax.trim()));
                } catch (NumberFormatException ignored) {
                    maxReqs = 0L;
                }
            }
            ActiveServer activeServer = new ActiveServer(server, maxReqs);
            ACTIVE_SERVER.set(activeServer);

            while (!activeServer.stopping.get()) {
                SocketChannel conn;
                try {
                    conn = server.accept();
                } catch (IOException acceptErr) {
                    if (activeServer.stopping.get() || !server.isOpen()) {
                        break;
                    }
                    continue;
                }
                if (!ep.isUnix) {
                    try {
                        conn.setOption(StandardSocketOptions.TCP_NODELAY, true);
                    } catch (UnsupportedOperationException | IOException ignored) {
                        // Optional socket hint.
                    }
                }
                WORKER_EXECUTOR.execute(() -> handleConnection(conn, handler, activeServer));
            }
            activeServer.waitDrain(2000L);
        } catch (IOException e) {
            throw new RuntimeException("octopurs serveUdsImpl failed", e);
        } finally {
            ACTIVE_SERVER.set(null);
            if (server != null) {
                try {
                    server.close();
                } catch (IOException ignored) {
                    // Ignore close error.
                }
            }
            runShutdownHooks();
            if (cleanupPath != null) {
                try {
                    Files.deleteIfExists(cleanupPath);
                } catch (IOException ignored) {
                    // Best-effort socket unlink.
                }
            }
        }
    }
}
