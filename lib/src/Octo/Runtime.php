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
            throw new \RuntimeException("octopurs wire EOF: need {$n} bytes at {$this->pos}/{$this->len}");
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
        throw new \RuntimeException('octopurs wire max recursion depth exceeded (64)');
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
        'traceId' => '',
        'clientId' => '',
    ];
}

function bindClientUserImpl(string $_uid): void {}
function joinClientTopicImpl(string $_topic): void {}
function leaveClientTopicImpl(string $_topic): void {}
function registerBrowserPushImpl(int $_pushId, callable $_handler): void {}
function subscribeChannelImpl(string $_chanName, callable $_handler): int { return 0; }
function unsubscribeChannelImpl(int $_subId): void {}

function browserPushImpl(int $audKind, string $audKey, int $frameKind, string $routeKey, string $payload): void
{
    $uri = octoResolveUri('OCTO_PUSH_ADDR', '');
    if ($uri === '') {
        return;
    }
    $errno = 0;
    $errStr = '';
    $sock = @\stream_socket_client($uri, $errno, $errStr, 2.0);
    if ($sock === false) {
        return;
    }
    $pkt = \pack('Cv', $audKind & 0xff, \strlen($audKey)) . $audKey
        . \pack('Cv', $frameKind & 0xff, \strlen($routeKey)) . $routeKey
        . \pack('V', \strlen($payload)) . $payload;
    octoWriteFull($sock, $pkt);
    @\fclose($sock);
}

final class ParLatch
{
    public function __construct(public int $rem) {}
}

function newParLatch(int $n): ParLatch
{
    return new ParLatch($n);
}

function countDownParLatch(ParLatch $l): bool
{
    $l->rem--;
    return $l->rem === 0;
}

function parRunTwo(callable $a, callable $b): void
{
    $a();
    $b();
}

$GLOBALS['__octo_cancelled'] = false;
$GLOBALS['__octo_timeout_ms'] = 0;

function isCancelledImpl(): bool
{
    return (bool) ($GLOBALS['__octo_cancelled'] ?? false);
}

function pushTimeoutMs(int $ms): int
{
    $prev = (int) ($GLOBALS['__octo_timeout_ms'] ?? 0);
    $GLOBALS['__octo_timeout_ms'] = $ms;
    return $prev;
}

function popTimeoutMs(int $prev): void
{
    $GLOBALS['__octo_timeout_ms'] = $prev;
}

function getTimeoutMs(): int
{
    return (int) ($GLOBALS['__octo_timeout_ms'] ?? 0);
}

function runWithTimeoutMs(int $ms, callable $action): void
{
    $prev = pushTimeoutMs($ms);
    try {
        $action();
    } finally {
        popTimeoutMs($prev);
    }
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
        throw new \RuntimeException("octopurs negative string length: {$n}");
    }
    return $n === 0 ? '' : $r->need($n);
}

function readBytes(WireReader $r): string
{
    $n = readI32($r);
    if ($n < 0) {
        throw new \RuntimeException("octopurs negative bytes length: {$n}");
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
        throw new \RuntimeException("octopurs invalid hex string");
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

function octoShmDir(): string
{
    $d = \getenv('OCTO_RUN_DIR');
    if ($d === false || $d === '') {
        $d = '/tmp/octopurs';
    }
    if (!\is_dir($d)) {
        @\mkdir($d, 0700, true);
    }
    return $d;
}

function shmWriteImpl(string $bytes): array
{
    static $seq = 1;
    $p = octoShmDir() . '/shm-php-' . \getmypid() . '-' . ($seq++) . '.bin';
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
        throw new \RuntimeException('octopurs shmRead failed: ' . (string) ($r['path'] ?? ''));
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

function octoWriteFull($stream, string $data): bool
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

function octoReadExact($stream, int $n): ?string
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

function octoEncodeFrame(int $reqId, int $opId, int $flags, int $status, string $payload): string
{
    return \pack('VVvCC', \strlen($payload), $reqId, $opId, $flags, $status) . $payload;
}

function octoReadFrame($stream): ?array
{
    $hdr = octoReadExact($stream, 12);
    if ($hdr === null) {
        return null;
    }
    $u = \unpack('VpLen/VreqId/vopId/Cflags/Cstatus', $hdr);
    $payload = $u['pLen'] > 0 ? octoReadExact($stream, (int) $u['pLen']) : '';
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

function octoClientHandshake($stream): ?string
{
    $hash = \getenv('OCTO_SCHEMA_HASH');
    if ($hash === false) {
        $hash = '';
    }
    $msg = 'OCTO' . "\x01" . \pack('v', \strlen($hash)) . $hash;
    if (!octoWriteFull($stream, $msg)) {
        return 'failed to write handshake';
    }
    $st = octoReadExact($stream, 1);
    if ($st === null) {
        return 'EOF during handshake';
    }
    if ($st !== "\x00") {
        $lraw = octoReadExact($stream, 2);
        if ($lraw === null) {
            return 'handshake rejected';
        }
        $lu = \unpack('vlen', $lraw);
        $err = $lu['len'] > 0 ? (octoReadExact($stream, (int) $lu['len']) ?? '') : '';
        return "octopurs handshake rejected: {$err}";
    }
    return null;
}

function octoServerHandshake($stream): bool
{
    $hdr = octoReadExact($stream, 7);
    if ($hdr === null) {
        return false;
    }
    $magic = \substr($hdr, 0, 4);
    $ver = \ord($hdr[4]);
    $hu = \unpack('vlen', \substr($hdr, 5, 2));
    $hLen = (int) $hu['len'];
    $hash = $hLen > 0 ? octoReadExact($stream, $hLen) : '';
    if ($hash === null) {
        return false;
    }
    if ($magic !== 'OCTO' || $ver !== 1) {
        $msg = 'invalid protocol magic or version';
        octoWriteFull($stream, "\x01" . \pack('v', \strlen($msg)) . $msg);
        return false;
    }
    $expected = \getenv('OCTO_SCHEMA_HASH');
    if ($expected !== false && $expected !== '' && $hash !== $expected) {
        $msg = "schema hash mismatch: got {$hash} expected {$expected}";
        octoWriteFull($stream, "\x01" . \pack('v', \strlen($msg)) . $msg);
        return false;
    }
    return octoWriteFull($stream, "\x00");
}

function octoResolveUri(string $primaryEnv, string $legacyEnv): string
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

/** @var array<int, callable(): void> $octoShutdownHooks */
$octoShutdownHooks = [];

function registerShutdownHook(callable $fn): void
{
    global $octoShutdownHooks;
    $octoShutdownHooks[] = $fn;
    static $registered = false;
    if (!$registered) {
        $registered = true;
        \register_shutdown_function(static function (): void {
            octoRunShutdownHooks();
        });
    }
}

function octoRunShutdownHooks(): void
{
    global $octoShutdownHooks;
    $hooks = $octoShutdownHooks;
    $octoShutdownHooks = [];
    for ($i = \count($hooks) - 1; $i >= 0; $i--) {
        try {
            ($hooks[$i])();
        } catch (\Throwable $_) {
        }
    }
}

function octoCallTimeoutMs(): int
{
    $v = \getenv('OCTO_CALL_TIMEOUT_MS');
    $base = ($v !== false && (int) $v > 0) ? (int) $v : 30000;
    $scoped = (int) ($GLOBALS['__octo_timeout_ms'] ?? 0);
    if ($scoped > 0 && $scoped < $base) {
        return $scoped;
    }
    return $base;
}

function octoStreamWindowSize(): int
{
    $v = \getenv('OCTO_STREAM_WINDOW');
    return ($v !== false && (int) $v > 0) ? (int) $v : 64;
}

function octoEmitRpcMetric(string $from, string $to, int $opId, string $status, float $ms): void
{
    static $sock = null;
    static $init = false;
    if (!$init) {
        $init = true;
        $addr = \getenv('OCTO_METRICS_UDP');
        if ($addr !== false && $addr !== '') {
            $errno = 0;
            $errstr = '';
            $s = @\stream_socket_client("udp://{$addr}", $errno, $errstr, 0.05);
            if ($s !== false) {
                \stream_set_blocking($s, false);
                $sock = $s;
            }
        }
    }
    if ($sock !== null) {
        @\fwrite($sock, \sprintf("%s %s %d %s %.4f\n", $from, $to, $opId, $status, $ms));
    }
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
    $timeoutMs = octoCallTimeoutMs();
    $deadlineNs = $start + $timeoutMs * 1000000;
    $lastErr = 'unknown error';

    for ($retry = 0; $retry < 6; $retry++) {
        if ($retry > 0) {
            $remUs = (int) \intdiv($deadlineNs - \hrtime(true), 1000);
            if ($remUs <= 0) {
                $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                return;
            }
            \usleep(\min($remUs, \min(250000, 50000 * $retry)));
        }
        $remNs = $deadlineNs - \hrtime(true);
        if ($remNs <= 0) {
            $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
            return;
        }
        if (!isset($peers[$target])) {
            $upper = \strtoupper($target);
            $uri = octoResolveUri("OCTO_ADDR_{$upper}", "OCTO_SOCK_{$upper}");
            if ($uri === '') {
                $onErr("missing OCTO_ADDR_{$upper} for target {$target}");
                return;
            }
            $stream = false;
            $errStr = '';
            $hsErr = null;
            for ($attempt = 0; $attempt < 100; $attempt++) {
                $remNs = $deadlineNs - \hrtime(true);
                if ($remNs <= 0) {
                    $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                    return;
                }
                $remMs = \max(1, (int) \intdiv($remNs, 1000000));
                $errno = 0;
                $stream = @\stream_socket_client($uri, $errno, $errStr, \min(5.0, $remMs / 1000.0));
                if ($stream !== false) {
                    \stream_set_blocking($stream, true);
                    \stream_set_timeout($stream, \intdiv($remMs, 1000), ($remMs % 1000) * 1000);
                    $hsErr = octoClientHandshake($stream);
                    if ($hsErr === null) {
                        break;
                    }
                    @\fclose($stream);
                    $stream = false;
                    if (\str_contains($hsErr, 'handshake rejected:')) {
                        $onErr($hsErr);
                        return;
                    }
                }
                $sleepUs = (int) \intdiv($deadlineNs - \hrtime(true), 1000);
                if ($sleepUs <= 0) {
                    $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                    return;
                }
                \usleep(\min(25000, $sleepUs));
            }
            if ($stream === false) {
                $lastErr = $hsErr !== null ? $hsErr : "connect {$uri} ({$target}): {$errStr}";
                continue;
            }
            $peers[$target] = $stream;
        }

        $remNs = $deadlineNs - \hrtime(true);
        if ($remNs <= 0) {
            $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
            return;
        }
        $remMs = \max(1, (int) \intdiv($remNs, 1000000));
        $stream = $peers[$target];
        \stream_set_timeout($stream, \intdiv($remMs, 1000), ($remMs % 1000) * 1000);
        $reqId = $reqSeq++;
        $frame = octoEncodeFrame($reqId, $opId, 0, 0, $payload);
        if (!octoWriteFull($stream, $frame)) {
            @\fclose($stream);
            unset($peers[$target]);
            $lastErr = "failed to write request frame to {$target}";
            continue;
        }
        $reply = octoReadFrame($stream);
        if ($reply === null) {
            $meta = \stream_get_meta_data($stream);
            if (!empty($meta['timed_out'])) {
                octoWriteFull($stream, octoEncodeFrame($reqId, $opId, 4, 0, ''));
                @\fclose($stream);
                unset($peers[$target]);
                $onErr("octopurs RPC timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                return;
            }
            @\fclose($stream);
            unset($peers[$target]);
            $lastErr = "EOF waiting for reply from {$target}";
            continue;
        }
        if ($reply['reqId'] !== $reqId || ($reply['status'] === 0 && $reply['flags'] !== 0)) {
            @\fclose($stream);
            unset($peers[$target]);
            $lastErr = "uds protocol desync calling {$target}#{$opId}: req={$reqId} got={$reply['reqId']} flags={$reply['flags']}";
            continue;
        }

        $self = \getenv('OCTO_SELF') ?: 'php';
        $ms = (\hrtime(true) - $start) / 1e6;
        octoEmitRpcMetric($self, $target, $opId, $reply['status'] === 0 ? 'ok' : 'error', $ms);
        if (\getenv('OCTO_TRACE') === '1') {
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

function callForgetUdsImpl(
    string $target,
    int $opId,
    string $site,
    string $payload,
    callable $onErr,
    callable $onDone
): void {
    static $peers = [];
    static $reqSeq = 1;
    $lastErr = 'unknown error';
    for ($retry = 0; $retry < 6; $retry++) {
        if ($retry > 0) {
            \usleep(\min(250000, 50000 * $retry));
        }
        if (!isset($peers[$target])) {
            $upper = \strtoupper($target);
            $uri = octoResolveUri("OCTO_ADDR_{$upper}", "OCTO_SOCK_{$upper}");
            if ($uri === '') {
                $onErr("missing OCTO_ADDR_{$upper} for target {$target}");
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
                \usleep(25000);
            }
            if ($stream === false) {
                $lastErr = "connect {$uri} ({$target}): {$errStr}";
                continue;
            }
            \stream_set_blocking($stream, true);
            $hsErr = octoClientHandshake($stream);
            if ($hsErr !== null) {
                @\fclose($stream);
                $onErr($hsErr);
                return;
            }
            $peers[$target] = $stream;
        }
        $reqId = $reqSeq++;
        if (!octoWriteFull($peers[$target], octoEncodeFrame($reqId, $opId, 6, 0, $payload))) {
            @\fclose($peers[$target]);
            unset($peers[$target]);
            $lastErr = "failed to write forget frame to {$target}";
            continue;
        }
        if (\getenv('OCTO_TRACE') === '1') {
            $self = \getenv('OCTO_SELF') ?: 'php';
            \fwrite(\STDERR, \sprintf("[ipc] %s -> %s#%d (%s) forget in=%dB\n", $self, $target, $opId, $site, \strlen($payload)));
        }
        $onDone();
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
    $timeoutMs = octoCallTimeoutMs();
    $timeoutSec = \intdiv($timeoutMs, 1000);
    $timeoutUsec = ($timeoutMs % 1000) * 1000;
    $dialDeadlineNs = $start + $timeoutMs * 1000000;
    $upper = \strtoupper($target);
    $uri = octoResolveUri("OCTO_ADDR_{$upper}", "OCTO_SOCK_{$upper}");
    if ($uri === '') {
        $onErr("missing OCTO_ADDR_{$upper} for target {$target}");
        return;
    }
    $stream = false;
    $errno = 0;
    $errStr = '';
    $hsErr = null;
    for ($attempt = 0; $attempt < 100; $attempt++) {
        $remNs = $dialDeadlineNs - \hrtime(true);
        if ($remNs <= 0) {
            $onErr("octopurs stream timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
            return;
        }
        $remMs = \max(1, (int) \intdiv($remNs, 1000000));
        $errno = 0;
        $stream = @\stream_socket_client($uri, $errno, $errStr, \min(5.0, $remMs / 1000.0));
        if ($stream !== false) {
            \stream_set_blocking($stream, true);
            \stream_set_timeout($stream, \intdiv($remMs, 1000), ($remMs % 1000) * 1000);
            $hsErr = octoClientHandshake($stream);
            if ($hsErr === null) {
                break;
            }
            @\fclose($stream);
            $stream = false;
            if (\str_contains($hsErr, 'handshake rejected:')) {
                $onErr($hsErr);
                return;
            }
        }
        $sleepUs = (int) \intdiv($dialDeadlineNs - \hrtime(true), 1000);
        if ($sleepUs <= 0) {
            $onErr("octopurs stream timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
            return;
        }
        \usleep(\min(25000, $sleepUs));
    }
    if ($stream === false) {
        $onErr($hsErr !== null ? $hsErr : "connect {$uri} ({$target}): {$errStr}");
        return;
    }
    \stream_set_timeout($stream, $timeoutSec, $timeoutUsec);
    if (!octoWriteFull($stream, octoEncodeFrame(1, $opId, 0, 0, $payload))) {
        @\fclose($stream);
        $onErr("failed to write stream request to {$target}");
        return;
    }
    $refillAt = \max(1, \intdiv(octoStreamWindowSize(), 2));
    $unacked = 0;
    $chunks = 0;
    $outLen = 0;
    while (true) {
        \stream_set_timeout($stream, $timeoutSec, $timeoutUsec);
        $reply = octoReadFrame($stream);
        if ($reply === null) {
            $meta = \stream_get_meta_data($stream);
            if (!empty($meta['timed_out'])) {
                octoWriteFull($stream, octoEncodeFrame(1, $opId, 4, 0, ''));
                @\fclose($stream);
                $onErr("octopurs stream timeout ({$timeoutMs}ms) calling {$target}#{$opId} ({$site})");
                return;
            }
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
            $unacked++;
            if ($unacked >= $refillAt) {
                octoWriteFull($stream, octoEncodeFrame(1, $opId, 5, 0, \pack('V', $unacked)));
                $unacked = 0;
            }
        } else {
            @\fclose($stream);
            if (\getenv('OCTO_TRACE') === '1') {
                $self = \getenv('OCTO_SELF') ?: 'php';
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
    $uri = octoResolveUri('OCTO_LISTEN', 'OCTO_LISTEN_SOCK');
    if ($uri === '') {
        throw new \RuntimeException('OCTO_LISTEN is not set');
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

    $maxRequestsEnv = \getenv('OCTO_MAX_REQUESTS');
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
                    if (octoServerHandshake($client)) {
                        $clients[(int) $client] = $client;
                    } else {
                        @\fclose($client);
                    }
                }
                continue;
            }

            $cid = (int) $sock;
            $frame = octoReadFrame($sock);
            if ($frame === null) {
                @\fclose($sock);
                unset($clients[$cid]);
                continue;
            }

            // Ignore async CANCEL (0x04) and STREAM_CREDIT (0x05) control frames in sync PHP loop
            if ($frame['flags'] === 4 || $frame['flags'] === 5) {
                continue;
            }

            if ($frame['flags'] === 7) {
                // SHM_NEGOTIATE: standalone PHP worker is UDS-only
                octoWriteFull($sock, octoEncodeFrame(0, 0, 7, 1, 'uds-only'));
                continue;
            }

            if ($frame['flags'] === 6) {
                $GLOBALS['__octo_cancelled'] = false;
                $GLOBALS['__octo_timeout_ms'] = 0;
                $noopResponder = new Responder(static function (int $_f, int $_s, string $_o): void {});
                try {
                    $handler($frame['opId'], $frame['payload'], $noopResponder);
                } catch (\Throwable $_) {
                }
                $GLOBALS['__octo_timeout_ms'] = 0;
                if ($frame['opId'] !== 0) {
                    $handledCount++;
                }
                if ($maxRequests > 0 && $handledCount >= $maxRequests) {
                    $stopping = true;
                    break;
                }
                continue;
            }

            $reqId = $frame['reqId'];
            $opId = $frame['opId'];
            $GLOBALS['__octo_cancelled'] = false;
            $GLOBALS['__octo_timeout_ms'] = 0;
            $responder = new Responder(function (int $flags, int $status, string $out) use ($sock, $reqId, $opId): void {
                octoWriteFull($sock, octoEncodeFrame($reqId, $opId, $flags, $status, $out));
            });

            try {
                $handler($opId, $frame['payload'], $responder);
            } catch (\Throwable $e) {
                $responder->err($e->getMessage());
            }
            $GLOBALS['__octo_timeout_ms'] = 0;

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
    octoRunShutdownHooks();
    if ($unixPath !== '' && \file_exists($unixPath)) {
        @\unlink($unixPath);
    }
}
