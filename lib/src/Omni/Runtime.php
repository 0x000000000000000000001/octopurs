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

    public function __construct(public string $buf)
    {
        $this->len = \strlen($buf);
    }

    public function need(int $n): string
    {
        if ($this->pos + $n > $this->len) {
            throw new \RuntimeException("omnipurs wire EOF: need {$n} bytes at {$this->pos}/{$this->len}");
        }
        $slice = \substr($this->buf, $this->pos, $n);
        $this->pos += $n;
        return $slice;
    }
}

final class Responder
{
    private bool $replied = false;
    /** @var callable(int, string): void */
    private $sendFn;

    /** @param callable(int, string): void $sendFn */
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
        ($this->sendFn)(0, $payload);
    }

    public function err(string $msg): void
    {
        if ($this->replied) {
            return;
        }
        $this->replied = true;
        ($this->sendFn)(1, $msg);
    }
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

function omniResolveUnixAddr(string $primaryEnv, string $legacyEnv): string
{
    $v = \getenv($primaryEnv);
    if ($v === false || $v === '') {
        $v = \getenv($legacyEnv);
    }
    if ($v === false || $v === '') {
        return '';
    }
    return \str_starts_with($v, 'unix://') ? \substr($v, 7) : $v;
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
    if (!isset($peers[$target])) {
        $upper = \strtoupper($target);
        $sockPath = omniResolveUnixAddr("OMNI_ADDR_{$upper}", "OMNI_SOCK_{$upper}");
        if ($sockPath === '') {
            $onErr("missing OMNI_ADDR_{$upper} for target {$target}");
            return;
        }
        $stream = false;
        $errStr = '';
        for ($attempt = 0; $attempt < 50; $attempt++) {
            $errno = 0;
            $stream = @\stream_socket_client("unix://{$sockPath}", $errno, $errStr, 5.0);
            if ($stream !== false) {
                break;
            }
            \usleep(20000);
        }
        if ($stream === false) {
            $onErr("connect unix {$sockPath} ({$target}): {$errStr}");
            return;
        }
        \stream_set_blocking($stream, true);
        $hsErr = omniClientHandshake($stream);
        if ($hsErr !== null) {
            @\fclose($stream);
            $onErr($hsErr);
            return;
        }
        $peers[$target] = $stream;
    }

    $stream = $peers[$target];
    $reqId = $reqSeq++;
    $frame = omniEncodeFrame($reqId, $opId, 0, 0, $payload);
    if (!omniWriteFull($stream, $frame)) {
        @\fclose($stream);
        unset($peers[$target]);
        $onErr("failed to write request frame to {$target}");
        return;
    }
    $reply = omniReadFrame($stream);
    if ($reply === null) {
        @\fclose($stream);
        unset($peers[$target]);
        $onErr("EOF waiting for reply from {$target}");
        return;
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
}

function serveUdsImpl(callable $handler): void
{
    $sockPath = omniResolveUnixAddr('OMNI_LISTEN', 'OMNI_LISTEN_SOCK');
    if ($sockPath === '') {
        throw new \RuntimeException('OMNI_LISTEN is not set');
    }
    if (\file_exists($sockPath)) {
        @\unlink($sockPath);
    }
    $errno = 0;
    $errStr = '';
    $server = @\stream_socket_server("unix://{$sockPath}", $errno, $errStr);
    if ($server === false) {
        throw new \RuntimeException("listen unix {$sockPath}: {$errStr}");
    }
    \stream_set_blocking($server, false);

    $maxRequestsEnv = \getenv('OMNI_MAX_REQUESTS');
    $maxRequests = ($maxRequestsEnv !== false && (int) $maxRequestsEnv > 0) ? (int) $maxRequestsEnv : 0;
    $handledCount = 0;

    /** @var array<int, resource> $clients */
    $clients = [];

    while (true) {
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
            $responder = new Responder(function (int $status, string $out) use ($sock, $reqId, $opId): void {
                omniWriteFull($sock, omniEncodeFrame($reqId, $opId, 0, $status, $out));
            });

            try {
                $handler($opId, $frame['payload'], $responder);
            } catch (\Throwable $e) {
                $responder->err($e->getMessage());
            }

            $handledCount++;
            if ($maxRequests > 0 && $handledCount >= $maxRequests) {
                foreach ($clients as $c) {
                    @\fclose($c);
                }
                @\fclose($server);
                return;
            }
        }
    }
}
