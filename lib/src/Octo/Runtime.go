package runtime

import (
	"bufio"
	"crypto/rand"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type HttpContextRaw struct {
	Method        string
	Path          string
	AuthBearer    string
	SessionCookie string
	UserAgent     string
	RemoteAddr    string
	TraceId       string
	ClientId      string
}

type ParLatch struct {
	rem atomic.Int64
}

func NewParLatch(n int64) *ParLatch {
	l := &ParLatch{}
	l.rem.Store(n)
	return l
}

func CountDownParLatch(l *ParLatch) bool {
	if l == nil {
		return true
	}
	return l.rem.Add(-1) == 0
}

func ParRunTwo(a func(), b func()) {
	parentGid := currentGid()
	httpCtxMu.RLock()
	parentCtx, hasCtx := httpCtxByGid[parentGid]
	parentCancel := cancelFlagByGid[parentGid]
	httpCtxMu.RUnlock()
	timeoutMu.RLock()
	parentTimeout := timeoutByGid[parentGid]
	timeoutMu.RUnlock()

	runChild := func(fn func(), wg *sync.WaitGroup) {
		defer wg.Done()
		var cleanCtx, cleanCancel func()
		if hasCtx {
			cleanCtx = setCurrentHttpCtx(parentCtx)
		}
		if parentCancel != nil {
			cleanCancel = setCurrentCancelFlag(parentCancel)
		}
		if parentTimeout > 0 {
			PushTimeoutMs(parentTimeout)
		}
		defer func() {
			if parentTimeout > 0 {
				PopTimeoutMs(0)
			}
			if cleanCancel != nil {
				cleanCancel()
			}
			if cleanCtx != nil {
				cleanCtx()
			}
		}()
		fn()
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go runChild(a, &wg)
	go runChild(b, &wg)
	wg.Wait()
}

var (
	timeoutMu       sync.RWMutex
	timeoutByGid    = map[uint64]int64{}
	cancelFlagByGid = map[uint64]*atomic.Bool{}
)

func setCurrentCancelFlag(flag *atomic.Bool) func() {
	gid := currentGid()
	httpCtxMu.Lock()
	cancelFlagByGid[gid] = flag
	httpCtxMu.Unlock()
	return func() {
		httpCtxMu.Lock()
		delete(cancelFlagByGid, gid)
		httpCtxMu.Unlock()
	}
}

func IsCancelledImpl() bool {
	gid := currentGid()
	httpCtxMu.RLock()
	flag := cancelFlagByGid[gid]
	httpCtxMu.RUnlock()
	return flag != nil && flag.Load()
}

func PushTimeoutMs(ms int64) int64 {
	gid := currentGid()
	timeoutMu.Lock()
	prev := timeoutByGid[gid]
	timeoutByGid[gid] = ms
	timeoutMu.Unlock()
	return prev
}

func PopTimeoutMs(prev int64) {
	gid := currentGid()
	timeoutMu.Lock()
	if prev <= 0 {
		delete(timeoutByGid, gid)
	} else {
		timeoutByGid[gid] = prev
	}
	timeoutMu.Unlock()
}

var (
	httpCtxMu    sync.RWMutex
	httpCtxByGid = map[uint64]HttpContextRaw{}
)

func currentGid() uint64 {
	var buf [64]byte
	n := runtime.Stack(buf[:], false)
	fields := strings.Fields(strings.TrimPrefix(string(buf[:n]), "goroutine "))
	if len(fields) == 0 {
		return 0
	}
	id, _ := strconv.ParseUint(fields[0], 10, 64)
	return id
}

func setCurrentHttpCtx(ctx HttpContextRaw) func() {
	gid := currentGid()
	httpCtxMu.Lock()
	httpCtxByGid[gid] = ctx
	httpCtxMu.Unlock()
	return func() {
		httpCtxMu.Lock()
		delete(httpCtxByGid, gid)
		httpCtxMu.Unlock()
	}
}

func GetHttpContextImpl() HttpContextRaw {
	gid := currentGid()
	httpCtxMu.RLock()
	ctx := httpCtxByGid[gid]
	httpCtxMu.RUnlock()
	return ctx
}

func SetBrowserAuthTokenImpl(_ string) {}

func RegisterBrowserPushImpl(_ int64, _ func([]byte)) {}

func SubscribeChannelImpl(_ string, _ func([]byte)) int64 { return 0 }

func UnsubscribeChannelImpl(_ int64) {}

// --- Gateway Push Hub (WS + SSE) & Cross-Worker UDS Push Relay ---

type pushSink struct {
	id       uint64
	clientId string
	send     func(frameKind uint8, routeKey string, payload []byte) error
}

var (
	pushHubMu       sync.RWMutex
	pushHubActive   atomic.Bool
	pushSinkSeq     uint64
	pushSinks       = map[uint64]*pushSink{}
	pushUserByCid   = map[string]string{}
	pushTopicsByCid = map[string]map[string]bool{}
)

func registerPushSink(clientId string, sendFn func(frameKind uint8, routeKey string, payload []byte) error) uint64 {
	id := atomic.AddUint64(&pushSinkSeq, 1)
	pushHubMu.Lock()
	pushSinks[id] = &pushSink{id: id, clientId: clientId, send: sendFn}
	pushHubMu.Unlock()
	return id
}

func unregisterPushSink(id uint64) {
	pushHubMu.Lock()
	if s, ok := pushSinks[id]; ok {
		cid := s.clientId
		delete(pushSinks, id)
		if cid != "" {
			hasOther := false
			for _, other := range pushSinks {
				if other.clientId == cid {
					hasOther = true
					break
				}
			}
			if !hasOther {
				delete(pushUserByCid, cid)
				delete(pushTopicsByCid, cid)
			}
		}
	}
	pushHubMu.Unlock()
}

func BindClientUserImpl(uid string) {
	cid := GetHttpContextImpl().ClientId
	if cid == "" {
		return
	}
	pushHubMu.Lock()
	if uid == "" {
		delete(pushUserByCid, cid)
	} else {
		pushUserByCid[cid] = uid
	}
	pushHubMu.Unlock()
}

func JoinClientTopicImpl(topic string) {
	cid := GetHttpContextImpl().ClientId
	if cid == "" || topic == "" {
		return
	}
	pushHubMu.Lock()
	ts := pushTopicsByCid[cid]
	if ts == nil {
		ts = map[string]bool{}
		pushTopicsByCid[cid] = ts
	}
	ts[topic] = true
	pushHubMu.Unlock()
}

func LeaveClientTopicImpl(topic string) {
	cid := GetHttpContextImpl().ClientId
	if cid == "" || topic == "" {
		return
	}
	pushHubMu.Lock()
	if ts := pushTopicsByCid[cid]; ts != nil {
		delete(ts, topic)
	}
	pushHubMu.Unlock()
}

func deliverPushLocal(audKind uint8, audKey string, frameKind uint8, routeKey string, payload []byte) {
	pushHubMu.RLock()
	var targets []*pushSink
	for _, s := range pushSinks {
		match := false
		switch audKind {
		case 0: // All
			match = true
		case 1: // Client
			match = s.clientId != "" && s.clientId == audKey
		case 2: // User
			match = s.clientId != "" && pushUserByCid[s.clientId] == audKey
		case 3: // Topic
			if ts := pushTopicsByCid[s.clientId]; ts != nil && ts[audKey] {
				match = true
			}
		}
		if match {
			targets = append(targets, s)
		}
	}
	pushHubMu.RUnlock()

	for _, s := range targets {
		if err := s.send(frameKind, routeKey, payload); err != nil {
			unregisterPushSink(s.id)
		}
	}
}

func encodePushRelayPacket(audKind uint8, audKey string, frameKind uint8, routeKey string, payload []byte) []byte {
	ak := []byte(audKey)
	rk := []byte(routeKey)
	buf := make([]byte, 1+2+len(ak)+1+2+len(rk)+4+len(payload))
	off := 0
	buf[off] = audKind
	off++
	binary.LittleEndian.PutUint16(buf[off:off+2], uint16(len(ak)))
	off += 2
	copy(buf[off:off+len(ak)], ak)
	off += len(ak)
	buf[off] = frameKind
	off++
	binary.LittleEndian.PutUint16(buf[off:off+2], uint16(len(rk)))
	off += 2
	copy(buf[off:off+len(rk)], rk)
	off += len(rk)
	binary.LittleEndian.PutUint32(buf[off:off+4], uint32(len(payload)))
	off += 4
	copy(buf[off:], payload)
	return buf
}

func decodePushRelayPacket(pkt []byte) (uint8, string, uint8, string, []byte, bool) {
	if len(pkt) < 3 {
		return 0, "", 0, "", nil, false
	}
	audKind := pkt[0]
	audLen := int(binary.LittleEndian.Uint16(pkt[1:3]))
	off := 3
	if len(pkt) < off+audLen+3 {
		return 0, "", 0, "", nil, false
	}
	audKey := string(pkt[off : off+audLen])
	off += audLen
	frameKind := pkt[off]
	routeLen := int(binary.LittleEndian.Uint16(pkt[off+1 : off+3]))
	off += 3
	if len(pkt) < off+routeLen+4 {
		return 0, "", 0, "", nil, false
	}
	routeKey := string(pkt[off : off+routeLen])
	off += routeLen
	pLen := int(binary.LittleEndian.Uint32(pkt[off : off+4]))
	off += 4
	if len(pkt) < off+pLen {
		return 0, "", 0, "", nil, false
	}
	return audKind, audKey, frameKind, routeKey, pkt[off : off+pLen], true
}

// --- Multi-replica Push Pub-Sub Bridge (Redis RESP2 over pure stdlib TCP) ---

type pushBrokerCfg struct {
	addr     string
	user     string
	pass     string
	channel  string
}

var (
	pushReplicaOnce sync.Once
	pushReplicaId   string
	pushPubMu       sync.Mutex
	pushPubConn     net.Conn
)

func getPushReplicaId() string {
	pushReplicaOnce.Do(func() {
		var b [8]byte
		_, _ = rand.Read(b[:])
		pushReplicaId = hex.EncodeToString(b[:])
	})
	return pushReplicaId
}

func parsePushBrokerUri() *pushBrokerCfg {
	raw := strings.TrimSpace(os.Getenv("OCTO_PUSH_BROKER"))
	if raw == "" || !strings.HasPrefix(raw, "redis://") {
		return nil
	}
	rest := strings.TrimPrefix(raw, "redis://")
	user, pass := "", ""
	if at := strings.LastIndex(rest, "@"); at >= 0 {
		auth := rest[:at]
		rest = rest[at+1:]
		if col := strings.Index(auth, ":"); col >= 0 {
			user = auth[:col]
			pass = auth[col+1:]
		} else {
			pass = auth
		}
	}
	channel := ""
	if sl := strings.Index(rest, "/"); sl >= 0 {
		channel = strings.TrimPrefix(rest[sl+1:], "/")
		rest = rest[:sl]
	}
	if !strings.Contains(rest, ":") {
		rest = rest + ":6379"
	}
	if channel == "" {
		h := os.Getenv("OCTO_SCHEMA_HASH")
		if len(h) > 12 {
			h = h[:12]
		}
		if h != "" {
			channel = "octo:push:" + h
		} else {
			channel = "octo:push"
		}
	}
	return &pushBrokerCfg{addr: rest, user: user, pass: pass, channel: channel}
}

func encodeRespCmd(args ...string) []byte {
	var b strings.Builder
	b.WriteString("*")
	b.WriteString(strconv.Itoa(len(args)))
	b.WriteString("\r\n")
	for _, a := range args {
		b.WriteString("$")
		b.WriteString(strconv.Itoa(len(a)))
		b.WriteString("\r\n")
		b.WriteString(a)
		b.WriteString("\r\n")
	}
	return []byte(b.String())
}

func respAuthIfNeeded(conn net.Conn, br *bufio.Reader, cfg *pushBrokerCfg) error {
	if cfg.pass == "" {
		return nil
	}
	var cmd []byte
	if cfg.user != "" {
		cmd = encodeRespCmd("AUTH", cfg.user, cfg.pass)
	} else {
		cmd = encodeRespCmd("AUTH", cfg.pass)
	}
	if err := writeFull(conn, cmd); err != nil {
		return err
	}
	line, err := br.ReadString('\n')
	if err != nil {
		return err
	}
	if strings.HasPrefix(line, "-") {
		return fmt.Errorf("redis auth failed: %s", strings.TrimSpace(line))
	}
	return nil
}

func readRespValue(br *bufio.Reader) (any, error) {
	line, err := br.ReadString('\n')
	if err != nil {
		return nil, err
	}
	line = strings.TrimRight(line, "\r\n")
	if len(line) == 0 {
		return nil, io.EOF
	}
	switch line[0] {
	case '+', '-', ':':
		return line[1:], nil
	case '$':
		n, err := strconv.Atoi(line[1:])
		if err != nil {
			return nil, err
		}
		if n < 0 {
			return "", nil
		}
		buf := make([]byte, n+2)
		if _, err := io.ReadFull(br, buf); err != nil {
			return nil, err
		}
		return string(buf[:n]), nil
	case '*':
		n, err := strconv.Atoi(line[1:])
		if err != nil {
			return nil, err
		}
		if n < 0 {
			return []any(nil), nil
		}
		arr := make([]any, n)
		for i := 0; i < n; i++ {
			v, err := readRespValue(br)
			if err != nil {
				return nil, err
			}
			arr[i] = v
		}
		return arr, nil
	default:
		return line, nil
	}
}

func publishPushToBroker(audKind uint8, audKey string, frameKind uint8, routeKey string, payload []byte) {
	cfg := parsePushBrokerUri()
	if cfg == nil {
		return
	}
	pkt := encodePushRelayPacket(audKind, audKey, frameKind, routeKey, payload)
	env := getPushReplicaId() + ":" + base64.StdEncoding.EncodeToString(pkt)
	cmd := encodeRespCmd("PUBLISH", cfg.channel, env)

	pushPubMu.Lock()
	defer pushPubMu.Unlock()
	for attempt := 0; attempt < 2; attempt++ {
		if pushPubConn == nil {
			c, err := net.DialTimeout("tcp", cfg.addr, 2*time.Second)
			if err != nil {
				return
			}
			br := bufio.NewReader(c)
			if err := respAuthIfNeeded(c, br, cfg); err != nil {
				_ = c.Close()
				return
			}
			pushPubConn = c
		}
		_ = pushPubConn.SetDeadline(time.Now().Add(2 * time.Second))
		if err := writeFull(pushPubConn, cmd); err != nil {
			_ = pushPubConn.Close()
			pushPubConn = nil
			continue
		}
		br := bufio.NewReader(pushPubConn)
		if _, err := readRespValue(br); err != nil {
			_ = pushPubConn.Close()
			pushPubConn = nil
			continue
		}
		_ = pushPubConn.SetDeadline(time.Time{})
		return
	}
}

func deliverPushAndBroadcast(audKind uint8, audKey string, frameKind uint8, routeKey string, payload []byte) {
	deliverPushLocal(audKind, audKey, frameKind, routeKey, payload)
	publishPushToBroker(audKind, audKey, frameKind, routeKey, payload)
}

func startPushBrokerSubscriber() func() {
	cfg := parsePushBrokerUri()
	if cfg == nil {
		return func() {}
	}
	selfId := getPushReplicaId()
	var stopped atomic.Bool
	var connMu sync.Mutex
	var activeConn net.Conn

	go func() {
		for !stopped.Load() {
			c, err := net.DialTimeout("tcp", cfg.addr, 2*time.Second)
			if err != nil {
				time.Sleep(250 * time.Millisecond)
				continue
			}
			connMu.Lock()
			if stopped.Load() {
				connMu.Unlock()
				_ = c.Close()
				return
			}
			activeConn = c
			connMu.Unlock()

			br := bufio.NewReader(c)
			if err := respAuthIfNeeded(c, br, cfg); err != nil {
				_ = c.Close()
				time.Sleep(500 * time.Millisecond)
				continue
			}
			if err := writeFull(c, encodeRespCmd("SUBSCRIBE", cfg.channel)); err != nil {
				_ = c.Close()
				time.Sleep(250 * time.Millisecond)
				continue
			}
			for !stopped.Load() {
				val, err := readRespValue(br)
				if err != nil {
					break
				}
				arr, ok := val.([]any)
				if !ok || len(arr) < 3 {
					continue
				}
				kind, _ := arr[0].(string)
				if kind != "message" {
					continue
				}
				msg, _ := arr[2].(string)
				sep := strings.IndexByte(msg, ':')
				if sep <= 0 {
					continue
				}
				if msg[:sep] == selfId {
					continue
				}
				pkt, derr := base64.StdEncoding.DecodeString(msg[sep+1:])
				if derr != nil {
					continue
				}
				if ak, akey, fk, rkey, pl, ok := decodePushRelayPacket(pkt); ok {
					deliverPushLocal(ak, akey, fk, rkey, pl)
				}
			}
			_ = c.Close()
			if !stopped.Load() {
				time.Sleep(250 * time.Millisecond)
			}
		}
	}()

	return func() {
		stopped.Store(true)
		connMu.Lock()
		if activeConn != nil {
			_ = activeConn.Close()
		}
		connMu.Unlock()
		pushPubMu.Lock()
		if pushPubConn != nil {
			_ = pushPubConn.Close()
			pushPubConn = nil
		}
		pushPubMu.Unlock()
	}
}

func BrowserPushImpl(audKind int64, audKey string, frameKind int64, routeKey string, payload []byte) {
	if pushHubActive.Load() {
		deliverPushAndBroadcast(uint8(audKind), audKey, uint8(frameKind), routeKey, payload)
		return
	}
	network, addr := resolveAddr("OCTO_PUSH_ADDR", "")
	if addr == "" {
		return
	}
	conn, err := net.DialTimeout(network, addr, 2*time.Second)
	if err != nil {
		return
	}
	defer func() { _ = conn.Close() }()
	pkt := encodePushRelayPacket(uint8(audKind), audKey, uint8(frameKind), routeKey, payload)
	_ = writeFull(conn, pkt)
}

func startPushRelayListener() func() {
	network, addr := resolveAddr("OCTO_PUSH_LISTEN", "")
	if addr == "" {
		return func() {}
	}
	if network == "unix" {
		_ = os.Remove(addr)
	}
	ln, err := net.Listen(network, addr)
	if err != nil {
		return func() {}
	}
	go func() {
		for {
			c, aerr := ln.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer func() { _ = conn.Close() }()
				for {
					var hdr1 [3]byte
					if _, err := io.ReadFull(conn, hdr1[:]); err != nil {
						return
					}
					audKind := hdr1[0]
					audLen := binary.LittleEndian.Uint16(hdr1[1:3])
					audBytes := make([]byte, audLen)
					if audLen > 0 {
						if _, err := io.ReadFull(conn, audBytes); err != nil {
							return
						}
					}
					var hdr2 [3]byte
					if _, err := io.ReadFull(conn, hdr2[:]); err != nil {
						return
					}
					frameKind := hdr2[0]
					routeLen := binary.LittleEndian.Uint16(hdr2[1:3])
					routeBytes := make([]byte, routeLen)
					if routeLen > 0 {
						if _, err := io.ReadFull(conn, routeBytes); err != nil {
							return
						}
					}
					var lenBuf [4]byte
					if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
						return
					}
					pLen := binary.LittleEndian.Uint32(lenBuf[:])
					payload := make([]byte, pLen)
					if pLen > 0 {
						if _, err := io.ReadFull(conn, payload); err != nil {
							return
						}
					}
					deliverPushAndBroadcast(audKind, string(audBytes), frameKind, string(routeBytes), payload)
				}
			}(c)
		}
	}()
	return func() {
		_ = ln.Close()
		if network == "unix" {
			_ = os.Remove(addr)
		}
	}
}

type Writer struct {
	buf []byte
}

type Reader struct {
	buf   []byte
	pos   int
	depth int
}

type Responder struct {
	mu        sync.Mutex
	replied   bool
	cancelled *atomic.Bool
	creditCh  chan struct{}
	credits   atomic.Int64
	send      func(flags uint8, status uint8, payload []byte)
}

func streamWindowSize() int64 {
	if s := os.Getenv("OCTO_STREAM_WINDOW"); s != "" {
		if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
			return n
		}
	}
	return 64
}

func newResponder(sendFn func(flags uint8, status uint8, payload []byte)) *Responder {
	r := &Responder{
		cancelled: &atomic.Bool{},
		creditCh:  make(chan struct{}, 1),
		send:      sendFn,
	}
	r.credits.Store(streamWindowSize())
	return r
}

func (r *Responder) cancel() {
	if r.cancelled != nil {
		r.cancelled.Store(true)
	}
	select {
	case r.creditCh <- struct{}{}:
	default:
	}
}

func (r *Responder) addCredits(n int64) {
	if n <= 0 {
		return
	}
	r.credits.Add(n)
	select {
	case r.creditCh <- struct{}{}:
	default:
	}
}

func NewWriter() *Writer {
	return &Writer{buf: make([]byte, 0, 128)}
}

func FinishWriter(w *Writer) []byte {
	out := make([]byte, len(w.buf))
	copy(out, w.buf)
	return out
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

func WriteBytes(w *Writer, b []byte) {
	WriteI32(w, int64(len(b)))
	w.buf = append(w.buf, b...)
}

func WriteArrayBufferRaw(w *Writer, ab []byte) {
	WriteBytes(w, ab)
}

func NewReader(b []byte) *Reader {
	return &Reader{buf: b, pos: 0}
}

func (r *Reader) need(n int) []byte {
	if n < 0 || r.pos+n > len(r.buf) {
		panic(fmt.Sprintf("octopurs wire EOF: need %d bytes at offset %d/%d", n, r.pos, len(r.buf)))
	}
	slice := r.buf[r.pos : r.pos+n]
	r.pos += n
	return slice
}

func ReaderEnterDepth(r *Reader) {
	r.depth++
	if r.depth > 64 {
		panic("octopurs wire max recursion depth exceeded (64)")
	}
}

func ReaderLeaveDepth(r *Reader) {
	if r.depth > 0 {
		r.depth--
	}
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
	if n < 0 || n > len(r.buf)-r.pos {
		panic(fmt.Sprintf("octopurs wire invalid string length: %d", n))
	}
	return string(r.need(n))
}

func ReadBytes(r *Reader) []byte {
	n := int(ReadI32(r))
	if n < 0 || n > len(r.buf)-r.pos {
		panic(fmt.Sprintf("octopurs wire invalid bytes length: %d", n))
	}
	raw := r.need(n)
	out := make([]byte, n)
	copy(out, raw)
	return out
}

func ReadArrayBufferRaw(r *Reader) []byte {
	return ReadBytes(r)
}

func BytesFromUtf8(s string) []byte {
	return []byte(s)
}

func BytesToUtf8(b []byte) string {
	return string(b)
}

func BytesFromHex(s string) []byte {
	raw, err := hex.DecodeString(strings.TrimSpace(s))
	if err != nil {
		panic(fmt.Sprintf("octopurs invalid hex: %v", err))
	}
	return raw
}

func BytesToHex(b []byte) string {
	return hex.EncodeToString(b)
}

func BytesLength(b []byte) int64 {
	return int64(len(b))
}

func BytesConcat(a, b []byte) []byte {
	out := make([]byte, len(a)+len(b))
	copy(out, a)
	copy(out[len(a):], b)
	return out
}

type ShmRefRaw struct {
	Path    string
	ByteLen int64
}

var shmCounter uint64

func octoShmDir() string {
	d := os.Getenv("OCTO_RUN_DIR")
	if d == "" {
		d = "/tmp/octopurs"
	}
	_ = os.MkdirAll(d, 0o700)
	return d
}

func ShmWriteImpl(data []byte) ShmRefRaw {
	seq := atomic.AddUint64(&shmCounter, 1)
	p := filepath.Join(octoShmDir(), fmt.Sprintf("shm-go-%d-%d.bin", os.Getpid(), seq))
	f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o600)
	if err != nil {
		panic(fmt.Sprintf("octopurs shmWrite open %s: %v", p, err))
	}
	defer func() { _ = f.Close() }()
	n := len(data)
	if n > 0 {
		if err := f.Truncate(int64(n)); err != nil {
			panic(fmt.Sprintf("octopurs shmWrite truncate %s: %v", p, err))
		}
		mapped, err := syscall.Mmap(int(f.Fd()), 0, n, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
		if err != nil {
			if _, werr := f.Write(data); werr != nil {
				panic(fmt.Sprintf("octopurs shmWrite fallback %s: %v", p, werr))
			}
		} else {
			copy(mapped, data)
			_ = syscall.Munmap(mapped)
		}
	}
	return ShmRefRaw{Path: p, ByteLen: int64(n)}
}

func ShmReadImpl(ref ShmRefRaw) []byte {
	if ref.ByteLen <= 0 {
		return []byte{}
	}
	f, err := os.Open(ref.Path)
	if err != nil {
		panic(fmt.Sprintf("octopurs shmRead open %s: %v", ref.Path, err))
	}
	defer func() { _ = f.Close() }()
	n := int(ref.ByteLen)
	mapped, err := syscall.Mmap(int(f.Fd()), 0, n, syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		b, rerr := os.ReadFile(ref.Path)
		if rerr != nil {
			panic(fmt.Sprintf("octopurs shmRead fallback %s: %v", ref.Path, rerr))
		}
		return b
	}
	out := make([]byte, n)
	copy(out, mapped)
	_ = syscall.Munmap(mapped)
	return out
}

func ShmUnlinkImpl(ref ShmRefRaw) {
	if ref.Path != "" {
		_ = os.Remove(ref.Path)
	}
}

func ReplyOk(r *Responder, payload []byte) {
	if r.cancelled != nil && r.cancelled.Load() {
		return
	}
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	r.replied = true
	send := r.send
	r.mu.Unlock()
	send(0, 0, payload)
}

func ReplyErr(r *Responder, msg string) {
	if r.cancelled != nil && r.cancelled.Load() {
		return
	}
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	r.replied = true
	send := r.send
	r.mu.Unlock()
	send(0, 1, []byte(msg))
}

func SendStreamChunk(r *Responder, payload []byte) {
	for {
		if r.cancelled != nil && r.cancelled.Load() {
			return
		}
		cur := r.credits.Load()
		if cur > 0 {
			if r.credits.CompareAndSwap(cur, cur-1) {
				break
			}
			continue
		}
		if r.creditCh == nil {
			break
		}
		<-r.creditCh
	}
	if r.cancelled != nil && r.cancelled.Load() {
		return
	}
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	send := r.send
	r.mu.Unlock()
	send(1, 0, payload)
}

func SendStreamEnd(r *Responder) {
	if r.cancelled != nil && r.cancelled.Load() {
		return
	}
	r.mu.Lock()
	if r.replied {
		r.mu.Unlock()
		return
	}
	r.replied = true
	send := r.send
	r.mu.Unlock()
	send(2, 0, nil)
}

// --- Framed UDS protocol (v1) ---

type peerReply struct {
	flags   uint8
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
	hash := os.Getenv("OCTO_SCHEMA_HASH")
	buf := make([]byte, 7+len(hash))
	copy(buf[0:4], "OCTO")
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
			return errors.New("octopurs handshake failed")
		}
		mLen := binary.LittleEndian.Uint16(lenBuf[:])
		msg := make([]byte, mLen)
		_, _ = io.ReadFull(conn, msg)
		return fmt.Errorf("octopurs handshake rejected: %s", string(msg))
	}
	return nil
}

func serverHandshake(conn net.Conn) error {
	var hdr [7]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return err
	}
	if string(hdr[0:4]) != "OCTO" || hdr[4] != 1 {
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
	expected := os.Getenv("OCTO_SCHEMA_HASH")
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
	network, addr := resolveAddr("OCTO_ADDR_"+upper, "OCTO_SOCK_"+upper)
	if addr == "" {
		return nil, fmt.Errorf("missing OCTO_ADDR_%s for target %s", upper, target)
	}
	var conn net.Conn
	var err error
	for attempt := 0; attempt < 100; attempt++ {
		conn, err = net.Dial(network, addr)
		if err == nil {
			if herr := clientHandshake(conn); herr == nil {
				break
			} else {
				_ = conn.Close()
				conn = nil
				err = herr
				if strings.Contains(herr.Error(), "handshake rejected:") {
					return nil, herr
				}
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	if err != nil || conn == nil {
		return nil, fmt.Errorf("dial %s %s (%s): %w", network, addr, target, err)
	}
	pc := &peerConn{
		conn:    conn,
		pending: make(map[uint32]chan peerReply),
	}
	peers[target] = pc
	go func() {
		for {
			reqId, _, flags, status, payload, rerr := readFrame(conn)
			if rerr != nil {
				pc.pendMu.Lock()
				pc.closed = true
				for id, ch := range pc.pending {
					ch <- peerReply{err: rerr}
					delete(pc.pending, id)
				}
				pc.pendMu.Unlock()
				invalidatePeer(target, pc)
				return
			}
			pc.pendMu.Lock()
			ch, ok := pc.pending[reqId]
			isChunk := flags == 1 && status == 0
			if ok && !isChunk {
				delete(pc.pending, reqId)
			}
			pc.pendMu.Unlock()
			if ok {
				ch <- peerReply{flags: flags, status: status, payload: payload}
			}
		}
	}()
	return pc, nil
}

func callTimeoutDuration() time.Duration {
	base := 30 * time.Second
	if s := os.Getenv("OCTO_CALL_TIMEOUT_MS"); s != "" {
		if ms, err := strconv.Atoi(s); err == nil && ms > 0 {
			base = time.Duration(ms) * time.Millisecond
		}
	}
	gid := currentGid()
	timeoutMu.RLock()
	scopedMs := timeoutByGid[gid]
	timeoutMu.RUnlock()
	if scopedMs > 0 {
		scoped := time.Duration(scopedMs) * time.Millisecond
		if scoped < base {
			return scoped
		}
	}
	return base
}

func currentTraceSuffix() string {
	ctx := GetHttpContextImpl()
	if ctx.TraceId != "" {
		return " trace=" + ctx.TraceId
	}
	return ""
}

var (
	metricsUdpOnce sync.Once
	metricsUdpConn net.Conn
)

func emitRpcMetric(from string, to string, opId int64, status string, ms float64) {
	addr := os.Getenv("OCTO_METRICS_UDP")
	if addr == "" {
		return
	}
	metricsUdpOnce.Do(func() {
		if c, err := net.Dial("udp4", addr); err == nil {
			metricsUdpConn = c
		}
	})
	if metricsUdpConn != nil {
		_, _ = fmt.Fprintf(metricsUdpConn, "%s %s %d %s %.4f\n", from, to, opId, status, ms)
	}
}

func sendCancelFrame(pc *peerConn, reqId uint32, opId uint16) {
	pc.writeMu.Lock()
	_ = writeFrame(pc.conn, reqId, opId, 4, 0, nil)
	pc.writeMu.Unlock()
}

func sendStreamCreditFrame(pc *peerConn, reqId uint32, opId uint16, credit uint32) {
	var buf [4]byte
	binary.LittleEndian.PutUint32(buf[:], credit)
	pc.writeMu.Lock()
	_ = writeFrame(pc.conn, reqId, opId, 5, 0, buf[:])
	pc.writeMu.Unlock()
}

func invalidatePeer(target string, stale *peerConn) {
	peersMu.Lock()
	if cur, ok := peers[target]; ok && cur == stale {
		delete(peers, target)
	}
	peersMu.Unlock()
	if stale != nil && stale.conn != nil {
		_ = stale.conn.Close()
	}
}

func CallUdsImpl(target string, opId int64, site string, data []byte, onErr func(string), onOk func([]byte)) {
	start := time.Now()
	timeout := callTimeoutDuration()

	var lastErr string
	for attempt := 0; attempt < 6; attempt++ {
		if attempt > 0 {
			delay := 50 * attempt
			if delay > 250 {
				delay = 250
			}
			time.Sleep(time.Duration(delay) * time.Millisecond)
		}
		pc, err := getPeer(target)
		if err != nil {
			lastErr = err.Error()
			if strings.Contains(lastErr, "handshake rejected:") {
				onErr(lastErr)
				return
			}
			continue
		}
		reqId := atomic.AddUint32(&reqSeq, 1)
		ch := make(chan peerReply, 1)
		pc.pendMu.Lock()
		if pc.closed {
			pc.pendMu.Unlock()
			invalidatePeer(target, pc)
			lastErr = "peer connection closed"
			continue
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
			invalidatePeer(target, pc)
			lastErr = werr.Error()
			continue
		}

		timer := time.NewTimer(timeout)
		var reply peerReply
		var timedOut bool
		select {
		case reply = <-ch:
			timer.Stop()
		case <-timer.C:
			timedOut = true
			pc.pendMu.Lock()
			delete(pc.pending, reqId)
			pc.pendMu.Unlock()
		}
		if timedOut {
			sendCancelFrame(pc, reqId, uint16(opId))
			self := os.Getenv("OCTO_SELF")
			if self == "" {
				self = "go"
			}
			emitRpcMetric(self, target, opId, "error", float64(time.Since(start).Microseconds())/1000.0)
			onErr(fmt.Sprintf("octopurs RPC timeout (%v) calling %s#%d (%s)", timeout, target, opId, site))
			return
		}
		if reply.err != nil {
			invalidatePeer(target, pc)
			lastErr = reply.err.Error()
			continue
		}
		self := os.Getenv("OCTO_SELF")
		if self == "" {
			self = "go"
		}
		elapsedMs := float64(time.Since(start).Microseconds()) / 1000.0
		if reply.status != 0 {
			emitRpcMetric(self, target, opId, "error", elapsedMs)
		} else {
			emitRpcMetric(self, target, opId, "ok", elapsedMs)
		}
		if os.Getenv("OCTO_TRACE") == "1" {
			fmt.Fprintf(os.Stderr, "[ipc] %s -> %s#%d (%s)%s in=%dB out=%dB %.2fms\n",
				self, target, opId, site, currentTraceSuffix(), len(data), len(reply.payload), elapsedMs)
		}
		if reply.status != 0 {
			onErr(string(reply.payload))
			return
		}
		onOk(reply.payload)
		return
	}
	onErr(lastErr)
}

func CallForgetUdsImpl(target string, opId int64, site string, data []byte, onErr func(string), onDone func()) {
	start := time.Now()
	var lastErr string
	for attempt := 0; attempt < 6; attempt++ {
		if attempt > 0 {
			delay := 50 * attempt
			if delay > 250 {
				delay = 250
			}
			time.Sleep(time.Duration(delay) * time.Millisecond)
		}
		pc, err := getPeer(target)
		if err != nil {
			lastErr = err.Error()
			if strings.Contains(lastErr, "handshake rejected:") {
				onErr(lastErr)
				return
			}
			continue
		}
		reqId := atomic.AddUint32(&reqSeq, 1)
		pc.writeMu.Lock()
		werr := writeFrame(pc.conn, reqId, uint16(opId), 6, 0, data)
		pc.writeMu.Unlock()
		if werr != nil {
			invalidatePeer(target, pc)
			lastErr = werr.Error()
			continue
		}
		if os.Getenv("OCTO_TRACE") == "1" {
			self := os.Getenv("OCTO_SELF")
			if self == "" {
				self = "go"
			}
			elapsedMs := float64(time.Since(start).Microseconds()) / 1000.0
			fmt.Fprintf(os.Stderr, "[ipc] %s -> %s#%d (%s)%s forget in=%dB %.2fms\n",
				self, target, opId, site, currentTraceSuffix(), len(data), elapsedMs)
		}
		onDone()
		return
	}
	onErr(lastErr)
}

func CallStreamUdsImpl(target string, opId int64, site string, data []byte, onChunk func([]byte), onErr func(string), onDone func()) {
	start := time.Now()
	timeout := callTimeoutDuration()

	pc, err := getPeer(target)
	if err != nil {
		onErr(err.Error())
		return
	}
	reqId := atomic.AddUint32(&reqSeq, 1)
	ch := make(chan peerReply, 64)
	pc.pendMu.Lock()
	if pc.closed {
		pc.pendMu.Unlock()
		invalidatePeer(target, pc)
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
		invalidatePeer(target, pc)
		onErr(werr.Error())
		return
	}

	chunks := 0
	totalOut := 0
	window := streamWindowSize()
	refillThreshold := window / 2
	if refillThreshold < 1 {
		refillThreshold = 1
	}
	unacked := int64(0)
	for {
		timer := time.NewTimer(timeout)
		var reply peerReply
		var timedOut bool
		select {
		case reply = <-ch:
			timer.Stop()
		case <-timer.C:
			timedOut = true
			pc.pendMu.Lock()
			delete(pc.pending, reqId)
			pc.pendMu.Unlock()
		}
		if timedOut {
			sendCancelFrame(pc, reqId, uint16(opId))
			onErr(fmt.Sprintf("octopurs stream timeout (%v) calling %s#%d (%s)", timeout, target, opId, site))
			return
		}
		if reply.err != nil {
			invalidatePeer(target, pc)
			onErr(reply.err.Error())
			return
		}
		if reply.status != 0 || reply.flags == 3 {
			onErr(string(reply.payload))
			return
		}
		if reply.flags == 1 {
			chunks++
			totalOut += len(reply.payload)
			onChunk(reply.payload)
			unacked++
			if unacked >= refillThreshold {
				sendStreamCreditFrame(pc, reqId, uint16(opId), uint32(unacked))
				unacked = 0
			}
			continue
		}
		// flags == 2 (stream end) or 0
		if os.Getenv("OCTO_TRACE") == "1" {
			self := os.Getenv("OCTO_SELF")
			if self == "" {
				self = "go"
			}
			elapsedMs := float64(time.Since(start).Microseconds()) / 1000.0
			fmt.Fprintf(os.Stderr, "[ipc] %s -> %s#%d (%s)%s stream chunks=%d in=%dB out=%dB %.2fms\n",
				self, target, opId, site, currentTraceSuffix(), chunks, len(data), totalOut, elapsedMs)
		}
		onDone()
		return
	}
}

func ServeUdsImpl(handler func(int64, []byte, *Responder)) {
	network, addr := resolveAddr("OCTO_LISTEN", "OCTO_LISTEN_SOCK")
	if addr == "" {
		panic("OCTO_LISTEN is not set")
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
			var activeMu sync.Mutex
			activeResps := map[uint32]*Responder{}
			defer func() {
				activeMu.Lock()
				for _, r := range activeResps {
					r.cancel()
				}
				activeMu.Unlock()
			}()
			for {
				reqId, opId, flags, _, payload, rerr := readFrame(c)
				if rerr != nil {
					return
				}
				if flags == 4 {
					activeMu.Lock()
					if ar, ok := activeResps[reqId]; ok {
						ar.cancel()
					}
					activeMu.Unlock()
					continue
				}
				if flags == 5 {
					if len(payload) >= 4 {
						credit := int64(binary.LittleEndian.Uint32(payload[0:4]))
						activeMu.Lock()
						if ar, ok := activeResps[reqId]; ok {
							ar.addCredits(credit)
						}
						activeMu.Unlock()
					}
					continue
				}
				if flags == 6 {
					// Fire-and-forget request: execute asynchronously with no-op responder.
					noopResp := newResponder(func(uint8, uint8, []byte) {})
					go func(oid uint16, body []byte, r *Responder) {
						defer func() {
							PopTimeoutMs(0)
							_ = recover()
						}()
						handler(int64(oid), body, r)
					}(opId, payload, noopResp)
					continue
				}
				resp := newResponder(func(fl uint8, status uint8, out []byte) {
					writeMu.Lock()
					_ = writeFrame(c, reqId, opId, fl, status, out)
					writeMu.Unlock()
				})
				activeMu.Lock()
				activeResps[reqId] = resp
				activeMu.Unlock()
				go func(rid uint32, oid uint16, body []byte, r *Responder) {
					clearCancel := setCurrentCancelFlag(r.cancelled)
					defer func() {
						PopTimeoutMs(0)
						clearCancel()
						activeMu.Lock()
						delete(activeResps, rid)
						activeMu.Unlock()
					}()
					handler(int64(oid), body, r)
				}(reqId, opId, payload, resp)
			}
		}(conn)
	}
}

// --- Public HTTP + RFC 6455 binary WebSocket gateway (Browser <-> Go) ---

func maxPublicFrameBytes() int64 {
	if s := os.Getenv("OCTO_MAX_PUBLIC_FRAME_BYTES"); s != "" {
		if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
			return n
		}
	}
	return 4 * 1024 * 1024
}

func extractBearer(authHeader string) string {
	if strings.HasPrefix(authHeader, "Bearer ") {
		return strings.TrimSpace(strings.TrimPrefix(authHeader, "Bearer "))
	}
	return ""
}

func newTraceId() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return hex.EncodeToString(b[:])
}

func extractHttpCtx(r *http.Request) HttpContextRaw {
	bearer := extractBearer(r.Header.Get("Authorization"))
	if bearer == "" {
		bearer = r.URL.Query().Get("token")
	}
	cookieVal := ""
	if c, err := r.Cookie("octo_session"); err == nil {
		cookieVal = c.Value
	}
	traceId := strings.TrimSpace(r.Header.Get("X-Octo-Trace-Id"))
	if traceId == "" {
		traceId = strings.TrimSpace(r.URL.Query().Get("trace"))
	}
	if traceId == "" {
		traceId = newTraceId()
	}
	clientId := strings.TrimSpace(r.Header.Get("X-Octo-Client-Id"))
	if clientId == "" {
		clientId = strings.TrimSpace(r.URL.Query().Get("clientId"))
	}
	return HttpContextRaw{
		Method:        r.Method,
		Path:          r.URL.Path,
		AuthBearer:    bearer,
		SessionCookie: cookieVal,
		UserAgent:     r.UserAgent(),
		RemoteAddr:    r.RemoteAddr,
		TraceId:       traceId,
		ClientId:      clientId,
	}
}

func isAllowedCorsOrigin(origin string) (string, bool) {
	raw := strings.TrimSpace(os.Getenv("OCTO_CORS_ORIGINS"))
	if raw == "" || origin == "" {
		return "", false
	}
	for _, item := range strings.Split(raw, ",") {
		cand := strings.TrimSpace(item)
		if cand == "*" || cand == origin {
			return origin, true
		}
	}
	return "", false
}

func applyCorsHeaders(w http.ResponseWriter, r *http.Request) {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if allow, ok := isAllowedCorsOrigin(origin); ok {
		w.Header().Set("Access-Control-Allow-Origin", allow)
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Octo-Schema-Hash, X-Octo-Trace-Id, X-Octo-Client-Id")
		w.Header().Set("Access-Control-Expose-Headers", "X-Octo-Trace-Id")
		w.Header().Set("Access-Control-Allow-Credentials", "true")
		w.Header().Set("Vary", "Origin")
	}
}

func checkCsrfOrigin(r *http.Request, ctx HttpContextRaw) bool {
	if ctx.SessionCookie == "" || ctx.AuthBearer != "" {
		return true
	}
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		return true
	}
	if origin == "http://"+r.Host || origin == "https://"+r.Host {
		return true
	}
	_, allowed := isAllowedCorsOrigin(origin)
	return allowed
}

func readWsMessage(br *bufio.Reader, maxBytes int64) (byte, []byte, error) {
	b0, err := br.ReadByte()
	if err != nil {
		return 0, nil, err
	}
	b1, err := br.ReadByte()
	if err != nil {
		return 0, nil, err
	}
	opcode := b0 & 0x0f
	masked := (b1 & 0x80) != 0
	length := uint64(b1 & 0x7f)
	if length == 126 {
		var ext [2]byte
		if _, err := io.ReadFull(br, ext[:]); err != nil {
			return 0, nil, err
		}
		length = uint64(binary.BigEndian.Uint16(ext[:]))
	} else if length == 127 {
		var ext [8]byte
		if _, err := io.ReadFull(br, ext[:]); err != nil {
			return 0, nil, err
		}
		length = binary.BigEndian.Uint64(ext[:])
	}
	if int64(length) > maxBytes {
		return 0, nil, errors.New("websocket frame exceeds max public frame size")
	}
	var maskKey [4]byte
	if masked {
		if _, err := io.ReadFull(br, maskKey[:]); err != nil {
			return 0, nil, err
		}
	}
	payload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(br, payload); err != nil {
			return 0, nil, err
		}
		if masked {
			for i := range payload {
				payload[i] ^= maskKey[i%4]
			}
		}
	}
	return opcode, payload, nil
}

func writeWsBinary(w io.Writer, payload []byte) error {
	var hdr [10]byte
	hdr[0] = 0x82 // FIN + binary frame
	n := len(payload)
	hLen := 2
	if n < 126 {
		hdr[1] = byte(n)
	} else if n <= 65535 {
		hdr[1] = 126
		binary.BigEndian.PutUint16(hdr[2:4], uint16(n))
		hLen = 4
	} else {
		hdr[1] = 127
		binary.BigEndian.PutUint64(hdr[2:10], uint64(n))
		hLen = 10
	}
	if err := writeFull(w, hdr[:hLen]); err != nil {
		return err
	}
	if n > 0 {
		return writeFull(w, payload)
	}
	return nil
}

func ServePublicHttpImpl(handler func(int64, []byte, *Responder)) {
	httpAddr := os.Getenv("OCTO_HTTP_ADDR")
	if httpAddr == "" {
		httpAddr = "127.0.0.1:8080"
	}
	staticDir := os.Getenv("OCTO_STATIC_DIR")
	expectedHash := os.Getenv("OCTO_SCHEMA_HASH")
	maxBytes := maxPublicFrameBytes()

	pushHubActive.Store(true)
	stopRelay := startPushRelayListener()
	stopBroker := startPushBrokerSubscriber()

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"status":"ok","gateway":"go"}`))
	})

	// Server-Sent Events (SSE) push stream: GET /_octo/events?clientId=...&schema=...
	mux.HandleFunc("/_octo/events", func(w http.ResponseWriter, r *http.Request) {
		applyCorsHeaders(w, r)
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if r.Method != http.MethodGet {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ctx := extractHttpCtx(r)
		w.Header().Set("X-Octo-Trace-Id", ctx.TraceId)
		if !checkCsrfOrigin(r, ctx) {
			http.Error(w, "forbidden cross-origin cookie request (CSRF)", http.StatusForbidden)
			return
		}
		if expectedHash != "" {
			got := r.Header.Get("X-Octo-Schema-Hash")
			if got == "" {
				got = r.URL.Query().Get("schema")
			}
			if got != expectedHash {
				http.Error(w, "schema hash mismatch", http.StatusConflict)
				return
			}
		}
		flusher, ok := w.(http.Flusher)
		if !ok {
			http.Error(w, "streaming unsupported", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("Connection", "keep-alive")
		w.Header().Set("X-Accel-Buffering", "no")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, ": ready\n\n")
		flusher.Flush()

		var sseMu sync.Mutex
		closed := false
		sinkId := registerPushSink(ctx.ClientId, func(frameKind uint8, routeKey string, payload []byte) error {
			sseMu.Lock()
			defer sseMu.Unlock()
			if closed {
				return errors.New("sse closed")
			}
			tag := "p"
			if frameKind == 1 {
				tag = "c"
			}
			b64 := base64.StdEncoding.EncodeToString(payload)
			if _, werr := fmt.Fprintf(w, "event: octo\ndata: %s:%s:%s\n\n", tag, routeKey, b64); werr != nil {
				closed = true
				return werr
			}
			flusher.Flush()
			return nil
		})
		defer func() {
			sseMu.Lock()
			closed = true
			sseMu.Unlock()
			unregisterPushSink(sinkId)
		}()

		ticker := time.NewTicker(25 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-r.Context().Done():
				return
			case <-ticker.C:
				sseMu.Lock()
				if !closed {
					_, _ = io.WriteString(w, ": ping\n\n")
					flusher.Flush()
				}
				sseMu.Unlock()
			}
		}
	})

	mux.HandleFunc("/_octo/ws", func(w http.ResponseWriter, r *http.Request) {
		ctx := extractHttpCtx(r)
		if !checkCsrfOrigin(r, ctx) {
			http.Error(w, "forbidden cross-origin cookie request (CSRF)", http.StatusForbidden)
			return
		}
		if expectedHash != "" {
			got := r.URL.Query().Get("schema")
			if got != expectedHash {
				http.Error(w, "schema hash mismatch", http.StatusConflict)
				return
			}
		}
		key := r.Header.Get("Sec-WebSocket-Key")
		if key == "" {
			http.Error(w, "missing Sec-WebSocket-Key", http.StatusBadRequest)
			return
		}
		hj, ok := w.(http.Hijacker)
		if !ok {
			http.Error(w, "websocket hijack unsupported", http.StatusInternalServerError)
			return
		}
		conn, rw, err := hj.Hijack()
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()

		sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
		accept := base64.StdEncoding.EncodeToString(sum[:])
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n")
		_ = rw.Flush()

		var writeMu sync.Mutex
		sinkId := registerPushSink(ctx.ClientId, func(frameKind uint8, routeKey string, payload []byte) error {
			var frame []byte
			if frameKind == 0 {
				pid, _ := strconv.ParseUint(routeKey, 10, 16)
				frame = make([]byte, 12+len(payload))
				binary.LittleEndian.PutUint32(frame[0:4], uint32(len(payload)))
				binary.LittleEndian.PutUint32(frame[4:8], 0)
				binary.LittleEndian.PutUint16(frame[8:10], uint16(pid))
				frame[10] = 7 // PUSH_ACTION
				frame[11] = 0
				copy(frame[12:], payload)
			} else {
				rk := []byte(routeKey)
				bodyLen := 2 + len(rk) + len(payload)
				frame = make([]byte, 12+bodyLen)
				binary.LittleEndian.PutUint32(frame[0:4], uint32(bodyLen))
				binary.LittleEndian.PutUint32(frame[4:8], 0)
				binary.LittleEndian.PutUint16(frame[8:10], 0)
				frame[10] = 8 // PUSH_CHANNEL
				frame[11] = 0
				binary.LittleEndian.PutUint16(frame[12:14], uint16(len(rk)))
				copy(frame[14:14+len(rk)], rk)
				copy(frame[14+len(rk):], payload)
			}
			writeMu.Lock()
			werr := writeWsBinary(conn, frame)
			writeMu.Unlock()
			return werr
		})
		defer unregisterPushSink(sinkId)

		for {
			opcode, msg, rerr := readWsMessage(rw.Reader, maxBytes)
			if rerr != nil || opcode == 0x08 {
				return
			}
			if opcode != 0x02 || len(msg) < 12 {
				continue
			}
			pLen := binary.LittleEndian.Uint32(msg[0:4])
			reqId := binary.LittleEndian.Uint32(msg[4:8])
			opId := binary.LittleEndian.Uint16(msg[8:10])
			if int(12+pLen) > len(msg) {
				continue
			}
			body := msg[12 : 12+pLen]
			go func(rid uint32, oid uint16, payload []byte) {
				clearCtx := setCurrentHttpCtx(ctx)
				defer clearCtx()
				sendOut := func(fl uint8, st uint8, out []byte) {
					frame := make([]byte, 12+len(out))
					binary.LittleEndian.PutUint32(frame[0:4], uint32(len(out)))
					binary.LittleEndian.PutUint32(frame[4:8], rid)
					binary.LittleEndian.PutUint16(frame[8:10], oid)
					frame[10] = fl
					frame[11] = st
					copy(frame[12:], out)
					writeMu.Lock()
					_ = writeWsBinary(conn, frame)
					writeMu.Unlock()
				}
				resp := newResponder(sendOut)
				defer func() {
					if rec := recover(); rec != nil {
						resp.send(0, 1, []byte(fmt.Sprintf("decode error: %v", rec)))
					}
				}()
				handler(int64(oid), payload, resp)
			}(reqId, opId, body)
		}
	})

	mux.HandleFunc("/_octo/", func(w http.ResponseWriter, r *http.Request) {
		applyCorsHeaders(w, r)
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ctx := extractHttpCtx(r)
		w.Header().Set("X-Octo-Trace-Id", ctx.TraceId)
		if !checkCsrfOrigin(r, ctx) {
			http.Error(w, "forbidden cross-origin cookie request (CSRF)", http.StatusForbidden)
			return
		}
		if expectedHash != "" {
			got := r.Header.Get("X-Octo-Schema-Hash")
			if got != expectedHash {
				http.Error(w, fmt.Sprintf("schema hash mismatch: got %s expected %s", got, expectedHash), http.StatusConflict)
				return
			}
		}
		opStr := strings.TrimPrefix(r.URL.Path, "/_octo/")
		opId, err := strconv.ParseInt(opStr, 10, 64)
		if err != nil || opId <= 0 {
			http.Error(w, "invalid public endpoint opId", http.StatusBadRequest)
			return
		}
		limited := http.MaxBytesReader(w, r.Body, maxBytes)
		body, err := io.ReadAll(limited)
		if err != nil {
			http.Error(w, "payload exceeds OCTO_MAX_PUBLIC_FRAME_BYTES", http.StatusRequestEntityTooLarge)
			return
		}

		clearCtx := setCurrentHttpCtx(ctx)
		defer clearCtx()

		type resMsg struct {
			status uint8
			data   []byte
		}
		doneCh := make(chan resMsg, 1)
		resp := newResponder(func(fl uint8, st uint8, out []byte) {
			if fl == 1 {
				return
			}
			select {
			case doneCh <- resMsg{status: st, data: out}:
			default:
			}
		})
		clearCancel := setCurrentCancelFlag(resp.cancelled)
		defer clearCancel()

		go func() {
			<-r.Context().Done()
			resp.cancel()
		}()

		func() {
			defer func() {
				if rec := recover(); rec != nil {
					resp.send(0, 1, []byte(fmt.Sprintf("invalid binary payload: %v", rec)))
				}
			}()
			handler(opId, body, resp)
		}()

		res := <-doneCh
		if res.status != 0 {
			http.Error(w, string(res.data), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(res.data)
	})

	if staticDir != "" {
		fsHandler := http.FileServer(http.Dir(staticDir))
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/" {
				idx := filepath.Join(staticDir, "index.html")
				if _, err := os.Stat(idx); err == nil {
					http.ServeFile(w, r, idx)
					return
				}
			}
			fsHandler.ServeHTTP(w, r)
		})
	}

	srv := &http.Server{Addr: httpAddr, Handler: mux}
	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		stopBroker()
		stopRelay()
		_ = srv.Close()
		runShutdownHooks()
		os.Exit(0)
	}()

	fmt.Fprintf(os.Stderr, "[go] public HTTP/WS gateway listening on http://%s\n", httpAddr)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		panic(fmt.Sprintf("public http listen %s: %v", httpAddr, err))
	}
}
