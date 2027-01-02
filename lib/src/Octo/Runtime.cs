using System;
using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace Octo.Runtime;

// Standalone zero-leak .NET runtime for the octopurs v1 binary wire protocol.
// Ready to copy directly to `octopurs/lib/src/Octo/Runtime.cs`.
//
// Implements:
// - Handshake ("OCTO" + v1 + u16 LE hashLen + OCTO_SCHEMA_HASH -> 0x00 / 0x01 + u16 LE msgLen + msg)
// - 12-byte little-endian multiplexed framing (u32 payload_len, u32 req_id, u16 op_id, u8 flags, u8 status)
// - Unix Domain Sockets (`UnixDomainSocketEndPoint`) and TCP (`NoDelay = true`)
// - Async `Task` concurrency with per-request `AsyncLocal<RequestContext>` and `CancellationToken` (0x04)
// - Unary RPCs (0x00), credited binary streaming (0x01/0x02/0x03/0x05), fire-and-forget (0x06),
//   W3C OpenTelemetry `traceparent`/`tracestate` propagation (0x40), transparent auto-SHM bytes (0x80000000),
//   and thread-safe `Octo.Resource` warm singleton cache + LIFO handle registry.
public static class FFI
{
    private static readonly byte[] Magic = new byte[] { (byte)'O', (byte)'C', (byte)'T', (byte)'O' };
    private const byte ProtoVersion = 1;
    private const int FrameHeaderBytes = 12;

    private const byte FlagUnary = 0x00;
    private const byte FlagStreamChunk = 0x01;
    private const byte FlagStreamEnd = 0x02;
    private const byte FlagStreamErr = 0x03;
    private const byte FlagCancel = 0x04;
    private const byte FlagStreamCredit = 0x05;
    private const byte FlagForget = 0x06;
    private const byte FlagShmNegotiate = 0x07;
    private const byte FlagTraceCtx = 0x40;

    private const uint AutoShmFlagBit = 0x80000000u;
    private const int MaxWireDepth = 64;
    private const int MaxPoolPerTarget = 16;

    private static int _seq;
    private static int _nextHandleId = 1;
    private static readonly object HooksLock = new object();
    private static readonly List<Action> ShutdownHooks = new List<Action>();

    private static readonly ConcurrentDictionary<string, ConcurrentStack<Socket>> PeerPool =
        new ConcurrentDictionary<string, ConcurrentStack<Socket>>(StringComparer.Ordinal);
    private static readonly ConcurrentDictionary<string, bool> TargetUnixCache =
        new ConcurrentDictionary<string, bool>(StringComparer.Ordinal);

    private static readonly ConcurrentDictionary<string, Lazy<NamedResourceEntry>> NamedResources =
        new ConcurrentDictionary<string, Lazy<NamedResourceEntry>>(StringComparer.Ordinal);
    private static readonly ConcurrentDictionary<string, HandlePoolState> HandlePools =
        new ConcurrentDictionary<string, HandlePoolState>(StringComparer.Ordinal);

    private static ActiveServer _activeServer;
    private static readonly object ServerRefLock = new object();

    private static readonly object MetricsLock = new object();
    private static volatile bool _metricsInit;
    private static Socket _metricsSocket;
    private static IPEndPoint _metricsEndPoint;

    private static volatile bool _autoShmInit;
    private static volatile int _autoShmThreshold = 65536;
    private static volatile bool _autoShmRunDirSet;
    private static volatile bool _defaultAutoShm;

    private static readonly AsyncLocal<RequestContext> RequestCtxLocal = new AsyncLocal<RequestContext>();

    static FFI()
    {
        AppDomain.CurrentDomain.ProcessExit += (_, _) =>
        {
            RequestShutdown();
            RunShutdownHooks();
        };
    }

    public static string ExecutorMode() => "dotnet-task-pool";

    public static void RequestShutdown()
    {
        ActiveServer srv;
        lock (ServerRefLock)
        {
            srv = _activeServer;
        }
        if (srv != null)
        {
            srv.RequestStop();
        }
    }

    public static CancellationToken CurrentCancellationToken()
    {
        var ctx = RequestCtxLocal.Value;
        return ctx != null && ctx.CancelSource != null
            ? ctx.CancelSource.Token
            : CancellationToken.None;
    }

    // -------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------

    private static RequestContext CurrentCtx()
    {
        var ctx = RequestCtxLocal.Value;
        if (ctx == null)
        {
            ctx = new RequestContext();
            RequestCtxLocal.Value = ctx;
        }
        return ctx;
    }

    private static string EnvOr(string key, string fallback)
    {
        string val = Environment.GetEnvironmentVariable(key);
        return string.IsNullOrEmpty(val) ? fallback : val;
    }

    private static int NextSeq()
    {
        int v = Interlocked.Increment(ref _seq);
        return v == 0 ? Interlocked.Increment(ref _seq) : v;
    }

    private static byte[] ToBytes(object obj)
    {
        if (obj == null) return Array.Empty<byte>();
        if (obj is byte[] arr) return arr;
        if (obj is string s) return Encoding.UTF8.GetBytes(s);
        throw new ArgumentException("Expected byte[] for Octo.Bytes, got: " + obj.GetType().FullName);
    }

    // -------------------------------------------------------------------
    // RequestContext, Auto-SHM & W3C Trace Context
    // -------------------------------------------------------------------

    private sealed class RequestContext
    {
        public Dictionary<string, object> HttpCtx;
        public CancellationTokenSource CancelSource;
        public int TimeoutMs;
        public bool HasAutoShmOverride;
        public bool AutoShmOverride;
        public long LastAutoShmBytes;

        public RequestContext CopyForChild() => new RequestContext
        {
            HttpCtx = this.HttpCtx,
            CancelSource = this.CancelSource,
            TimeoutMs = this.TimeoutMs,
            HasAutoShmOverride = this.HasAutoShmOverride,
            AutoShmOverride = this.AutoShmOverride,
            LastAutoShmBytes = 0
        };
    }

    private static void InitAutoShmCfg()
    {
        if (_autoShmInit) return;
        string raw = EnvOr("OCTO_SHM_AUTO_BYTES", "").Trim();
        if (raw.Length > 0 && int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed))
        {
            _autoShmThreshold = parsed > 0 ? parsed : 0;
        }
        else
        {
            _autoShmThreshold = 65536;
        }
        _autoShmRunDirSet = EnvOr("OCTO_RUN_DIR", "").Length > 0;
        _defaultAutoShm = _autoShmThreshold > 0 && _autoShmRunDirSet;
        _autoShmInit = true;
    }

    private static string OctoShmDir()
    {
        string dir = EnvOr("OCTO_RUN_DIR", "/tmp/octopurs");
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static bool IsAutoShmAllowed()
    {
        InitAutoShmCfg();
        if (_autoShmThreshold <= 0 || !_autoShmRunDirSet) return false;
        var ctx = RequestCtxLocal.Value;
        return ctx != null && ctx.HasAutoShmOverride ? ctx.AutoShmOverride : _defaultAutoShm;
    }

    private static bool TargetIsLocalUnix(string target)
    {
        if (string.IsNullOrEmpty(target)) return false;
        return TargetUnixCache.GetOrAdd(target, t =>
        {
            string upper = t.ToUpperInvariant();
            var ep = ParseOctoAddr("OCTO_ADDR_" + upper, "OCTO_SOCK_" + upper);
            return ep != null && ep.IsUnix;
        });
    }

    public static bool PushAutoShmForTarget(string target)
    {
        InitAutoShmCfg();
        if (_autoShmThreshold <= 0 || !_autoShmRunDirSet) return false;
        var ctx = CurrentCtx();
        bool prev = ctx.HasAutoShmOverride ? ctx.AutoShmOverride : _defaultAutoShm;
        bool want = TargetIsLocalUnix(target);
        if (want == _defaultAutoShm)
        {
            ctx.HasAutoShmOverride = false;
        }
        else
        {
            ctx.HasAutoShmOverride = true;
            ctx.AutoShmOverride = want;
        }
        return prev;
    }

    public static void PopAutoShm(bool prev)
    {
        InitAutoShmCfg();
        if (_autoShmThreshold <= 0 || !_autoShmRunDirSet) return;
        var ctx = CurrentCtx();
        if (prev == _defaultAutoShm)
        {
            ctx.HasAutoShmOverride = false;
        }
        else
        {
            ctx.HasAutoShmOverride = true;
            ctx.AutoShmOverride = prev;
        }
    }

    private static bool IsValidAutoShmPath(string rawPath)
    {
        if (string.IsNullOrEmpty(rawPath) || rawPath.Contains("..", StringComparison.Ordinal)) return false;
        try
        {
            string clean = Path.GetFullPath(rawPath);
            string expectedDir = Path.GetFullPath(OctoShmDir()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            string parent = (Path.GetDirectoryName(clean) ?? "").TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (!string.Equals(parent, expectedDir, StringComparison.Ordinal)) return false;
            string name = Path.GetFileName(clean);
            return name.StartsWith("octo-abuf-", StringComparison.Ordinal) && name.EndsWith(".shm", StringComparison.Ordinal);
        }
        catch
        {
            return false;
        }
    }

    private static string WriteAutoShmFile(byte[] raw)
    {
        try
        {
            string dir = OctoShmDir();
            int pid = Environment.ProcessId;
            string path = Path.Combine(dir, "octo-abuf-dotnet-" + pid + "-" + NextSeq() + ".shm");
            File.WriteAllBytes(path, raw);
            if (!OperatingSystem.IsWindows())
            {
                try
                {
                    File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite);
                }
                catch
                {
                    // Best-effort 0600 permissions on POSIX filesystems.
                }
            }
            return path;
        }
        catch
        {
            return null;
        }
    }

    private static byte[] ReadAndUnlinkAutoShmFile(string rawPath, int byteLen)
    {
        if (!IsValidAutoShmPath(rawPath))
        {
            throw new InvalidOperationException("octopurs wire invalid auto-SHM path: " + rawPath);
        }
        try
        {
            if (byteLen == 0) return Array.Empty<byte>();
            byte[] data = File.ReadAllBytes(rawPath);
            if (data.Length != byteLen)
            {
                throw new InvalidOperationException(
                    "octopurs auto-SHM size mismatch " + rawPath + ": got " + data.Length + " want " + byteLen);
            }
            return data;
        }
        finally
        {
            try
            {
                if (File.Exists(rawPath)) File.Delete(rawPath);
            }
            catch
            {
                // Best-effort unlink.
            }
        }
    }

    // -------------------------------------------------------------------
    // Binary Writer / Reader (exact Octo.Wire little-endian layout)
    // -------------------------------------------------------------------

    private sealed class OctoWriter
    {
        private byte[] _buf = new byte[256];
        private int _len;

        private void Ensure(int extra)
        {
            int need = _len + extra;
            if (need <= _buf.Length) return;
            int cap = _buf.Length << 1;
            if (cap < need) cap = need;
            var next = new byte[cap];
            Buffer.BlockCopy(_buf, 0, next, 0, _len);
            _buf = next;
        }

        public void WriteU8(int v)
        {
            Ensure(1);
            _buf[_len++] = (byte)(v & 0xFF);
        }

        public void WriteI32(int v)
        {
            Ensure(4);
            BinaryPrimitives.WriteInt32LittleEndian(_buf.AsSpan(_len, 4), v);
            _len += 4;
        }

        public void WriteF64(double v)
        {
            Ensure(8);
            BinaryPrimitives.WriteDoubleLittleEndian(_buf.AsSpan(_len, 8), v);
            _len += 8;
        }

        public void WriteRaw(byte[] raw)
        {
            if (raw.Length == 0) return;
            Ensure(raw.Length);
            Buffer.BlockCopy(raw, 0, _buf, _len, raw.Length);
            _len += raw.Length;
        }

        public byte[] Finish()
        {
            if (_len == 0) return Array.Empty<byte>();
            var res = new byte[_len];
            Buffer.BlockCopy(_buf, 0, res, 0, _len);
            return res;
        }
    }

    private sealed class OctoReader
    {
        private readonly byte[] _buf;
        private int _pos;
        private int _depth;

        public OctoReader(byte[] data)
        {
            _buf = data ?? Array.Empty<byte>();
        }

        private void Need(int n)
        {
            if (n < 0 || _pos + n > _buf.Length)
            {
                throw new InvalidOperationException(
                    "octopurs wire EOF: need " + n + " bytes at " + _pos + "/" + _buf.Length);
            }
        }

        public int ReadU8()
        {
            Need(1);
            return _buf[_pos++];
        }

        public int ReadI32()
        {
            Need(4);
            int v = BinaryPrimitives.ReadInt32LittleEndian(_buf.AsSpan(_pos, 4));
            _pos += 4;
            return v;
        }

        public double ReadF64()
        {
            Need(8);
            double v = BinaryPrimitives.ReadDoubleLittleEndian(_buf.AsSpan(_pos, 8));
            _pos += 8;
            return v;
        }

        public byte[] Take(int n)
        {
            Need(n);
            if (n == 0) return Array.Empty<byte>();
            var slice = new byte[n];
            Buffer.BlockCopy(_buf, _pos, slice, 0, n);
            _pos += n;
            return slice;
        }

        public string TakeUtf8(int n)
        {
            Need(n);
            if (n == 0) return string.Empty;
            string s = Encoding.UTF8.GetString(_buf, _pos, n);
            _pos += n;
            return s;
        }

        public void EnterDepth()
        {
            _depth++;
            if (_depth > MaxWireDepth)
            {
                throw new InvalidOperationException("octopurs wire max recursion depth exceeded (64)");
            }
        }

        public void LeaveDepth()
        {
            if (_depth > 0) _depth--;
        }
    }

    public static object NewWriter() => new OctoWriter();

    public static byte[] FinishWriter(object w) => ((OctoWriter)w).Finish();

    public static void WriteU8(object w, int v) => ((OctoWriter)w).WriteU8(v);

    public static void WriteI32(object w, int v) => ((OctoWriter)w).WriteI32(v);

    public static void WriteF64(object w, double v) => ((OctoWriter)w).WriteF64(v);

    public static void WriteBool(object w, bool v) => ((OctoWriter)w).WriteU8(v ? 1 : 0);

    public static void WriteString(object w, string s)
    {
        byte[] raw = Encoding.UTF8.GetBytes(s ?? string.Empty);
        var writer = (OctoWriter)w;
        writer.WriteI32(raw.Length);
        writer.WriteRaw(raw);
    }

    public static void WriteBytes(object w, byte[] b)
    {
        byte[] raw = b ?? Array.Empty<byte>();
        var writer = (OctoWriter)w;
        int n = raw.Length;
        InitAutoShmCfg();
        if (_autoShmThreshold > 0 && n >= _autoShmThreshold && IsAutoShmAllowed())
        {
            string shmPath = WriteAutoShmFile(raw);
            if (shmPath != null)
            {
                byte[] pathBytes = Encoding.UTF8.GetBytes(shmPath);
                if (pathBytes.Length > 0 && pathBytes.Length <= 4096)
                {
                    writer.WriteI32(unchecked((int)(AutoShmFlagBit | (uint)pathBytes.Length)));
                    writer.WriteRaw(pathBytes);
                    writer.WriteI32(n);
                    if (EnvOr("OCTO_TRACE", "") == "1")
                    {
                        CurrentCtx().LastAutoShmBytes += n;
                    }
                    return;
                }
            }
        }
        writer.WriteI32(n);
        writer.WriteRaw(raw);
    }

    public static void WriteArrayBufferRaw(object w, byte[] b) => WriteBytes(w, b);

    public static object NewReader(byte[] b) => new OctoReader(b);

    public static void ReaderEnterDepth(object r) => ((OctoReader)r).EnterDepth();

    public static void ReaderLeaveDepth(object r) => ((OctoReader)r).LeaveDepth();

    public static int ReadU8(object r) => ((OctoReader)r).ReadU8();

    public static int ReadI32(object r) => ((OctoReader)r).ReadI32();

    public static double ReadF64(object r) => ((OctoReader)r).ReadF64();

    public static bool ReadBool(object r) => ((OctoReader)r).ReadU8() != 0;

    public static string ReadString(object r)
    {
        var reader = (OctoReader)r;
        int n = reader.ReadI32();
        if (n < 0) throw new InvalidOperationException("octopurs negative string length: " + n);
        return reader.TakeUtf8(n);
    }

    public static byte[] ReadBytes(object r)
    {
        var reader = (OctoReader)r;
        int hdr = reader.ReadI32();
        if ((unchecked((uint)hdr) & AutoShmFlagBit) != 0u)
        {
            int pLen = hdr & 0x7FFFFFFF;
            if (pLen <= 0 || pLen > 4096)
            {
                throw new InvalidOperationException("octopurs invalid auto-SHM path length: " + pLen);
            }
            string path = reader.TakeUtf8(pLen);
            int bLen = reader.ReadI32();
            if (bLen < 0)
            {
                throw new InvalidOperationException("octopurs invalid auto-SHM byte length: " + bLen);
            }
            return ReadAndUnlinkAutoShmFile(path, bLen);
        }
        if (hdr < 0) throw new InvalidOperationException("octopurs negative bytes length: " + hdr);
        return reader.Take(hdr);
    }

    public static byte[] ReadArrayBufferRaw(object r) => ReadBytes(r);

    // -------------------------------------------------------------------
    // Bytes helpers
    // -------------------------------------------------------------------

    public static byte[] BytesFromUtf8(string s) => Encoding.UTF8.GetBytes(s ?? string.Empty);

    public static string BytesToUtf8(byte[] b) => Encoding.UTF8.GetString(b ?? Array.Empty<byte>());

    public static byte[] BytesFromHex(string s)
    {
        string clean = (s ?? string.Empty).Trim();
        int n = clean.Length & ~1;
        if (n == 0) return Array.Empty<byte>();
        var outBytes = new byte[n / 2];
        for (int i = 0; i < n; i += 2)
        {
            int hi = HexVal(clean[i]);
            int lo = HexVal(clean[i + 1]);
            if (hi < 0 || lo < 0) throw new ArgumentException("Invalid hex character in bytesFromHex");
            outBytes[i / 2] = (byte)((hi << 4) | lo);
        }
        return outBytes;
    }

    private static int HexVal(char c)
    {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
        if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
        return -1;
    }

    public static string BytesToHex(byte[] b)
    {
        if (b == null || b.Length == 0) return string.Empty;
        return Convert.ToHexString(b).ToLowerInvariant();
    }

    public static int BytesLength(byte[] b) => b == null ? 0 : b.Length;

    public static byte[] BytesConcat(byte[] a, byte[] b)
    {
        byte[] ba = a ?? Array.Empty<byte>();
        byte[] bb = b ?? Array.Empty<byte>();
        if (ba.Length == 0) return bb;
        if (bb.Length == 0) return ba;
        var res = new byte[ba.Length + bb.Length];
        Buffer.BlockCopy(ba, 0, res, 0, ba.Length);
        Buffer.BlockCopy(bb, 0, res, ba.Length, bb.Length);
        return res;
    }

    // -------------------------------------------------------------------
    // Octo.Shm file-backed shared buffers
    // -------------------------------------------------------------------

    public static IReadOnlyDictionary<string, object> ShmWriteImpl(byte[] b)
    {
        byte[] raw = b ?? Array.Empty<byte>();
        string dir = OctoShmDir();
        string path = Path.Combine(dir, "shm-dotnet-" + Environment.ProcessId + "-" + NextSeq() + ".bin");
        File.WriteAllBytes(path, raw);
        return new Dictionary<string, object>(2)
        {
            ["path"] = path,
            ["byteLen"] = raw.Length
        };
    }

    public static byte[] ShmReadImpl(IReadOnlyDictionary<string, object> refObj)
    {
        int byteLen = Convert.ToInt32(refObj["byteLen"], CultureInfo.InvariantCulture);
        if (byteLen <= 0) return Array.Empty<byte>();
        string path = (string)refObj["path"];
        byte[] all = File.ReadAllBytes(path);
        if (all.Length == byteLen) return all;
        var res = new byte[byteLen];
        Buffer.BlockCopy(all, 0, res, 0, Math.Min(all.Length, byteLen));
        return res;
    }

    public static void ShmUnlinkImpl(IReadOnlyDictionary<string, object> refObj)
    {
        if (refObj != null && refObj.TryGetValue("path", out var p) && p is string s && s.Length > 0)
        {
            try
            {
                if (File.Exists(s)) File.Delete(s);
            }
            catch
            {
                // Best-effort unlink.
            }
        }
    }

    // -------------------------------------------------------------------
    // W3C Trace Context, HttpContext, Push Relay & Shutdown Hooks
    // -------------------------------------------------------------------

    private static bool IsLowerHex(string s)
    {
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
        }
        return true;
    }

    private static bool IsAllZero(string s)
    {
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] != '0') return false;
        }
        return true;
    }

    private static string[] ParseW3cTraceparent(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return null;
        string[] parts = raw.Trim().ToLowerInvariant().Split('-');
        if (parts.Length != 4) return null;
        string ver = parts[0], tid = parts[1], pid = parts[2], fl = parts[3];
        if (ver.Length != 2 || ver == "ff" || !IsLowerHex(ver)) return null;
        if (tid.Length != 32 || !IsLowerHex(tid) || IsAllZero(tid)) return null;
        if (pid.Length != 16 || !IsLowerHex(pid) || IsAllZero(pid)) return null;
        if (fl.Length != 2 || !IsLowerHex(fl)) return null;
        return parts;
    }

    private static string RandomHexBytes(int count)
    {
        byte[] b = RandomNumberGenerator.GetBytes(count);
        bool allZero = true;
        for (int i = 0; i < b.Length; i++)
        {
            if (b[i] != 0) { allZero = false; break; }
        }
        if (allZero && b.Length > 0) b[b.Length - 1] = 1;
        return BytesToHex(b);
    }

    private readonly struct TracePayload
    {
        public readonly byte Flags;
        public readonly byte[] Payload;
        public readonly string ChildSpan;
        public readonly Dictionary<string, object> HttpCtx;

        public TracePayload(byte flags, byte[] payload, string childSpan, Dictionary<string, object> httpCtx)
        {
            Flags = flags;
            Payload = payload;
            ChildSpan = childSpan;
            HttpCtx = httpCtx;
        }
    }

    private static Dictionary<string, object> EmptyHttpContext() => new Dictionary<string, object>(10)
    {
        ["method"] = "",
        ["path"] = "",
        ["authBearer"] = "",
        ["sessionCookie"] = "",
        ["userAgent"] = "",
        ["remoteAddr"] = "",
        ["traceId"] = "",
        ["traceparent"] = "",
        ["tracestate"] = "",
        ["clientId"] = ""
    };

    private static TracePayload MakeOutgoingTracePayload(byte baseFlags, byte[] payload)
    {
        var ctx = RequestCtxLocal.Value;
        var http = ctx != null ? ctx.HttpCtx : null;
        string tp = (http != null && http.TryGetValue("traceparent", out var tpObj) && tpObj is string tpStr && tpStr.Length > 0)
            ? tpStr
            : EnvOr("OCTO_TRACEPARENT", "").Trim();
        string ts = (http != null && http.TryGetValue("tracestate", out var tsObj) && tsObj is string tsStr && tsStr.Length > 0)
            ? tsStr
            : (tp.Length > 0 ? EnvOr("OCTO_TRACESTATE", "").Trim() : "");
        string[] parsed = ParseW3cTraceparent(tp);
        if (parsed == null)
        {
            return new TracePayload(baseFlags, payload, "", http);
        }
        string tid = parsed[1];
        string fl = parsed[3];
        string childSpan = RandomHexBytes(8);
        byte[] childTp = Encoding.UTF8.GetBytes("00-" + tid + "-" + childSpan + "-" + fl);
        byte[] tsBytes = Encoding.UTF8.GetBytes(ts);
        if (tsBytes.Length > 4096)
        {
            var trimmed = new byte[4096];
            Buffer.BlockCopy(tsBytes, 0, trimmed, 0, 4096);
            tsBytes = trimmed;
        }
        var outBuf = new byte[2 + childTp.Length + 2 + tsBytes.Length + payload.Length];
        BinaryPrimitives.WriteUInt16LittleEndian(outBuf.AsSpan(0, 2), (ushort)childTp.Length);
        Buffer.BlockCopy(childTp, 0, outBuf, 2, childTp.Length);
        int off = 2 + childTp.Length;
        BinaryPrimitives.WriteUInt16LittleEndian(outBuf.AsSpan(off, 2), (ushort)tsBytes.Length);
        Buffer.BlockCopy(tsBytes, 0, outBuf, off + 2, tsBytes.Length);
        Buffer.BlockCopy(payload, 0, outBuf, off + 2 + tsBytes.Length, payload.Length);
        return new TracePayload((byte)(baseFlags | FlagTraceCtx), outBuf, childSpan, http);
    }

    private static TracePayload UnpackIncomingTracePayload(byte flags, byte[] payload)
    {
        if ((flags & FlagTraceCtx) == 0)
        {
            return new TracePayload(flags, payload, "", null);
        }
        byte baseFlags = (byte)(flags & ~FlagTraceCtx);
        if (payload.Length < 4)
        {
            return new TracePayload(baseFlags, payload, "", null);
        }
        int tpLen = BinaryPrimitives.ReadUInt16LittleEndian(payload.AsSpan(0, 2));
        if (2 + tpLen + 2 > payload.Length)
        {
            return new TracePayload(baseFlags, payload, "", null);
        }
        string tp = Encoding.UTF8.GetString(payload, 2, tpLen);
        int off = 2 + tpLen;
        int tsLen = BinaryPrimitives.ReadUInt16LittleEndian(payload.AsSpan(off, 2));
        if (off + 2 + tsLen > payload.Length)
        {
            return new TracePayload(baseFlags, payload, "", null);
        }
        string ts = Encoding.UTF8.GetString(payload, off + 2, tsLen);
        int bodyOff = off + 2 + tsLen;
        int bodyLen = payload.Length - bodyOff;
        var body = bodyLen > 0 ? new byte[bodyLen] : Array.Empty<byte>();
        if (bodyLen > 0) Buffer.BlockCopy(payload, bodyOff, body, 0, bodyLen);
        string[] parsed = ParseW3cTraceparent(tp);
        string tid = parsed != null ? parsed[1] : "";
        var http = EmptyHttpContext();
        http["traceId"] = tid;
        http["traceparent"] = tp;
        http["tracestate"] = ts;
        return new TracePayload(baseFlags, body, "", http);
    }

    public static IReadOnlyDictionary<string, object> GetHttpContextImpl()
    {
        var ctx = RequestCtxLocal.Value;
        return ctx != null && ctx.HttpCtx != null ? ctx.HttpCtx : EmptyHttpContext();
    }

    public static void SetBrowserAuthTokenImpl(string ignored) { }
    public static void BindClientUserImpl(string ignored) { }
    public static void JoinClientTopicImpl(string ignored) { }
    public static void LeaveClientTopicImpl(string ignored) { }
    public static void RegisterBrowserPushImpl(int ignoredPushId, Action<byte[]> ignoredHandler) { }
    public static int SubscribeChannelImpl(string ignoredChannel, Action<byte[]> ignoredHandler) => 0;
    public static void UnsubscribeChannelImpl(int ignoredSubId) { }

    public static void BrowserPushImpl(int audKind, string audKey, int frameKind, string routeKey, byte[] payload)
    {
        var ep = ParseOctoAddr("OCTO_PUSH_ADDR", "");
        if (ep == null) return;
        byte[] ak = Encoding.UTF8.GetBytes(audKey ?? string.Empty);
        byte[] rk = Encoding.UTF8.GetBytes(routeKey ?? string.Empty);
        byte[] pl = payload ?? Array.Empty<byte>();
        var pkt = new byte[1 + 2 + ak.Length + 1 + 2 + rk.Length + 4 + pl.Length];
        int o = 0;
        pkt[o++] = (byte)(audKind & 0xFF);
        BinaryPrimitives.WriteUInt16LittleEndian(pkt.AsSpan(o, 2), (ushort)ak.Length); o += 2;
        Buffer.BlockCopy(ak, 0, pkt, o, ak.Length); o += ak.Length;
        pkt[o++] = (byte)(frameKind & 0xFF);
        BinaryPrimitives.WriteUInt16LittleEndian(pkt.AsSpan(o, 2), (ushort)rk.Length); o += 2;
        Buffer.BlockCopy(rk, 0, pkt, o, rk.Length); o += rk.Length;
        BinaryPrimitives.WriteInt32LittleEndian(pkt.AsSpan(o, 4), pl.Length); o += 4;
        Buffer.BlockCopy(pl, 0, pkt, o, pl.Length);
        try
        {
            using var sock = ConnectAddr(ep);
            SendAllSync(sock, pkt);
        }
        catch
        {
            // Best-effort relay push.
        }
    }

    public static void RegisterShutdownHook(Action hook)
    {
        if (hook == null) return;
        lock (HooksLock)
        {
            ShutdownHooks.Add(hook);
        }
    }

    private static void RunShutdownHooks()
    {
        List<Action> snapshot;
        lock (HooksLock)
        {
            snapshot = new List<Action>(ShutdownHooks);
            ShutdownHooks.Clear();
        }
        for (int i = snapshot.Count - 1; i >= 0; i--)
        {
            try
            {
                snapshot[i]();
            }
            catch
            {
                // Continue running remaining destructors.
            }
        }
        CloseAllResourceHandles();
        CloseAllNamedResources();
    }

    // -------------------------------------------------------------------
    // Parallel Latch, parRunTwo, Cancellation & Scoped Timeouts
    // -------------------------------------------------------------------

    private sealed class ParLatchState
    {
        private int _remaining;
        public ParLatchState(int n) { _remaining = n; }
        public bool CountDown() => Interlocked.Decrement(ref _remaining) == 0;
    }

    public static object NewParLatch(int n) => new ParLatchState(n);

    public static bool CountDownParLatch(object latch) => ((ParLatchState)latch).CountDown();

    public static void ParRunTwo(Action actionA, Action actionB)
    {
        var parent = RequestCtxLocal.Value;
        var ctxA = parent == null ? new RequestContext() : parent.CopyForChild();
        var ctxB = parent == null ? new RequestContext() : parent.CopyForChild();
        var tA = Task.Run(() =>
        {
            RequestCtxLocal.Value = ctxA;
            try { actionA(); }
            finally { RequestCtxLocal.Value = null; }
        });
        var tB = Task.Run(() =>
        {
            RequestCtxLocal.Value = ctxB;
            try { actionB(); }
            finally { RequestCtxLocal.Value = null; }
        });
        Task.WhenAll(tA, tB).GetAwaiter().GetResult();
    }

    public static bool IsCancelledImpl()
    {
        var ctx = RequestCtxLocal.Value;
        return ctx != null && ctx.CancelSource != null && ctx.CancelSource.IsCancellationRequested;
    }

    public static int PushTimeoutMs(int ms)
    {
        var ctx = CurrentCtx();
        int prev = ctx.TimeoutMs;
        ctx.TimeoutMs = ms > 0 ? ms : 0;
        return prev;
    }

    public static void PopTimeoutMs(int prev)
    {
        var ctx = CurrentCtx();
        ctx.TimeoutMs = prev > 0 ? prev : 0;
    }

    public static int GetTimeoutMs()
    {
        var ctx = RequestCtxLocal.Value;
        return ctx == null ? 0 : ctx.TimeoutMs;
    }

    public static void RunWithTimeoutMs(int ms, Action action)
    {
        int prev = PushTimeoutMs(ms);
        try
        {
            action();
        }
        finally
        {
            PopTimeoutMs(prev);
        }
    }

    // -------------------------------------------------------------------
    // Octo.Resource: Warm Singleton Cache & LIFO Handle Registry
    // -------------------------------------------------------------------

    private sealed class NamedResourceEntry
    {
        public readonly object Value;
        private readonly Action<object> _releaseFn;
        private int _closed;

        public NamedResourceEntry(object value, Action<object> releaseFn)
        {
            Value = value;
            _releaseFn = releaseFn;
        }

        public void CloseOnce()
        {
            if (_releaseFn != null && Interlocked.CompareExchange(ref _closed, 1, 0) == 0)
            {
                _releaseFn(Value);
            }
        }
    }

    private sealed class HandleEntry
    {
        public readonly object Value;
        private readonly Action<object> _releaseFn;
        private int _closed;

        public HandleEntry(object value, Action<object> releaseFn)
        {
            Value = value;
            _releaseFn = releaseFn;
        }

        public bool IsClosed => Volatile.Read(ref _closed) != 0;

        public void CloseOnce()
        {
            if (_releaseFn != null && Interlocked.CompareExchange(ref _closed, 1, 0) == 0)
            {
                _releaseFn(Value);
            }
        }
    }

    private sealed class HandlePoolState
    {
        public readonly ConcurrentDictionary<int, HandleEntry> Entries = new ConcurrentDictionary<int, HandleEntry>();
        public readonly ConcurrentStack<int> LifoOrder = new ConcurrentStack<int>();
    }

    public static object AcquireNamedResource(string name, Func<object> acquireEff, Action<object> releaseFn)
    {
        var lazy = NamedResources.GetOrAdd(
            name,
            _ => new Lazy<NamedResourceEntry>(
                () => new NamedResourceEntry(acquireEff(), releaseFn),
                LazyThreadSafetyMode.ExecutionAndPublication));
        try
        {
            return lazy.Value.Value;
        }
        catch
        {
            NamedResources.TryRemove(new KeyValuePair<string, Lazy<NamedResourceEntry>>(name, lazy));
            throw;
        }
    }

    public static int AllocResourceHandle(string poolName, object value, Action<object> releaseFn)
    {
        int id = Interlocked.Increment(ref _nextHandleId);
        var pool = HandlePools.GetOrAdd(poolName, _ => new HandlePoolState());
        pool.Entries[id] = new HandleEntry(value, releaseFn);
        pool.LifoOrder.Push(id);
        return id;
    }

    public static object DerefResourceHandle(string poolName, int handleId)
    {
        if (!HandlePools.TryGetValue(poolName, out var pool)
            || !pool.Entries.TryGetValue(handleId, out var entry)
            || entry.IsClosed)
        {
            throw new InvalidOperationException(
                "Invalid or released octopurs handle #" + handleId + " in pool " + poolName);
        }
        return entry.Value;
    }

    public static bool CloseResourceHandle(string poolName, int handleId)
    {
        if (!HandlePools.TryGetValue(poolName, out var pool)) return false;
        if (!pool.Entries.TryRemove(handleId, out var removed)) return false;
        removed.CloseOnce();
        return true;
    }

    public static int ActiveResourceHandleCount(string poolName)
    {
        return HandlePools.TryGetValue(poolName, out var pool) ? pool.Entries.Count : 0;
    }

    private static void CloseAllResourceHandles()
    {
        foreach (var kv in HandlePools)
        {
            var pool = kv.Value;
            while (pool.LifoOrder.TryPop(out int id))
            {
                if (pool.Entries.TryRemove(id, out var removed))
                {
                    try { removed.CloseOnce(); } catch { }
                }
            }
            foreach (var id in pool.Entries.Keys)
            {
                if (pool.Entries.TryRemove(id, out var removed))
                {
                    try { removed.CloseOnce(); } catch { }
                }
            }
        }
    }

    private static void CloseAllNamedResources()
    {
        foreach (var name in NamedResources.Keys)
        {
            if (NamedResources.TryRemove(name, out var lazy) && lazy.IsValueCreated)
            {
                try { lazy.Value.CloseOnce(); } catch { }
            }
        }
    }

    // -------------------------------------------------------------------
    // Endpoint Parsing, Low-Level Framing & Handshake
    // -------------------------------------------------------------------

    private sealed class OctoEndpoint
    {
        public readonly bool IsUnix;
        public readonly string UnixPath;
        public readonly string Host;
        public readonly int Port;

        private OctoEndpoint(bool isUnix, string unixPath, string host, int port)
        {
            IsUnix = isUnix;
            UnixPath = unixPath;
            Host = host;
            Port = port;
        }

        public static OctoEndpoint Unix(string path) => new OctoEndpoint(true, path, "", 0);
        public static OctoEndpoint Tcp(string host, int port) => new OctoEndpoint(false, "", host, port);
    }

    private static OctoEndpoint ParseOctoAddr(string primaryEnv, string legacyEnv)
    {
        string raw = EnvOr(primaryEnv, "");
        if (raw.Length == 0 && !string.IsNullOrEmpty(legacyEnv))
        {
            raw = EnvOr(legacyEnv, "");
        }
        if (raw.Length == 0) return null;
        if (raw.StartsWith("tcp://", StringComparison.Ordinal))
        {
            string rest = raw.Substring(6);
            int idx = rest.LastIndexOf(':');
            if (idx < 0 || idx + 1 >= rest.Length) return null;
            string host = rest.Substring(0, idx);
            if (host.Length == 0) host = "127.0.0.1";
            int port = int.Parse(rest.Substring(idx + 1), CultureInfo.InvariantCulture);
            return OctoEndpoint.Tcp(host, port);
        }
        if (raw.StartsWith("unix://", StringComparison.Ordinal))
        {
            return OctoEndpoint.Unix(raw.Substring(7));
        }
        return OctoEndpoint.Unix(raw);
    }

    private static Socket ConnectAddr(OctoEndpoint ep)
    {
        if (ep.IsUnix)
        {
            var sock = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            try
            {
                sock.Connect(new UnixDomainSocketEndPoint(ep.UnixPath));
                return sock;
            }
            catch
            {
                sock.Dispose();
                throw;
            }
        }
        var ip = IPAddress.TryParse(ep.Host, out var parsedIp) ? parsedIp : Dns.GetHostAddresses(ep.Host)[0];
        var tcpSock = new Socket(ip.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            tcpSock.NoDelay = true;
            tcpSock.Connect(new IPEndPoint(ip, ep.Port));
            return tcpSock;
        }
        catch
        {
            tcpSock.Dispose();
            throw;
        }
    }

    private static void SendAllSync(Socket sock, byte[] data)
    {
        int sent = 0;
        while (sent < data.Length)
        {
            int n = sock.Send(data, sent, data.Length - sent, SocketFlags.None);
            if (n <= 0) throw new IOException("octopurs socket closed during send");
            sent += n;
        }
    }

    private static async Task SendAllAsync(Socket sock, byte[] data, CancellationToken ct)
    {
        int sent = 0;
        while (sent < data.Length)
        {
            int n = await sock.SendAsync(new ReadOnlyMemory<byte>(data, sent, data.Length - sent), SocketFlags.None, ct).ConfigureAwait(false);
            if (n <= 0) throw new IOException("octopurs socket closed during send");
            sent += n;
        }
    }

    private static byte[] RecvExactSync(Socket sock, int n, int timeoutMs)
    {
        if (n == 0) return Array.Empty<byte>();
        sock.ReceiveTimeout = timeoutMs > 0 ? timeoutMs : 0;
        var buf = new byte[n];
        int got = 0;
        while (got < n)
        {
            int read = sock.Receive(buf, got, n - got, SocketFlags.None);
            if (read <= 0) throw new IOException("octopurs socket closed (EOF)");
            got += read;
        }
        return buf;
    }

    private static async Task<byte[]> RecvExactAsync(Socket sock, int n, CancellationToken ct)
    {
        if (n == 0) return Array.Empty<byte>();
        var buf = new byte[n];
        int got = 0;
        while (got < n)
        {
            int read = await sock.ReceiveAsync(new Memory<byte>(buf, got, n - got), SocketFlags.None, ct).ConfigureAwait(false);
            if (read <= 0) throw new IOException("octopurs socket closed (EOF)");
            got += read;
        }
        return buf;
    }

    private readonly struct Frame
    {
        public readonly int ReqId;
        public readonly int OpId;
        public readonly byte Flags;
        public readonly byte Status;
        public readonly byte[] Payload;

        public Frame(int reqId, int opId, byte flags, byte status, byte[] payload)
        {
            ReqId = reqId;
            OpId = opId;
            Flags = flags;
            Status = status;
            Payload = payload;
        }
    }

    private static byte[] EncodeFrame(int reqId, int opId, byte flags, byte status, byte[] payload)
    {
        int plen = payload == null ? 0 : payload.Length;
        var buf = new byte[FrameHeaderBytes + plen];
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(0, 4), (uint)plen);
        BinaryPrimitives.WriteUInt32LittleEndian(buf.AsSpan(4, 4), unchecked((uint)reqId));
        BinaryPrimitives.WriteUInt16LittleEndian(buf.AsSpan(8, 2), (ushort)(opId & 0xFFFF));
        buf[10] = flags;
        buf[11] = status;
        if (plen > 0)
        {
            Buffer.BlockCopy(payload, 0, buf, FrameHeaderBytes, plen);
        }
        return buf;
    }

    private static Frame ReadFrameSync(Socket sock, int timeoutMs)
    {
        byte[] hdr = RecvExactSync(sock, FrameHeaderBytes, timeoutMs);
        uint plenU = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(0, 4));
        if (plenU > int.MaxValue) throw new IOException("octopurs invalid frame length: " + plenU);
        int plen = (int)plenU;
        int reqId = unchecked((int)BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(4, 4)));
        int opId = BinaryPrimitives.ReadUInt16LittleEndian(hdr.AsSpan(8, 2));
        byte flags = hdr[10];
        byte status = hdr[11];
        byte[] body = plen > 0 ? RecvExactSync(sock, plen, timeoutMs) : Array.Empty<byte>();
        return new Frame(reqId, opId, flags, status, body);
    }

    private static async Task<Frame> ReadFrameAsync(Socket sock, CancellationToken ct)
    {
        byte[] hdr = await RecvExactAsync(sock, FrameHeaderBytes, ct).ConfigureAwait(false);
        uint plenU = BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(0, 4));
        if (plenU > int.MaxValue) throw new IOException("octopurs invalid frame length: " + plenU);
        int plen = (int)plenU;
        int reqId = unchecked((int)BinaryPrimitives.ReadUInt32LittleEndian(hdr.AsSpan(4, 4)));
        int opId = BinaryPrimitives.ReadUInt16LittleEndian(hdr.AsSpan(8, 2));
        byte flags = hdr[10];
        byte status = hdr[11];
        byte[] body = plen > 0
            ? await RecvExactAsync(sock, plen, ct).ConfigureAwait(false)
            : Array.Empty<byte>();
        return new Frame(reqId, opId, flags, status, body);
    }

    private static void ClientHandshakeSync(Socket sock, int timeoutMs)
    {
        byte[] hash = Encoding.UTF8.GetBytes(EnvOr("OCTO_SCHEMA_HASH", ""));
        var outBuf = new byte[7 + hash.Length];
        Buffer.BlockCopy(Magic, 0, outBuf, 0, 4);
        outBuf[4] = ProtoVersion;
        BinaryPrimitives.WriteUInt16LittleEndian(outBuf.AsSpan(5, 2), (ushort)hash.Length);
        Buffer.BlockCopy(hash, 0, outBuf, 7, hash.Length);
        SendAllSync(sock, outBuf);

        byte[] st = RecvExactSync(sock, 1, timeoutMs);
        if (st[0] != 0)
        {
            byte[] lenBytes = RecvExactSync(sock, 2, timeoutMs);
            int msgLen = BinaryPrimitives.ReadUInt16LittleEndian(lenBytes.AsSpan(0, 2));
            string msg = msgLen > 0
                ? Encoding.UTF8.GetString(RecvExactSync(sock, msgLen, timeoutMs))
                : "";
            throw new InvalidOperationException("octopurs handshake rejected: " + msg);
        }
    }

    private static async Task<bool> ServerHandshakeAsync(Socket sock, CancellationToken serverCt)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(serverCt);
        cts.CancelAfter(TimeSpan.FromSeconds(10));
        try
        {
            byte[] hdr = await RecvExactAsync(sock, 7, cts.Token).ConfigureAwait(false);
            int hashLen = BinaryPrimitives.ReadUInt16LittleEndian(hdr.AsSpan(5, 2));
            byte[] hashBytes = hashLen > 0
                ? await RecvExactAsync(sock, hashLen, cts.Token).ConfigureAwait(false)
                : Array.Empty<byte>();
            bool magicOk = hdr[0] == Magic[0] && hdr[1] == Magic[1]
                && hdr[2] == Magic[2] && hdr[3] == Magic[3]
                && hdr[4] == ProtoVersion;
            if (!magicOk)
            {
                await SendHandshakeErrorAsync(sock, "invalid protocol magic or version", cts.Token).ConfigureAwait(false);
                return false;
            }
            string expected = EnvOr("OCTO_SCHEMA_HASH", "");
            string got = Encoding.UTF8.GetString(hashBytes);
            if (expected.Length > 0 && !string.Equals(expected, got, StringComparison.Ordinal))
            {
                await SendHandshakeErrorAsync(sock, "schema hash mismatch: got " + got + " expected " + expected, cts.Token).ConfigureAwait(false);
                return false;
            }
            await SendAllAsync(sock, new byte[] { 0x00 }, cts.Token).ConfigureAwait(false);
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static async Task SendHandshakeErrorAsync(Socket sock, string message, CancellationToken ct)
    {
        try
        {
            byte[] msg = Encoding.UTF8.GetBytes(message ?? string.Empty);
            var outBuf = new byte[3 + msg.Length];
            outBuf[0] = 0x01;
            BinaryPrimitives.WriteUInt16LittleEndian(outBuf.AsSpan(1, 2), (ushort)msg.Length);
            Buffer.BlockCopy(msg, 0, outBuf, 3, msg.Length);
            await SendAllAsync(sock, outBuf, ct).ConfigureAwait(false);
        }
        catch
        {
            // Peer already closed.
        }
    }

    private static int CallTimeoutMs()
    {
        int baseMs = 30000;
        string raw = EnvOr("OCTO_CALL_TIMEOUT_MS", "").Trim();
        if (raw.Length > 0 && int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) && parsed > 0)
        {
            baseMs = parsed;
        }
        var ctx = RequestCtxLocal.Value;
        int scoped = ctx == null ? 0 : ctx.TimeoutMs;
        return scoped > 0 && scoped < baseMs ? scoped : baseMs;
    }

    private static int StreamWindowSize()
    {
        string raw = EnvOr("OCTO_STREAM_WINDOW", "").Trim();
        if (raw.Length > 0 && int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out int parsed) && parsed > 0)
        {
            return parsed;
        }
        return 64;
    }

    private static void EmitRpcMetric(string selfName, string target, int opId, string status, double ms)
    {
        if (!_metricsInit)
        {
            lock (MetricsLock)
            {
                if (!_metricsInit)
                {
                    string raw = EnvOr("OCTO_METRICS_UDP", "").Trim();
                    int idx = raw.LastIndexOf(':');
                    if (idx > 0 && idx + 1 < raw.Length)
                    {
                        try
                        {
                            string host = raw.Substring(0, idx);
                            int port = int.Parse(raw.Substring(idx + 1), CultureInfo.InvariantCulture);
                            var ip = string.IsNullOrEmpty(host) ? IPAddress.Loopback : IPAddress.Parse(host);
                            _metricsSocket = new Socket(ip.AddressFamily, SocketType.Dgram, ProtocolType.Udp);
                            _metricsEndPoint = new IPEndPoint(ip, port);
                        }
                        catch
                        {
                            _metricsSocket = null;
                            _metricsEndPoint = null;
                        }
                    }
                    _metricsInit = true;
                }
            }
        }
        if (_metricsSocket != null && _metricsEndPoint != null)
        {
            try
            {
                string line = string.Format(
                    CultureInfo.InvariantCulture,
                    "{0} {1} {2} {3} {4:F4}\n",
                    selfName, target, opId, status, ms);
                byte[] payload = Encoding.UTF8.GetBytes(line);
                _metricsSocket.SendTo(payload, _metricsEndPoint);
            }
            catch
            {
                // Best-effort UDP metric.
            }
        }
    }

    // -------------------------------------------------------------------
    // Client Connection Pool & RPCs
    // -------------------------------------------------------------------

    private static void CloseQuietly(Socket sock)
    {
        if (sock != null)
        {
            try { sock.Dispose(); } catch { }
        }
    }

    private static void InvalidatePeerPool(string target)
    {
        if (PeerPool.TryRemove(target, out var stack))
        {
            while (stack.TryPop(out var sock))
            {
                CloseQuietly(sock);
            }
        }
    }

    private static Socket DialPeer(string target, int timeoutMs)
    {
        string upper = target.ToUpperInvariant();
        var ep = ParseOctoAddr("OCTO_ADDR_" + upper, "OCTO_SOCK_" + upper);
        if (ep == null) throw new InvalidOperationException("missing OCTO_ADDR_" + upper);

        string lastErr = "unknown error";
        for (int i = 0; i < 100; i++)
        {
            Socket sock = null;
            try
            {
                sock = ConnectAddr(ep);
                ClientHandshakeSync(sock, Math.Min(timeoutMs, 5000));
                return sock;
            }
            catch (InvalidOperationException hsErr)
            {
                CloseQuietly(sock);
                if (hsErr.Message.Contains("handshake rejected:", StringComparison.Ordinal)) throw;
                lastErr = hsErr.Message;
            }
            catch (Exception ex)
            {
                CloseQuietly(sock);
                lastErr = ex.Message;
            }
            Thread.Sleep(25);
        }
        throw new IOException("connect (" + target + "): " + lastErr);
    }

    private static Socket BorrowPeer(string target, int timeoutMs)
    {
        if (PeerPool.TryGetValue(target, out var stack))
        {
            while (stack.TryPop(out var sock))
            {
                if (sock != null && sock.Connected) return sock;
                CloseQuietly(sock);
            }
        }
        return DialPeer(target, timeoutMs);
    }

    private static void ReturnPeer(string target, Socket sock)
    {
        if (sock == null || !sock.Connected)
        {
            CloseQuietly(sock);
            return;
        }
        var stack = PeerPool.GetOrAdd(target, _ => new ConcurrentStack<Socket>());
        if (stack.Count < MaxPoolPerTarget)
        {
            stack.Push(sock);
            return;
        }
        CloseQuietly(sock);
    }

    public static void CallUdsImpl(
        string target,
        int opId,
        string site,
        byte[] payloadObj,
        Action<string> onErr,
        Action<byte[]> onOk)
    {
        long t0 = Stopwatch.GetTimestamp();
        var ctx = RequestCtxLocal.Value;
        long autoShmBytes = ctx == null ? 0L : ctx.LastAutoShmBytes;
        if (ctx != null) ctx.LastAutoShmBytes = 0L;
        byte[] pl = payloadObj ?? Array.Empty<byte>();
        var outgoing = MakeOutgoingTracePayload(FlagUnary, pl);
        int timeoutMs = CallTimeoutMs();
        string selfName = EnvOr("OCTO_SELF", "dotnet");
        string lastErr = "unknown error";

        for (int attempt = 0; attempt < 6; attempt++)
        {
            if (attempt > 0) Thread.Sleep(Math.Min(50 * attempt, 250));
            Socket sock = null;
            int reqId = 0;
            try
            {
                sock = BorrowPeer(target, timeoutMs);
                reqId = NextSeq();
                SendAllSync(sock, EncodeFrame(reqId, opId, outgoing.Flags, 0, outgoing.Payload));
                var reply = ReadFrameSync(sock, timeoutMs);
                ReturnPeer(target, sock);
                double ms = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
                if (reply.Status != 0)
                {
                    EmitRpcMetric(selfName, target, opId, "error", ms);
                    onErr(Encoding.UTF8.GetString(reply.Payload));
                    return;
                }
                EmitRpcMetric(selfName, target, opId, "ok", ms);
                if (EnvOr("OCTO_TRACE", "") == "1")
                {
                    string tid = outgoing.HttpCtx != null && outgoing.HttpCtx.TryGetValue("traceId", out var tObj) && tObj is string ts ? ts : "";
                    string traceTag = tid.Length > 0 && outgoing.ChildSpan.Length > 0
                        ? " trace=" + tid + " span=" + outgoing.ChildSpan
                        : (tid.Length > 0 ? " trace=" + tid : (outgoing.ChildSpan.Length > 0 ? " span=" + outgoing.ChildSpan : ""));
                    string abTag = autoShmBytes > 0 ? " [auto-shm=" + autoShmBytes + "B]" : "";
                    Console.Error.WriteLine(string.Format(
                        CultureInfo.InvariantCulture,
                        "[ipc] {0} -> {1}#{2} ({3}){4}{5} in={6}B out={7}B {8:F3}ms",
                        selfName, target, opId, site, traceTag, abTag, pl.Length, reply.Payload.Length, ms));
                }
                onOk(reply.Payload);
                return;
            }
            catch (SocketException se) when (se.SocketErrorCode == SocketError.TimedOut)
            {
                if (sock != null && reqId != 0)
                {
                    try { SendAllSync(sock, EncodeFrame(reqId, opId, FlagCancel, 0, Array.Empty<byte>())); } catch { }
                }
                CloseQuietly(sock);
                double ms = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
                EmitRpcMetric(selfName, target, opId, "error", ms);
                onErr("octopurs RPC timeout calling " + target + "#" + opId);
                return;
            }
            catch (Exception exc)
            {
                CloseQuietly(sock);
                if (exc.Message.Contains("handshake rejected:", StringComparison.Ordinal))
                {
                    onErr(exc.Message);
                    return;
                }
                InvalidatePeerPool(target);
                lastErr = exc.Message;
            }
        }
        double totalMs = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
        EmitRpcMetric(selfName, target, opId, "error", totalMs);
        onErr(lastErr);
    }

    public static void CallForgetUdsImpl(
        string target,
        int opId,
        string site,
        byte[] payloadObj,
        Action<string> onErr,
        Action onDone)
    {
        long t0 = Stopwatch.GetTimestamp();
        var ctx = RequestCtxLocal.Value;
        if (ctx != null) ctx.LastAutoShmBytes = 0L;
        byte[] pl = payloadObj ?? Array.Empty<byte>();
        var outgoing = MakeOutgoingTracePayload(FlagForget, pl);
        int timeoutMs = CallTimeoutMs();
        string selfName = EnvOr("OCTO_SELF", "dotnet");
        string lastErr = "unknown error";

        for (int attempt = 0; attempt < 6; attempt++)
        {
            if (attempt > 0) Thread.Sleep(Math.Min(50 * attempt, 250));
            Socket sock = null;
            try
            {
                sock = BorrowPeer(target, timeoutMs);
                int reqId = NextSeq();
                SendAllSync(sock, EncodeFrame(reqId, opId, outgoing.Flags, 0, outgoing.Payload));
                ReturnPeer(target, sock);
                double ms = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
                EmitRpcMetric(selfName, target, opId, "ok", ms);
                if (EnvOr("OCTO_TRACE", "") == "1")
                {
                    string tid = outgoing.HttpCtx != null && outgoing.HttpCtx.TryGetValue("traceId", out var tObj) && tObj is string ts ? ts : "";
                    string traceTag = tid.Length > 0 && outgoing.ChildSpan.Length > 0
                        ? " trace=" + tid + " span=" + outgoing.ChildSpan
                        : (tid.Length > 0 ? " trace=" + tid : (outgoing.ChildSpan.Length > 0 ? " span=" + outgoing.ChildSpan : ""));
                    Console.Error.WriteLine(string.Format(
                        CultureInfo.InvariantCulture,
                        "[ipc] {0} -> {1}#{2} ({3}){4} forget in={5}B {6:F3}ms",
                        selfName, target, opId, site, traceTag, pl.Length, ms));
                }
                onDone();
                return;
            }
            catch (Exception exc)
            {
                CloseQuietly(sock);
                if (exc.Message.Contains("handshake rejected:", StringComparison.Ordinal))
                {
                    onErr(exc.Message);
                    return;
                }
                InvalidatePeerPool(target);
                lastErr = exc.Message;
            }
        }
        onErr(lastErr);
    }

    public static void CallStreamUdsImpl(
        string target,
        int opId,
        string site,
        byte[] payloadObj,
        Action<byte[]> onChunk,
        Action<string> onErr,
        Action onDone)
    {
        long t0 = Stopwatch.GetTimestamp();
        var ctx = RequestCtxLocal.Value;
        if (ctx != null) ctx.LastAutoShmBytes = 0L;
        byte[] pl = payloadObj ?? Array.Empty<byte>();
        var outgoing = MakeOutgoingTracePayload(FlagUnary, pl);
        int timeoutMs = CallTimeoutMs();
        string selfName = EnvOr("OCTO_SELF", "dotnet");
        int reqId = NextSeq();
        Socket sock = null;
        try
        {
            sock = DialPeer(target, timeoutMs);
            SendAllSync(sock, EncodeFrame(reqId, opId, outgoing.Flags, 0, outgoing.Payload));
            int refillAt = Math.Max(StreamWindowSize() / 2, 1);
            int unacked = 0;
            int chunks = 0;
            long totalOut = 0;
            while (true)
            {
                var frame = ReadFrameSync(sock, timeoutMs);
                if (frame.Status != 0 || frame.Flags == FlagStreamErr)
                {
                    double ms = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
                    EmitRpcMetric(selfName, target, opId, "error", ms);
                    onErr(Encoding.UTF8.GetString(frame.Payload));
                    return;
                }
                if (frame.Flags == FlagStreamChunk)
                {
                    chunks++;
                    totalOut += frame.Payload.Length;
                    onChunk(frame.Payload);
                    unacked++;
                    if (unacked >= refillAt)
                    {
                        var creditPayload = new byte[4];
                        BinaryPrimitives.WriteInt32LittleEndian(creditPayload, unacked);
                        SendAllSync(sock, EncodeFrame(reqId, opId, FlagStreamCredit, 0, creditPayload));
                        unacked = 0;
                    }
                }
                else
                {
                    double ms = (Stopwatch.GetTimestamp() - t0) * 1000.0 / Stopwatch.Frequency;
                    EmitRpcMetric(selfName, target, opId, "ok", ms);
                    if (EnvOr("OCTO_TRACE", "") == "1")
                    {
                        string tid = outgoing.HttpCtx != null && outgoing.HttpCtx.TryGetValue("traceId", out var tObj) && tObj is string ts ? ts : "";
                        string traceTag = tid.Length > 0 && outgoing.ChildSpan.Length > 0
                            ? " trace=" + tid + " span=" + outgoing.ChildSpan
                            : (tid.Length > 0 ? " trace=" + tid : (outgoing.ChildSpan.Length > 0 ? " span=" + outgoing.ChildSpan : ""));
                        Console.Error.WriteLine(string.Format(
                            CultureInfo.InvariantCulture,
                            "[ipc] {0} -> {1}#{2} ({3}){4} stream chunks={5} in={6}B out={7}B {8:F3}ms",
                            selfName, target, opId, site, traceTag, chunks, pl.Length, totalOut, ms));
                    }
                    onDone();
                    return;
                }
            }
        }
        catch (SocketException se) when (se.SocketErrorCode == SocketError.TimedOut)
        {
            if (sock != null)
            {
                try { SendAllSync(sock, EncodeFrame(reqId, opId, FlagCancel, 0, Array.Empty<byte>())); } catch { }
            }
            onErr("octopurs stream timeout calling " + target + "#" + opId);
        }
        catch (Exception exc)
        {
            onErr(exc.Message);
        }
        finally
        {
            CloseQuietly(sock);
        }
    }

    // -------------------------------------------------------------------
    // Responder & Async Task UDS / TCP Server
    // -------------------------------------------------------------------

    private sealed class ResponderState
    {
        private readonly int _reqId;
        private readonly int _opId;
        private readonly Socket _socket;
        private readonly SemaphoreSlim _writeLock;
        private readonly CancellationTokenSource _cancelSource;
        private readonly bool _noop;
        private readonly object _stateLock = new object();
        private bool _replied;
        private int _credits;

        public ResponderState(
            int reqId,
            int opId,
            Socket socket,
            SemaphoreSlim writeLock,
            CancellationTokenSource cancelSource,
            bool noop)
        {
            _reqId = reqId;
            _opId = opId;
            _socket = socket;
            _writeLock = writeLock;
            _cancelSource = cancelSource;
            _noop = noop;
            _credits = StreamWindowSize();
        }

        public void Cancel()
        {
            try { _cancelSource.Cancel(); } catch { }
            lock (_stateLock)
            {
                Monitor.PulseAll(_stateLock);
            }
        }

        public void AddCredits(int n)
        {
            if (n <= 0) return;
            lock (_stateLock)
            {
                _credits += n;
                Monitor.PulseAll(_stateLock);
            }
        }

        public void SendTerminal(byte flags, byte status, byte[] payload)
        {
            if (_noop || _cancelSource.IsCancellationRequested) return;
            lock (_stateLock)
            {
                if (_replied) return;
                _replied = true;
                Monitor.PulseAll(_stateLock);
            }
            byte[] encoded = EncodeFrame(_reqId, _opId, flags, status, payload);
            _writeLock.Wait();
            try
            {
                SendAllSync(_socket, encoded);
            }
            catch
            {
                // Client disconnected.
            }
            finally
            {
                _writeLock.Release();
            }
        }

        public void SendChunk(byte[] payload)
        {
            if (_noop) return;
            lock (_stateLock)
            {
                while (_credits <= 0 && !_replied && !_cancelSource.IsCancellationRequested)
                {
                    Monitor.Wait(_stateLock, 100);
                }
                if (_replied || _cancelSource.IsCancellationRequested) return;
                _credits--;
            }
            byte[] encoded = EncodeFrame(_reqId, _opId, FlagStreamChunk, 0, payload);
            _writeLock.Wait();
            try
            {
                SendAllSync(_socket, encoded);
            }
            catch
            {
                // Client disconnected.
            }
            finally
            {
                _writeLock.Release();
            }
        }
    }

    public static void ReplyOk(object r, byte[] payload) =>
        ((ResponderState)r).SendTerminal(FlagUnary, 0, payload ?? Array.Empty<byte>());

    public static void ReplyErr(object r, string message) =>
        ((ResponderState)r).SendTerminal(FlagUnary, 1, Encoding.UTF8.GetBytes(message ?? string.Empty));

    public static void SendStreamChunk(object r, byte[] payload) =>
        ((ResponderState)r).SendChunk(payload ?? Array.Empty<byte>());

    public static void SendStreamEnd(object r) =>
        ((ResponderState)r).SendTerminal(FlagStreamEnd, 0, Array.Empty<byte>());

    public static void ServePublicHttpImpl(Action<int, byte[], object> ignoredHandler) =>
        throw new InvalidOperationException("@DotNet is not a public HTTP gateway");

    public static byte[] DispatchEmbeddedImpl(Action<int, byte[], object> ignoredHandler, int ignoredOpId, byte[] ignoredPayload) =>
        throw new InvalidOperationException("dispatchEmbeddedImpl is only supported on embeddable --lib targets");

    public static void DispatchEmbeddedStreamImpl(
        Action<int, byte[], object> ignoredHandler,
        int ignoredOpId,
        byte[] ignoredPayload,
        Action<byte[]> ignoredOnChunk) =>
        throw new InvalidOperationException("dispatchEmbeddedStreamImpl is only supported on embeddable --lib targets");

    private sealed class ActiveServer
    {
        private readonly Socket _listener;
        private readonly CancellationTokenSource _stopCts = new CancellationTokenSource();
        private readonly long _maxRequests;
        private int _stopping;
        private int _inFlight;
        private long _handled;
        private readonly object _drainLock = new object();

        public ActiveServer(Socket listener, long maxRequests)
        {
            _listener = listener;
            _maxRequests = maxRequests;
        }

        public CancellationToken StopToken => _stopCts.Token;
        public bool IsStopping => Volatile.Read(ref _stopping) != 0;

        public void BeginRequest() => Interlocked.Increment(ref _inFlight);

        public void EndRequest(int opId)
        {
            if (opId != 0 && _maxRequests > 0)
            {
                if (Interlocked.Increment(ref _handled) >= _maxRequests)
                {
                    RequestStop();
                }
            }
            if (Interlocked.Decrement(ref _inFlight) <= 0)
            {
                lock (_drainLock)
                {
                    Monitor.PulseAll(_drainLock);
                }
            }
        }

        public void RequestStop()
        {
            if (Interlocked.CompareExchange(ref _stopping, 1, 0) == 0)
            {
                try { _stopCts.Cancel(); } catch { }
                try { _listener.Close(); } catch { }
            }
        }

        public void WaitDrain(int maxWaitMs)
        {
            long deadline = Environment.TickCount64 + maxWaitMs;
            lock (_drainLock)
            {
                while (Volatile.Read(ref _inFlight) > 0)
                {
                    int rem = (int)(deadline - Environment.TickCount64);
                    if (rem <= 0) break;
                    Monitor.Wait(_drainLock, rem);
                }
            }
        }
    }

    private static async Task HandleConnectionAsync(Socket conn, Action<int, byte[], object> handler, ActiveServer activeServer)
    {
        using var writeLock = new SemaphoreSlim(1, 1);
        var activeReqs = new ConcurrentDictionary<int, ResponderState>();
        try
        {
            if (!await ServerHandshakeAsync(conn, activeServer.StopToken).ConfigureAwait(false))
            {
                return;
            }
            while (!activeServer.IsStopping)
            {
                Frame frame;
                try
                {
                    frame = await ReadFrameAsync(conn, activeServer.StopToken).ConfigureAwait(false);
                }
                catch
                {
                    break;
                }
                var unpacked = UnpackIncomingTracePayload(frame.Flags, frame.Payload);
                byte flags = unpacked.Flags;
                byte[] payload = unpacked.Payload;

                if (flags == FlagShmNegotiate)
                {
                    byte[] rej = EncodeFrame(0, 0, FlagShmNegotiate, 1, Encoding.UTF8.GetBytes("uds-only"));
                    await writeLock.WaitAsync(activeServer.StopToken).ConfigureAwait(false);
                    try
                    {
                        await SendAllAsync(conn, rej, activeServer.StopToken).ConfigureAwait(false);
                    }
                    catch
                    {
                        break;
                    }
                    finally
                    {
                        writeLock.Release();
                    }
                    continue;
                }
                if (flags == FlagCancel)
                {
                    if (activeReqs.TryGetValue(frame.ReqId, out var target))
                    {
                        target.Cancel();
                    }
                    continue;
                }
                if (flags == FlagStreamCredit)
                {
                    if (payload.Length >= 4 && activeReqs.TryGetValue(frame.ReqId, out var target))
                    {
                        int credit = BinaryPrimitives.ReadInt32LittleEndian(payload.AsSpan(0, 4));
                        target.AddCredits(credit);
                    }
                    continue;
                }

                bool isForget = flags == FlagForget;
                var cancelSource = new CancellationTokenSource();
                var responder = new ResponderState(frame.ReqId, frame.OpId, conn, writeLock, cancelSource, isForget);
                if (!isForget)
                {
                    activeReqs[frame.ReqId] = responder;
                }
                activeServer.BeginRequest();

                int reqId = frame.ReqId;
                int opId = frame.OpId;
                var traceHttpCtx = unpacked.HttpCtx;

                _ = Task.Run(() =>
                {
                    RequestCtxLocal.Value = new RequestContext
                    {
                        HttpCtx = traceHttpCtx,
                        CancelSource = cancelSource,
                        TimeoutMs = 0
                    };
                    try
                    {
                        handler(opId, payload, responder);
                    }
                    catch (Exception exc)
                    {
                        responder.SendTerminal(FlagUnary, 1, Encoding.UTF8.GetBytes(exc.Message ?? exc.ToString()));
                    }
                    finally
                    {
                        RequestCtxLocal.Value = null;
                        if (!isForget)
                        {
                            activeReqs.TryRemove(reqId, out _);
                        }
                        cancelSource.Dispose();
                        activeServer.EndRequest(opId);
                    }
                });
            }
        }
        finally
        {
            foreach (var kv in activeReqs)
            {
                kv.Value.Cancel();
            }
            activeReqs.Clear();
            try { conn.Shutdown(SocketShutdown.Send); } catch { }
            CloseQuietly(conn);
        }
    }

    public static void ServeUdsImpl(Action<int, byte[], object> handler)
    {
        var ep = ParseOctoAddr("OCTO_LISTEN", "OCTO_LISTEN_SOCK");
        if (ep == null) throw new InvalidOperationException("OCTO_LISTEN is not set");

        InitAutoShmCfg();
        _defaultAutoShm = ep.IsUnix && _autoShmThreshold > 0 && _autoShmRunDirSet;

        string cleanupPath = null;
        Socket listener = null;
        try
        {
            if (ep.IsUnix)
            {
                cleanupPath = ep.UnixPath;
                string parent = Path.GetDirectoryName(cleanupPath);
                if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                if (File.Exists(cleanupPath)) File.Delete(cleanupPath);
                listener = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
                listener.Bind(new UnixDomainSocketEndPoint(cleanupPath));
                listener.Listen(128);
            }
            else
            {
                var ip = IPAddress.TryParse(ep.Host, out var parsedIp) ? parsedIp : IPAddress.Loopback;
                listener = new Socket(ip.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
                listener.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                listener.Bind(new IPEndPoint(ip, ep.Port));
                listener.Listen(128);
            }

            long maxReqs = 0;
            string rawMax = EnvOr("OCTO_MAX_REQUESTS", "").Trim();
            if (rawMax.Length > 0 && long.TryParse(rawMax, NumberStyles.Integer, CultureInfo.InvariantCulture, out long parsedMax) && parsedMax > 0)
            {
                maxReqs = parsedMax;
            }

            var activeServer = new ActiveServer(listener, maxReqs);
            lock (ServerRefLock)
            {
                _activeServer = activeServer;
            }

            var connTasks = new ConcurrentBag<Task>();
            RunAcceptLoopAsync(listener, ep.IsUnix, handler, activeServer, connTasks).GetAwaiter().GetResult();
            activeServer.WaitDrain(2000);
        }
        finally
        {
            lock (ServerRefLock)
            {
                _activeServer = null;
            }
            CloseQuietly(listener);
            RunShutdownHooks();
            if (cleanupPath != null)
            {
                try
                {
                    if (File.Exists(cleanupPath)) File.Delete(cleanupPath);
                }
                catch
                {
                    // Best-effort UDS unlink.
                }
            }
        }
    }

    private static async Task RunAcceptLoopAsync(
        Socket listener,
        bool isUnix,
        Action<int, byte[], object> handler,
        ActiveServer activeServer,
        ConcurrentBag<Task> connTasks)
    {
        while (!activeServer.IsStopping)
        {
            Socket conn;
            try
            {
                conn = await listener.AcceptAsync(activeServer.StopToken).ConfigureAwait(false);
            }
            catch
            {
                if (activeServer.IsStopping) break;
                continue;
            }
            if (!isUnix)
            {
                try { conn.NoDelay = true; } catch { }
            }
            connTasks.Add(Task.Run(() => HandleConnectionAsync(conn, handler, activeServer)));
        }
    }
}
