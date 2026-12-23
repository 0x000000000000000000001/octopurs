<?php
declare(strict_types=1);

final class WireWriter
{
    public string $buf = '';
}

final class WireReader
{
    public int $pos = 0;
    public int $len;
    public int $depth = 0;

    public function __construct(public string $buf)
    {
        $this->len = \strlen($buf);
    }

    public function need(int $n): string
    {
        if ($n < 0 || $this->pos + $n > $this->len) {
            throw new \RuntimeException("omnipurs wire EOF: need {$n} bytes at {$this->pos}/{$this->len}");
        }
        $slice = \substr($this->buf, $this->pos, $n);
        $this->pos += $n;
        return $slice;
    }
}

function readerEnterDepth(WireReader $r): void
{
    $r->depth++;
    if ($r->depth > 64) {
        throw new \RuntimeException('omnipurs wire max recursion depth exceeded (64)');
    }
}

function readerLeaveDepth(WireReader $r): void
{
    if ($r->depth > 0) {
        $r->depth--;
    }
}

function getHttpContextImpl(): array
{
    return [
        'method' => '',
        'path' => '',
        'authBearer' => '',
        'sessionCookie' => '',
        'userAgent' => '',
        'remoteAddr' => '',
    ];
}

function setBrowserAuthTokenImpl(string $_tok): void {}

function servePublicHttpImpl(callable $_handler): void
{
    throw new \RuntimeException('servePublicHttpImpl is served by Go, Rust, or JS gateway targets');
}

final class Responder
{
    private bool $replied = false;
    /** @var callable(int, int, string): void */
    private $sendFn;

    /** @param callable(int, int, string): void $sendFn */
    public function __construct(callable $sendFn)
    {
        $this->sendFn = $sendFn;
    }

    public function ok(string $payload): void
    {
        if ($this->replied) {
            return;
        }
        $this->replied = true;
        ($this->sendFn)(0, 0, $payload);
    }

    public function err(string $msg): void
    {
        if ($this->replied) {
            return;
        }
        $this->replied = true;
        ($this->sendFn)(0, 1, $msg);
    }

    public function chunk(string $payload): void
    {
        if ($this->replied) {
            return;
        }
        ($this->sendFn)(1, 0, $payload);
    }

    public function end(): void
    {
        if ($this->replied) {
            return;
        }
        $this->replied = true;
        ($this->sendFn)(2, 0, '');
    }
}

function sendStreamChunk(Responder $r, string $payload): void
{
    $r->chunk($payload);
}

function sendStreamEnd(Responder $r): void
{
    $r->end();
}

function newWriter(): WireWriter
{
    return new WireWriter();
}

function finishWriter(WireWriter $w): string
{
    return $w->buf;
}

function writeU8(WireWriter $w, int $v): void
{
    $w->buf .= \pack('C', $v & 0xff);
}

function writeI32(WireWriter $w, int $v): void
{
    $w->buf .= \pack('V', $v & 0xffffffff);
}

function writeF64(WireWriter $w, float $v): void
{
    $w->buf .= \pack('e', $v);
}

function writeBool(WireWriter $w, bool $v): void
{
    $w->buf .= $v ? "\x01" : "\x00";
}

function writeString(WireWriter $w, string $s): void
{
    writeI32($w, \strlen($s));
    $w->buf .= $s;
}

function writeBytes(WireWriter $w, string $b): void
{
    writeI32($w, \strlen($b));
    $w->buf .= $b;
}

function writeArrayBufferRaw(WireWriter $w, string $b): void
{
    writeBytes($w, $b);
}

function newReader(string $b): WireReader
{
    return new WireReader($b);
}

function readU8(WireReader $r): int
{
    $u = \unpack('Cval', $r->need(1));
    return (int) $u['val'];
}

function readI32(WireReader $r): int
{
    $u = \unpack('Vval', $r->need(4));
    $v = (int) $u['val'];
    if ($v >= 0x80000000) {
        $v -= 0x100000000;
    }
    return $v;
}

function readF64(WireReader $r): float
{
    $u = \unpack('eval', $r->need(8));
    return (float) $u['val'];
}

function readBool(WireReader $r): bool
{
    return $r->need(1) !== "\x00";
}

function readString(WireReader $r): string
{
    $n = readI32($r);
    if ($n < 0) {
        throw new \RuntimeException("omnipurs negative string length: {$n}");
    }
    return $n === 0 ? '' : $r->need($n);
}

function readBytes(WireReader $r): string
{
    $n = readI32($r);
    if ($n < 0) {
        throw new \RuntimeException("omnipurs negative bytes length: {$n}");
    }
    return $n === 0 ? '' : $r->need($n);
}

function readArrayBufferRaw(WireReader $r): string
{
    return readBytes($r);
}

function bytesFromUtf8(string $s): string
{
    return $s;
}

function bytesToUtf8(string $b): string
{
    return $b;
}

function bytesFromHex(string $s): string
{
    $res = \hex2bin(\trim($s));
    if ($res === false) {
        throw new \RuntimeException("omnipurs invalid hex string");
    }
    return $res;
}

function bytesToHex(string $b): string
{
    return \bin2hex($b);
}

function bytesLength(string $b): int
{
    return \strlen($b);
}

function bytesConcat(string $a, string $b): string
{
    return $a . $b;
}

function omniShmDir(): string
{
    $d = \getenv('OMNI_RUN_DIR');
    if ($d === false || $d === '') {
        $d = '/tmp/omnipurs';
    }
    if (!\is_dir($d)) {
        @\mkdir($d, 0700, true);
    }
    return $d;
}

function shmWriteImpl(string $bytes): array
{
    static $seq = 1;
    $p = omniShmDir() . '/shm-php-' . \getmypid() . '-' . ($seq++) . '.bin';
    \file_put_contents($p, $bytes);
    @\chmod($p, 0600);
    return ['path' => $p, 'byteLen' => \strlen($bytes)];
}

function shmReadImpl(array|object $ref): string
{
    $r = (array) $ref;
    if (($r['byteLen'] ?? 0) <= 0) {
        return '';
    }
    $raw = @\file_get_contents((string) ($r['path'] ?? ''));
    if ($raw === false) {
        throw new \RuntimeException('omnipurs shmRead failed: ' . (string) ($r['path'] ?? ''));
    }
    return $raw;
}

function shmUnlinkImpl(array|object $ref): void
{
    $r = (array) $ref;
    $p = (string) ($r['path'] ?? '');
    if ($p !== '' && \file_exists($p)) {
        @\unlink($p);
    }
}

function replyOk(Responder $r, string $payload): void
{
    $r->ok($payload);
}

function replyErr(Responder $r, string $msg): void
{
    $r->err($msg);
}

// --- Framed UDS protocol (v1) ---

function omniWriteFull($stream, string $data): bool
{
    $len = \strlen($data);
    $written = 0;
    while ($written < $len) {
        $n = @\fwrite($stream, \substr($data, $written));
        if ($n === false || $n === 0) {
            return false;
        }
        $written += $n;
    }
    @\fflush($stream);
    return true;
}

function omniReadExact($stream, int $n): ?string
{
    $buf = '';
    while (\strlen($buf) < $n) {
        $chunk = @\fread($stream, $n - \strlen($buf));
        if ($chunk === false || $chunk === '') {
            return null;
        }
        $buf .= $chunk;
    }
    return $buf;
}

function omniEncodeFrame(int $reqId, int $opId, int $flags, int $status, string $payload): string
{
    return \pack('VVvCC', \strlen($payload), $reqId, $opId, $flags, $status) . $payload;
}

function omniReadFrame($stream): ?array
{
    $hdr = omniReadExact($stream, 12);
    if ($hdr === null) {
        return null;
    }
    $u = \unpack('VpLen/VreqId/vopId/Cflags/Cstatus', $hdr);
    $payload = $u['pLen'] > 0 ? omniReadExact($stream, (int) $u['pLen']) : '';
    if ($payload === null) {
        return null;
    }
    return [
        'reqId' => (int) $u['reqId'],
        'opId' => (int) $u['opId'],
        'flags' => (int) $u['flags'],
        'status' => (int) $u['status'],
        'payload' => $payload,
    ];
}

function omniClientHandshake($stream): ?string
{
    $hash = \getenv('OMNI_SCHEMA_HASH');
    if ($hash === false) {
        $hash = '';
    }
    $msg = 'OMNI' . "\x01" . \pack('v', \strlen($hash)) . $hash;
    if (!omniWriteFull($stream, $msg)) {
        return 'failed to write handshake';
    }
    $st = omniReadExact($stream, 1);
    if ($st === null) {
        return 'EOF during handshake';
    }
    if ($st !== "\x00") {
        $lraw = omniReadExact($stream, 2);
        if ($lraw === null) {
            return 'handshake rejected';
        }
        $lu = \unpack('vlen', $lraw);
        $err = $lu['len'] > 0 ? (omniReadExact($stream, (int) $lu['len']) ?? '') : '';
        return "omnipurs handshake rejected: {$err}";
    }
    return null;
}

function omniServerHandshake($stream): bool
{
    $hdr = omniReadExact($stream, 7);
    if ($hdr === null) {
        return false;
    }
    $magic = \substr($hdr, 0, 4);
    $ver = \ord($hdr[4]);
    $hu = \unpack('vlen', \substr($hdr, 5, 2));
    $hLen = (int) $hu['len'];
    $hash = $hLen > 0 ? omniReadExact($stream, $hLen) : '';
    if ($hash === null) {
        return false;
    }
    if ($magic !== 'OMNI' || $ver !== 1) {
        $msg = 'invalid protocol magic or version';
        omniWriteFull($stream, "\x01" . \pack('v', \strlen($msg)) . $msg);
        return false;
    }
    $expected = \getenv('OMNI_SCHEMA_HASH');
    if ($expected !== false && $expected !== '' && $hash !== $expected) {
        $msg = "schema hash mismatch: got {$hash} expected {$expected}";
        omniWriteFull($stream, "\x01" . \pack('v', \strlen($msg)) . $msg);
        return false;
    }
    return omniWriteFull($stream, "\x00");
}

function omniResolveUri(string $primaryEnv, string $legacyEnv): string
{
    $v = \getenv($primaryEnv);
    if ($v === false || $v === '') {
        $v = \getenv($legacyEnv);
    }
    if ($v === false || $v === '') {
        return '';
    }
    if (\str_starts_with($v, 'tcp://') || \str_starts_with($v, 'unix://')) {
        return $v;
    }
    return 'unix://' . $v;
}

/** @var array<int, callable(): void> $omniShutdownHooks */
$omniShutdownHooks = [];

function registerShutdownHook(callable $fn): void
{
    global $omniShutdownHooks;
    $omniShutdownHooks[] = $fn;
    static $registered = false;
    if (!$registered) {
        $registered = true;
        \register_shutdown_function(static function (): void {
            omniRunShutdownHooks();
        });
    }
}

function omniRunShutdownHooks(): void
{
    global $omniShutdownHooks;
    $hooks = $omniShutdownHooks;
    $omniShutdownHooks = [];
    for ($i = \count($hooks) - 1; $i >= 0; $i--) {
        try {
            ($hooks[$i])();
        } catch (\Throwable $_) {
        }
    }
}

function omniCallTimeoutMs(): int
{
    $v = \getenv('OMNI_CALL_TIMEOUT_MS');
    if ($v !== false && (int) $v > 0) {
        return (int) $v;
    }
    return 30000;
}

function callUdsImpl(
    string $target,
    int $opId,
    string $site,
    string $payload,
    callable $onErr,
    callable $onOk
): void {
    static $peers = [];
    static $reqSeq = 1;

    $start = \hrtime(true);
    $timeoutMs = omniCallTimeoutMs();
    $timeoutSec = \intdiv($timeoutMs, 1000);
    $timeoutUsec = ($timeoutMs % 1000) * 1000;
    $lastErr = 'unknown error';

    for ($retry = 0; $retry < 3; $retry++) {
        if ($retry > 0) {
            \usleep(25000 * $retry);
        }
        if (!isset($peers[$target])) {
            $upper = \strtoupper($target);
            $uri = omniResolveUri("OMNI_ADDR_{$upper}", "OMNI_SOCK_{$upper}");
            if ($uri === '') {
                $onErr("missing OMNI_ADDR_{$upper} for target {$target}");
                return;
            }
            $stream = false;
            $errStr = '';
            for ($attempt = 0; $attempt < 50; $attempt++) {
                $errno = 0;
                $stream = @\stream_socket_client($uri, $errno, $errStr, 5.0);
                if ($stream !== false) {
                    break;
                }
                \usleep(20000);
            }
            if ($stream === false) {
                $lastErr = "connect {$uri} ({$target}): {$errStr}";
                continue;
            }
            \stream_set_blocking($stream, true);
            \stream_set_timeout($stream, $timeoutSec, $timeoutUsec);
            $hsErr = omniClientHandshake($stream);
            if ($hsErr !== null) {
                @\fclose($stream);
                $onErr($hsErr);
                return;
            }
            $peers[$target] = $stream;
        }

        $stream = $peers[$target];
        \stream_set_timeout($stream, $timeoutSec, $timeoutUsec);
        $reqId = $reqSeq++;
        $frame = omniEncodeFrame($reqId, $opId, 0, 0, $payload);
        if (!omniWriteFull($stream, $frame)) {
            @\fclose($stream);
            unset($peers[$target]);
            $lastErr = "failed to write request frame to {$target}";
            continue;
        }
        $reply = omniReadFrame($stream);
        if ($reply === null) {
            $meta = \stream_get_meta_data($stream);
            @\fclose($stream);
            unset($peers[$target]);
            if (!empty($meta['timed_out'])) {
                $onErr("omnipurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                return;
            }
            $lastErr = "EOF waiting for reply from {$target}";
            continue;
        }

        if (\getenv('OMNI_TRACE') === '1') {
            $self = \getenv('OMNI_SELF') ?: 'php';
            $ms = (\hrtime(true) - $start) / 1e6;
            $inLen = \strlen($payload);
            $outLen = \strlen($reply['payload']);
            \fwrite(\STDERR, \sprintf("[ipc] %s -> %s#%d (%s) in=%dB out=%dB %.2fms\n", $self, $target, $opId, $site, $inLen, $outLen, $ms));
        }

        if ($reply['status'] !== 0) {
            $onErr($reply['payload']);
            return;
        }
        $onOk($reply['payload']);
        return;
    }
    $onErr($lastErr);
}

function callStreamUdsImpl(
    string $target,
    int $opId,
    string $site,
    string $payload,
    callable $onChunk,
    callable $onErr,
    callable $onDone
): void {
    $start = \hrtime(true);
    $upper = \strtoupper($target);
    $uri = omniResolveUri("OMNI_ADDR_{$upper}", "OMNI_SOCK_{$upper}");
    if ($uri === '') {
        $onErr("missing OMNI_ADDR_{$upper} for target {$target}");
        return;
    }
    $errno = 0;
    $errStr = '';
    $stream = @\stream_socket_client($uri, $errno, $errStr, 5.0);
    if ($stream === false) {
        $onErr("connect {$uri} ({$target}): {$errStr}");
        return;
    }
    \stream_set_blocking($stream, true);
    $hsErr = omniClientHandshake($stream);
    if ($hsErr !== null) {
        @\fclose($stream);
        $onErr($hsErr);
        return;
    }
    if (!omniWriteFull($stream, omniEncodeFrame(1, $opId, 0, 0, $payload))) {
        @\fclose($stream);
        $onErr("failed to write stream request to {$target}");
        return;
    }
    $chunks = 0;
    $outLen = 0;
    while (true) {
        $reply = omniReadFrame($stream);
        if ($reply === null) {
            @\fclose($stream);
            $onErr("EOF during stream from {$target}");
            return;
        }
        if ($reply['status'] !== 0 || $reply['flags'] === 3) {
            @\fclose($stream);
            $onErr($reply['payload']);
            return;
        }
        if ($reply['flags'] === 1) {
            $chunks++;
            $outLen += \strlen($reply['payload']);
            $onChunk($reply['payload']);
        } else {
            @\fclose($stream);
            if (\getenv('OMNI_TRACE') === '1') {
                $self = \getenv('OMNI_SELF') ?: 'php';
                $ms = (\hrtime(true) - $start) / 1e6;
                $inLen = \strlen($payload);
                \fwrite(\STDERR, \sprintf("[ipc] %s -> %s#%d (%s) stream chunks=%d in=%dB out=%dB %.2fms\n", $self, $target, $opId, $site, $chunks, $inLen, $outLen, $ms));
            }
            $onDone();
            return;
        }
    }
}

function serveUdsImpl(callable $handler): void
{
    $uri = omniResolveUri('OMNI_LISTEN', 'OMNI_LISTEN_SOCK');
    if ($uri === '') {
        throw new \RuntimeException('OMNI_LISTEN is not set');
    }
    $unixPath = \str_starts_with($uri, 'unix://') ? \substr($uri, 7) : '';
    if ($unixPath !== '' && \file_exists($unixPath)) {
        @\unlink($unixPath);
    }
    $errno = 0;
    $errStr = '';
    $server = @\stream_socket_server($uri, $errno, $errStr);
    if ($server === false) {
        throw new \RuntimeException("listen {$uri}: {$errStr}");
    }
    \stream_set_blocking($server, false);

    $stopping = false;
    if (\function_exists('pcntl_async_signals') && \function_exists('pcntl_signal')) {
        \pcntl_async_signals(true);
        $onSig = static function () use (&$stopping): void {
            $stopping = true;
        };
        \pcntl_signal(\SIGTERM, $onSig);
        \pcntl_signal(\SIGINT, $onSig);
    }

    $maxRequestsEnv = \getenv('OMNI_MAX_REQUESTS');
    $maxRequests = ($maxRequestsEnv !== false && (int) $maxRequestsEnv > 0) ? (int) $maxRequestsEnv : 0;
    $handledCount = 0;

    /** @var array<int, resource> $clients */
    $clients = [];

    while (!$stopping) {
        $read = [$server];
        foreach ($clients as $c) {
            $read[] = $c;
        }
        $write = null;
        $except = null;
        $n = @\stream_select($read, $write, $except, 1, 0);
        if ($n === false || $n === 0) {
            continue;
        }

        foreach ($read as $sock) {
            if ($sock === $server) {
                $client = @\stream_socket_accept($server, 0);
                if ($client !== false) {
                    \stream_set_blocking($client, true);
                    if (omniServerHandshake($client)) {
                        $clients[(int) $client] = $client;
                    } else {
                        @\fclose($client);
                    }
                }
                continue;
            }

            $cid = (int) $sock;
            $frame = omniReadFrame($sock);
            if ($frame === null) {
                @\fclose($sock);
                unset($clients[$cid]);
                continue;
            }

            $reqId = $frame['reqId'];
            $opId = $frame['opId'];
            $responder = new Responder(function (int $flags, int $status, string $out) use ($sock, $reqId, $opId): void {
                omniWriteFull($sock, omniEncodeFrame($reqId, $opId, $flags, $status, $out));
            });

            try {
                $handler($opId, $frame['payload'], $responder);
            } catch (\Throwable $e) {
                $responder->err($e->getMessage());
            }

            if ($opId !== 0) {
                $handledCount++;
            }
            if ($maxRequests > 0 && $handledCount >= $maxRequests) {
                $stopping = true;
                break;
            }
        }
    }

    foreach ($clients as $c) {
        @\fclose($c);
    }
    @\fclose($server);
    omniRunShutdownHooks();
    if ($unixPath !== '' && \file_exists($unixPath)) {
        @\unlink($unixPath);
    }
}
