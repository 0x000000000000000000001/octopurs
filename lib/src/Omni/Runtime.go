package runtime

import (
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type Bytes struct {
	Data []byte
}

type Writer struct {
	buf []byte
}

type Reader struct {
	buf []byte
	pos int
}

type Responder struct {
	mu      sync.Mutex
	replied bool
	send    func(status uint8, payload []byte)
}

func NewWriter() *Writer {
	return &Writer{buf: make([]byte, 0, 128)}
}

func FinishWriter(w *Writer) *Bytes {
	out := make([]byte, len(w.buf))
	copy(out, w.buf)
	return &Bytes{Data: out}
}

func WriteU8(w *Writer, v int64) {
	w.buf = append(w.buf, byte(v&0xff))
}

func WriteI32(w *Writer, v int64) {
	var tmp [4]byte
	binary.LittleEndian.PutUint32(tmp[:], uint32(int32(v)))
	w.buf = append(w.buf, tmp[:]...)
}

func WriteF64(w *Writer, v float64) {
	var tmp [8]byte
	binary.LittleEndian.PutUint64(tmp[:], math.Float64bits(v))
	w.buf = append(w.buf, tmp[:]...)
}

func WriteBool(w *Writer, v bool) {
	if v {
		w.buf = append(w.buf, 1)
	} else {
		w.buf = append(w.buf, 0)
	}
}

func WriteString(w *Writer, s string) {
	WriteI32(w, int64(len(s)))
	w.buf = append(w.buf, s...)
}

func WriteBytes(w *Writer, b *Bytes) {
	if b == nil {
		WriteI32(w, 0)
		return
	}
	WriteI32(w, int64(len(b.Data)))
	w.buf = append(w.buf, b.Data...)
}

func NewReader(b *Bytes) *Reader {
	if b == nil {
		return &Reader{buf: nil, pos: 0}
	}
	return &Reader{buf: b.Data, pos: 0}
}

func (r *Reader) need(n int) []byte {
	if r.pos+n > len(r.buf) {
		panic(fmt.Sprintf("omnipurs wire EOF: need %d bytes at offset %d/%d", n, r.pos, len(r.buf)))
	}
	slice := r.buf[r.pos : r.pos+n]
	r.pos += n
	return slice
}

func ReadU8(r *Reader) int64 {
	return int64(r.need(1)[0])
}

func ReadI32(r *Reader) int64 {
	return int64(int32(binary.LittleEndian.Uint32(r.need(4))))
}

func ReadF64(r *Reader) float64 {
	return math.Float64frombits(binary.LittleEndian.Uint64(r.need(8)))
}

func ReadBool(r *Reader) bool {
	return r.need(1)[0] != 0
}

func ReadString(r *Reader) string {
	n := int(ReadI32(r))
	if n < 0 {
		panic(fmt.Sprintf("omnipurs wire negative string length: %d", n))
	}
	return string(r.need(n))
}

func ReadBytes(r *Reader) *Bytes {
	n := int(ReadI32(r))
	if n < 0 {
		panic(fmt.Sprintf("omnipurs wire negative bytes length: %d", n))
	}
	raw := r.need(n)
	out := make([]byte, n)
	copy(out, raw)
	return &Bytes{Data: out}
}

func BytesFromUtf8(s string) *Bytes {
	return &Bytes{Data: []byte(s)}
}

func BytesToUtf8(b *Bytes) string {
	if b == nil {
		return ""
	}
	return string(b.Data)
}

func BytesFromHex(s string) *Bytes {
	raw, err := hex.DecodeString(strings.TrimSpace(s))
	if err != nil {
		panic(fmt.Sprintf("omnipurs invalid hex: %v", err))
	}
	return &Bytes{Data: raw}
}

func BytesToHex(b *Bytes) string {
	if b == nil {
		return ""
	}
	return hex.EncodeToString(b.Data)
}

func BytesLength(b *Bytes) int64 {
	if b == nil {
		return 0
	}
	return int64(len(b.Data))
}

func BytesConcat(a, b *Bytes) *Bytes {
	var da, db []byte
	if a != nil {
		da = a.Data
	}
	if b != nil {
		db = b.Data
	}
	out := make([]byte, len(da)+len(db))
	copy(out, da)
	copy(out[len(da):], db)
	return &Bytes{Data: out}
}

func ReplyOk(r *Responder, payload *Bytes) {
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	r.replied = true
	send := r.send
	r.mu.Unlock()
	var data []byte
	if payload != nil {
		data = payload.Data
	}
	send(0, data)
}

func ReplyErr(r *Responder, msg string) {
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	r.replied = true
	send := r.send
	r.mu.Unlock()
	send(1, []byte(msg))
}

// --- Framed UDS protocol (v1) ---

type peerReply struct {
	status  uint8
	payload []byte
	err     error
}

type peerConn struct {
	conn    net.Conn
	writeMu sync.Mutex
	pendMu  sync.Mutex
	pending map[uint32]chan peerReply
	closed  bool
}

var (
	peersMu       sync.Mutex
	peers         = map[string]*peerConn{}
	reqSeq        uint32
	shutdownMu    sync.Mutex
	shutdownHooks []func()
)

func RegisterShutdownHook(fn func()) {
	shutdownMu.Lock()
	shutdownHooks = append(shutdownHooks, fn)
	shutdownMu.Unlock()
}

func runShutdownHooks() {
	shutdownMu.Lock()
	hooks := make([]func(), len(shutdownHooks))
	copy(hooks, shutdownHooks)
	shutdownHooks = nil
	shutdownMu.Unlock()
	for i := len(hooks) - 1; i >= 0; i-- {
		func(f func()) {
			defer func() { _ = recover() }()
			f()
		}(hooks[i])
	}
}

func writeFull(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		data = data[n:]
	}
	return nil
}

func writeFrame(w io.Writer, reqId uint32, opId uint16, flags uint8, status uint8, payload []byte) error {
	var hdr [12]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(len(payload)))
	binary.LittleEndian.PutUint32(hdr[4:8], reqId)
	binary.LittleEndian.PutUint16(hdr[8:10], opId)
	hdr[10] = flags
	hdr[11] = status
	if err := writeFull(w, hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		return writeFull(w, payload)
	}
	return nil
}

func readFrame(r io.Reader) (reqId uint32, opId uint16, flags uint8, status uint8, payload []byte, err error) {
	var hdr [12]byte
	if _, err = io.ReadFull(r, hdr[:]); err != nil {
		return 0, 0, 0, 0, nil, err
	}
	pLen := binary.LittleEndian.Uint32(hdr[0:4])
	reqId = binary.LittleEndian.Uint32(hdr[4:8])
	opId = binary.LittleEndian.Uint16(hdr[8:10])
	flags = hdr[10]
	status = hdr[11]
	payload = make([]byte, pLen)
	if pLen > 0 {
		if _, err = io.ReadFull(r, payload); err != nil {
			return 0, 0, 0, 0, nil, err
		}
	}
	return reqId, opId, flags, status, payload, nil
}

func clientHandshake(conn net.Conn) error {
	hash := os.Getenv("OMNI_SCHEMA_HASH")
	buf := make([]byte, 7+len(hash))
	copy(buf[0:4], "OMNI")
	buf[4] = 1
	binary.LittleEndian.PutUint16(buf[5:7], uint16(len(hash)))
	copy(buf[7:], hash)
	if err := writeFull(conn, buf); err != nil {
		return err
	}
	var st [1]byte
	if _, err := io.ReadFull(conn, st[:]); err != nil {
		return err
	}
	if st[0] != 0 {
		var lenBuf [2]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return errors.New("omnipurs handshake failed")
		}
		mLen := binary.LittleEndian.Uint16(lenBuf[:])
		msg := make([]byte, mLen)
		_, _ = io.ReadFull(conn, msg)
		return fmt.Errorf("omnipurs handshake rejected: %s", string(msg))
	}
	return nil
}

func serverHandshake(conn net.Conn) error {
	var hdr [7]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return err
	}
	if string(hdr[0:4]) != "OMNI" || hdr[4] != 1 {
		msg := "invalid protocol magic or version"
		resp := make([]byte, 3+len(msg))
		resp[0] = 1
		binary.LittleEndian.PutUint16(resp[1:3], uint16(len(msg)))
		copy(resp[3:], msg)
		_ = writeFull(conn, resp)
		return errors.New(msg)
	}
	hLen := binary.LittleEndian.Uint16(hdr[5:7])
	hashBytes := make([]byte, hLen)
	if hLen > 0 {
		if _, err := io.ReadFull(conn, hashBytes); err != nil {
			return err
		}
	}
	expected := os.Getenv("OMNI_SCHEMA_HASH")
	if expected != "" && string(hashBytes) != expected {
		msg := fmt.Sprintf("schema hash mismatch: got %s expected %s", string(hashBytes), expected)
		resp := make([]byte, 3+len(msg))
		resp[0] = 1
		binary.LittleEndian.PutUint16(resp[1:3], uint16(len(msg)))
		copy(resp[3:], msg)
		_ = writeFull(conn, resp)
		return errors.New(msg)
	}
	return writeFull(conn, []byte{0})
}

func resolveAddr(primaryEnv, legacyEnv string) (network string, addr string) {
	v := os.Getenv(primaryEnv)
	if v == "" && legacyEnv != "" {
		v = os.Getenv(legacyEnv)
	}
	if v == "" {
		return "", ""
	}
	if strings.HasPrefix(v, "tcp://") {
		return "tcp", strings.TrimPrefix(v, "tcp://")
	}
	return "unix", strings.TrimPrefix(v, "unix://")
}

func getPeer(target string) (*peerConn, error) {
	peersMu.Lock()
	defer peersMu.Unlock()
	if pc, ok := peers[target]; ok && !pc.closed {
		return pc, nil
	}
	upper := strings.ToUpper(target)
	network, addr := resolveAddr("OMNI_ADDR_"+upper, "OMNI_SOCK_"+upper)
	if addr == "" {
		return nil, fmt.Errorf("missing OMNI_ADDR_%s for target %s", upper, target)
	}
	var conn net.Conn
	var err error
	for attempt := 0; attempt < 50; attempt++ {
		conn, err = net.Dial(network, addr)
		if err == nil {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err != nil {
		return nil, fmt.Errorf("dial %s %s (%s): %w", network, addr, target, err)
	}
	if err := clientHandshake(conn); err != nil {
		_ = conn.Close()
		return nil, err
	}
	pc := &peerConn{
		conn:    conn,
		pending: make(map[uint32]chan peerReply),
	}
	peers[target] = pc
	go func() {
		for {
			reqId, _, _, status, payload, rerr := readFrame(conn)
			if rerr != nil {
				pc.pendMu.Lock()
				pc.closed = true
				for id, ch := range pc.pending {
					ch <- peerReply{err: rerr}
					delete(pc.pending, id)
				}
				pc.pendMu.Unlock()
				return
			}
			pc.pendMu.Lock()
			ch, ok := pc.pending[reqId]
			if ok {
				delete(pc.pending, reqId)
			}
			pc.pendMu.Unlock()
			if ok {
				ch <- peerReply{status: status, payload: payload}
			}
		}
	}()
	return pc, nil
}

func CallUdsImpl(target string, opId int64, site string, payload *Bytes, onErr func(string), onOk func(*Bytes)) {
	start := time.Now()
	pc, err := getPeer(target)
	if err != nil {
		onErr(err.Error())
		return
	}
	var data []byte
	if payload != nil {
		data = payload.Data
	}
	reqId := atomic.AddUint32(&reqSeq, 1)
	ch := make(chan peerReply, 1)
	pc.pendMu.Lock()
	if pc.closed {
		pc.pendMu.Unlock()
		onErr("peer connection closed")
		return
	}
	pc.pending[reqId] = ch
	pc.pendMu.Unlock()

	pc.writeMu.Lock()
	werr := writeFrame(pc.conn, reqId, uint16(opId), 0, 0, data)
	pc.writeMu.Unlock()
	if werr != nil {
		pc.pendMu.Lock()
		delete(pc.pending, reqId)
		pc.pendMu.Unlock()
		onErr(werr.Error())
		return
	}

	reply := <-ch
	if reply.err != nil {
		onErr(reply.err.Error())
		return
	}
	if os.Getenv("OMNI_TRACE") == "1" {
		self := os.Getenv("OMNI_SELF")
		if self == "" {
			self = "go"
		}
		elapsedMs := float64(time.Since(start).Microseconds()) / 1000.0
		fmt.Fprintf(os.Stderr, "[ipc] %s -> %s#%d (%s) in=%dB out=%dB %.2fms\n",
			self, target, opId, site, len(data), len(reply.payload), elapsedMs)
	}
	if reply.status != 0 {
		onErr(string(reply.payload))
		return
	}
	onOk(&Bytes{Data: reply.payload})
}

func ServeUdsImpl(handler func(int64, *Bytes, *Responder)) {
	network, addr := resolveAddr("OMNI_LISTEN", "OMNI_LISTEN_SOCK")
	if addr == "" {
		panic("OMNI_LISTEN is not set")
	}
	if network == "unix" {
		_ = os.Remove(addr)
	}
	ln, err := net.Listen(network, addr)
	if err != nil {
		panic(fmt.Sprintf("listen %s %s: %v", network, addr, err))
	}
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		_ = ln.Close()
		runShutdownHooks()
		if network == "unix" {
			_ = os.Remove(addr)
		}
		os.Exit(0)
	}()
	defer func() {
		_ = ln.Close()
		runShutdownHooks()
		if network == "unix" {
			_ = os.Remove(addr)
		}
	}()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return
			}
			continue
		}
		go func(c net.Conn) {
			defer func() { _ = c.Close() }()
			if err := serverHandshake(c); err != nil {
				return
			}
			var writeMu sync.Mutex
			for {
				reqId, opId, _, _, payload, rerr := readFrame(c)
				if rerr != nil {
					return
				}
				resp := &Responder{
					send: func(status uint8, out []byte) {
						writeMu.Lock()
						_ = writeFrame(c, reqId, opId, 0, status, out)
						writeMu.Unlock()
					},
				}
				go handler(int64(opId), &Bytes{Data: payload}, resp)
			}
		}(conn)
	}
}
