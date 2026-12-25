package gooracle

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"strconv"
	"strings"
	"time"
)

func Float64BitsHex(x float64) string {
	return fmt.Sprintf("%016x", math.Float64bits(x))
}

func FromFloat64BitsHex(s string) float64 {
	u, err := strconv.ParseUint(strings.TrimSpace(s), 16, 64)
	if err != nil {
		panic("invalid hex bits: " + s)
	}
	return math.Float64frombits(u)
}

func MakePatternBytes(n int64, seed int64) []byte {
	if n <= 0 {
		return []byte{}
	}
	out := make([]byte, n)
	st := uint32(seed) ^ 0x9e3779b9
	if st == 0 {
		st = 0x12345678
	}
	for i := int64(0); i < n; i++ {
		st ^= st << 13
		st ^= st >> 17
		st ^= st << 5
		out[i] = byte(st ^ uint32(i))
	}
	return out
}

func BytesSha256Hex(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func MakeRepeatString(unit string, count int64) string {
	if count <= 0 {
		return ""
	}
	return strings.Repeat(unit, int(count))
}

func StringUtf8ByteLen(s string) int64 {
	return int64(len(s))
}

// Construct exact valid UTF-8 boundary scalar values around UTF-16 surrogates:
// U+0000 (NUL), U+007F, U+0080, U+07FF, U+0800, U+D7FF, U+E000, U+FFFD, U+FFFF, U+10000, U+1F419, U+10FFFF
func MakeSurrogateBoundaryStr() string {
	runes := []rune{
		0x0000, 0x007F, 0x0080, 0x07FF, 0x0800,
		0xD7FF, 0xE000, 0xFFFD, 0xFFFF,
		0x10000, 0x1F419, 0x10FFFF,
	}
	return string(runes)
}

func writeRawFrame(w io.Writer, reqId uint32, opId uint16, flags uint8, status uint8, payload []byte) error {
	var hdr [12]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(len(payload)))
	binary.LittleEndian.PutUint32(hdr[4:8], reqId)
	binary.LittleEndian.PutUint16(hdr[8:10], opId)
	hdr[10] = flags
	hdr[11] = status
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		_, err := w.Write(payload)
		return err
	}
	return nil
}

func readRawFrame(r io.Reader) (uint32, uint16, uint8, uint8, []byte, error) {
	var hdr [12]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, 0, 0, 0, nil, err
	}
	pLen := binary.LittleEndian.Uint32(hdr[0:4])
	reqId := binary.LittleEndian.Uint32(hdr[4:8])
	opId := binary.LittleEndian.Uint16(hdr[8:10])
	flags := hdr[10]
	status := hdr[11]
	body := make([]byte, pLen)
	if pLen > 0 {
		if _, err := io.ReadFull(r, body); err != nil {
			return 0, 0, 0, 0, nil, err
		}
	}
	return reqId, opId, flags, status, body, nil
}

// ProbeMalformedWire sends malformed wire frames and protocol control probes directly to
// a live worker over UDS and verifies clean status=1 errors and zero crashes/desyncs.
func ProbeMalformedWire(target string, probeOpId int64) string {
	upper := strings.ToUpper(target)
	rawAddr := os.Getenv("OCTO_ADDR_" + upper)
	if rawAddr == "" {
		rawAddr = os.Getenv("OCTO_SOCK_" + upper)
	}
	if rawAddr == "" {
		return fmt.Sprintf("FAIL(%s): missing OCTO_ADDR_%s", target, upper)
	}
	network := "unix"
	addr := strings.TrimPrefix(rawAddr, "unix://")
	if strings.HasPrefix(rawAddr, "tcp://") {
		network = "tcp"
		addr = strings.TrimPrefix(rawAddr, "tcp://")
	}

	conn, err := net.DialTimeout(network, addr, 3*time.Second)
	if err != nil {
		return fmt.Sprintf("FAIL(%s): dial %s: %v", target, addr, err)
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))

	hash := os.Getenv("OCTO_SCHEMA_HASH")
	hs := make([]byte, 7+len(hash))
	copy(hs[0:4], "OCTO")
	hs[4] = 1
	binary.LittleEndian.PutUint16(hs[5:7], uint16(len(hash)))
	copy(hs[7:], hash)
	if _, err := conn.Write(hs); err != nil {
		return fmt.Sprintf("FAIL(%s): write handshake: %v", target, err)
	}
	var st [1]byte
	if _, err := io.ReadFull(conn, st[:]); err != nil || st[0] != 0 {
		return fmt.Sprintf("FAIL(%s): handshake status=%d err=%v", target, st[0], err)
	}

	sendRecv := func(reqId uint32, opId uint16, flags uint8, payload []byte) (uint32, uint16, uint8, uint8, string, error) {
		if err := writeRawFrame(conn, reqId, opId, flags, 0, payload); err != nil {
			return 0, 0, 0, 0, "", err
		}
		rid, oid, rfl, rst, body, err := readRawFrame(conn)
		return rid, oid, rfl, rst, string(body), err
	}

	// 0. SHM_NEGOTIATE (flags=7) as very first frame with nonexistent path -> (0, 0, 7, 1, "uds-only")
	if rid, oid, fl, status, body, err := sendRecv(0, 0, 7, []byte("/tmp/octo-nonexistent-probe-pre.shm")); err != nil || rid != 0 || oid != 0 || fl != 7 || status != 1 || body != "uds-only" {
		return fmt.Sprintf("FAIL(%s): pre-ping flags=7 got=(%d,%d,%d,%d,%q) err=%v", target, rid, oid, fl, status, body, err)
	}

	// 1. Pre-probe ping
	if _, _, fl, status, body, err := sendRecv(1, 0, 0, nil); err != nil || fl != 0 || status != 0 || body != "pong" {
		return fmt.Sprintf("FAIL(%s): pre-ping fl=%d st=%d body=%q err=%v", target, fl, status, body, err)
	}

	// 2. SHM_NEGOTIATE (flags=7) after UDS traffic with nonexistent path must also reply (0, 0, 7, 1, "uds-only")
	if rid, oid, fl, status, body, err := sendRecv(0, 0, 7, []byte("/tmp/octo-nonexistent-probe.shm")); err != nil || rid != 0 || oid != 0 || fl != 7 || status != 1 || body != "uds-only" {
		return fmt.Sprintf("FAIL(%s): post-ping flags=7 got=(%d,%d,%d,%d,%q) err=%v", target, rid, oid, fl, status, body, err)
	}

	op := uint16(probeOpId)

	// 3. Empty/truncated payload -> status=1
	if _, _, _, status, body, err := sendRecv(2, op, 0, []byte{}); err != nil || status != 1 || body == "" {
		return fmt.Sprintf("FAIL(%s): empty payload st=%d body=%q err=%v", target, status, body, err)
	} else if target == "rust" && (body == "rust worker handler panicked" || !strings.Contains(body, "EOF")) {
		return fmt.Sprintf("FAIL(rust): empty payload dropped real message: %q", body)
	}

	// 4. Invalid ADT tag 0xFF -> status=1 with "unknown tag"
	if _, _, _, status, body, err := sendRecv(3, op, 0, []byte{0xff}); err != nil || status != 1 || !strings.Contains(body, "unknown tag") {
		return fmt.Sprintf("FAIL(%s): invalid ADT tag st=%d body=%q err=%v", target, status, body, err)
	}

	// 5. Negative string length (-1) -> status=1
	if _, _, _, status, body, err := sendRecv(4, op, 0, []byte{0x00, 0xff, 0xff, 0xff, 0xff}); err != nil || status != 1 || body == "" {
		return fmt.Sprintf("FAIL(%s): negative strlen st=%d body=%q err=%v", target, status, body, err)
	} else if target == "rust" && !strings.Contains(strings.ToLower(body), "negative") {
		return fmt.Sprintf("FAIL(rust): negative strlen dropped real message: %q", body)
	}

	// 6. Oversized length EOF -> status=1
	if _, _, _, status, body, err := sendRecv(5, op, 0, []byte{0x00, 0x00, 0x10, 0x00, 0x00, 0x41}); err != nil || status != 1 || body == "" {
		return fmt.Sprintf("FAIL(%s): oversized strlen st=%d body=%q err=%v", target, status, body, err)
	} else if target == "rust" && !strings.Contains(body, "EOF") {
		return fmt.Sprintf("FAIL(rust): oversized strlen dropped real message: %q", body)
	}

	// 7. Invalid UTF-8 bytes
	if _, _, _, status, body, err := sendRecv(6, op, 0, []byte{0x00, 0x04, 0x00, 0x00, 0x00, 0xff, 0xfe, 0x80, 0x81}); err != nil {
		return fmt.Sprintf("FAIL(%s): invalid utf-8 io err=%v", target, err)
	} else if target == "rust" && (status != 1 || !strings.Contains(strings.ToLower(body), "utf-8")) {
		return fmt.Sprintf("FAIL(rust): invalid utf-8 st=%d body=%q", status, body)
	} else if target == "python" && (status != 1 || body == "") {
		return fmt.Sprintf("FAIL(python): invalid utf-8 st=%d body=%q", status, body)
	}

	// 8. Depth-70 recursive ProbeMsg -> status=1 with "max recursion depth exceeded (64)"
	deep := make([]byte, 75)
	for i := 0; i < 70; i++ {
		deep[i] = 1
	}
	if _, _, _, status, body, err := sendRecv(7, op, 0, deep); err != nil || status != 1 || !strings.Contains(body, "max recursion depth exceeded (64)") {
		return fmt.Sprintf("FAIL(%s): depth70 st=%d body=%q err=%v", target, status, body, err)
	}

	// 9. Unknown opId=9999 -> status=1 with "unknown endpoint opId"
	if _, _, _, status, body, err := sendRecv(8, 9999, 0, []byte{}); err != nil || status != 1 || !strings.Contains(body, "unknown endpoint opId") {
		return fmt.Sprintf("FAIL(%s): unknown opId st=%d body=%q err=%v", target, status, body, err)
	}

	// 10. Post-probe health ping on the same connection
	if _, _, fl, status, body, err := sendRecv(9, 0, 0, nil); err != nil || fl != 0 || status != 0 || body != "pong" {
		return fmt.Sprintf("FAIL(%s): post-ping fl=%d st=%d body=%q err=%v", target, fl, status, body, err)
	}

	return "OK"
}
