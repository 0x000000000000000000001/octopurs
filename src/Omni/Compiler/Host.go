package host

import (
	"bufio"
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type ExecResult struct {
	Code   int64
	Stdout string
	Stderr string
}

type ParCmd struct {
	Name    string
	Cmd     string
	Args    []string
	WorkDir string
}

type ParResult struct {
	Name   string
	Code   int64
	Stdout string
	Stderr string
}

type EnvPair struct {
	Key   string
	Value string
}

type WorkerSpec struct {
	Target         string
	Command        string
	Args           []string
	IsOrchestrator bool
	ListenSock     string
	PoolSize       int64
	MaxRequests    int64
}

type PingResult struct {
	Ok      bool
	Message string
}

type runManifestWorker struct {
	Target string `json:"target"`
	Uri    string `json:"uri"`
}

type runManifest struct {
	SchemaHash string              `json:"schemaHash"`
	Workers    []runManifestWorker `json:"workers"`
}

type buildManifest struct {
	SchemaHash  string       `json:"schemaHash"`
	Trace       bool         `json:"trace"`
	HealthzAddr string       `json:"healthzAddr"`
	HttpAddr    string       `json:"httpAddr"`
	Workers     []WorkerSpec `json:"workers"`
}

func CliArgs() []string {
	if len(os.Args) <= 1 {
		return []string{}
	}
	return os.Args[1:]
}

func GetEnv(key string) string {
	return os.Getenv(key)
}

func Cwd() string {
	d, err := os.Getwd()
	if err != nil {
		return "."
	}
	return d
}

func RealPath(p string) string {
	abs, err := filepath.Abs(p)
	if err != nil {
		return p
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return abs
	}
	return resolved
}

func RemoveAll(p string) {
	_ = os.RemoveAll(p)
}

func WriteFileUtf8(path string, content string) {
	dir := filepath.Dir(path)
	if dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		panic(fmt.Sprintf("write %s: %v", path, err))
	}
}

func WriteFileIfChanged(path string, content string) bool {
	if existing, err := os.ReadFile(path); err == nil && string(existing) == content {
		return false
	}
	WriteFileUtf8(path, content)
	return true
}

func ReadFileUtf8(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return string(b)
}

func FileExists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

func LookPath(name string) string {
	p, err := exec.LookPath(name)
	if err != nil {
		return ""
	}
	return p
}

// DiscoverSpagoGlobs inspects spago.yaml and .spago/p in projectDir to discover
// PureScript source globs for user-installed Spago dependencies and local extraPackages.
func DiscoverSpagoGlobs(projectDir string) []string {
	var globs []string
	seen := map[string]bool{}
	addGlob := func(g string) {
		if !seen[g] {
			seen[g] = true
			globs = append(globs, g)
		}
	}

	spagoP := filepath.Join(projectDir, ".spago", "p")
	if entries, err := os.ReadDir(spagoP); err == nil {
		for _, e := range entries {
			if !e.IsDir() {
				continue
			}
			srcDir := filepath.Join(spagoP, e.Name(), "src")
			if st, err := os.Stat(srcDir); err == nil && st.IsDir() {
				addGlob(filepath.Join(srcDir, "**", "*.purs"))
			}
		}
	}

	spagoYamlPath := filepath.Join(projectDir, "spago.yaml")
	if raw, err := os.ReadFile(spagoYamlPath); err == nil {
		pathRe := regexp.MustCompile(`(?m)^\s*path:\s*['"]?([^'"\n#]+)['"]?`)
		for _, m := range pathRe.FindAllStringSubmatch(string(raw), -1) {
			rel := strings.TrimSpace(m[1])
			if rel == "" {
				continue
			}
			pkgDir := rel
			if !filepath.IsAbs(pkgDir) {
				pkgDir = filepath.Join(projectDir, rel)
			}
			srcDir := filepath.Join(pkgDir, "src")
			if st, err := os.Stat(srcDir); err == nil && st.IsDir() {
				addGlob(filepath.Join(srcDir, "**", "*.purs"))
			}
		}
	}
	return globs
}

func RunCommand(cmd string, args []string, workDir string) ExecResult {
	c := exec.Command(cmd, args...)
	if workDir != "" {
		c.Dir = workDir
	}
	var stdout, stderr bytes.Buffer
	c.Stdout = &stdout
	c.Stderr = &stderr
	err := c.Run()
	code := int64(0)
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			code = int64(ee.ExitCode())
		} else {
			code = 1
			stderr.WriteString(err.Error())
		}
	}
	return ExecResult{
		Code:   code,
		Stdout: stdout.String(),
		Stderr: stderr.String(),
	}
}

func RunCommandsParallel(cmds []ParCmd) []ParResult {
	results := make([]ParResult, len(cmds))
	var wg sync.WaitGroup
	for i, item := range cmds {
		wg.Add(1)
		go func(idx int, pc ParCmd) {
			defer wg.Done()
			res := RunCommand(pc.Cmd, pc.Args, pc.WorkDir)
			results[idx] = ParResult{
				Name:   pc.Name,
				Code:   res.Code,
				Stdout: res.Stdout,
				Stderr: res.Stderr,
			}
		}(i, item)
	}
	wg.Wait()
	return results
}

func dialOmniUri(uri string, timeout time.Duration) (net.Conn, error) {
	network := "unix"
	addr := uri
	if strings.HasPrefix(uri, "tcp://") {
		network = "tcp"
		addr = strings.TrimPrefix(uri, "tcp://")
	} else if strings.HasPrefix(uri, "unix://") {
		network = "unix"
		addr = strings.TrimPrefix(uri, "unix://")
	}
	return net.DialTimeout(network, addr, timeout)
}

func writeFullConn(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		data = data[n:]
	}
	return nil
}

func writeOmniFrame(w io.Writer, reqId uint32, opId uint16, flags uint8, status uint8, payload []byte) error {
	var hdr [12]byte
	binary.LittleEndian.PutUint32(hdr[0:4], uint32(len(payload)))
	binary.LittleEndian.PutUint32(hdr[4:8], reqId)
	binary.LittleEndian.PutUint16(hdr[8:10], opId)
	hdr[10] = flags
	hdr[11] = status
	if err := writeFullConn(w, hdr[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		return writeFullConn(w, payload)
	}
	return nil
}

func readOmniFrame(r io.Reader) (reqId uint32, opId uint16, flags uint8, status uint8, payload []byte, err error) {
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

func doClientHandshake(conn net.Conn, schemaHash string) error {
	hs := make([]byte, 7+len(schemaHash))
	copy(hs[0:4], "OMNI")
	hs[4] = 1
	binary.LittleEndian.PutUint16(hs[5:7], uint16(len(schemaHash)))
	copy(hs[7:], schemaHash)
	if err := writeFullConn(conn, hs); err != nil {
		return err
	}
	var st [1]byte
	if _, err := io.ReadFull(conn, st[:]); err != nil {
		return err
	}
	if st[0] != 0 {
		var lbuf [2]byte
		if _, err := io.ReadFull(conn, lbuf[:]); err != nil {
			return errors.New("handshake rejected")
		}
		mLen := binary.LittleEndian.Uint16(lbuf[:])
		msg := make([]byte, mLen)
		_, _ = io.ReadFull(conn, msg)
		return fmt.Errorf("handshake rejected: %s", string(msg))
	}
	return nil
}

func doServerHandshake(conn net.Conn, expectedHash string) error {
	var hdr [7]byte
	if _, err := io.ReadFull(conn, hdr[:]); err != nil {
		return err
	}
	hLen := binary.LittleEndian.Uint16(hdr[5:7])
	hashBytes := make([]byte, hLen)
	if hLen > 0 {
		if _, err := io.ReadFull(conn, hashBytes); err != nil {
			return err
		}
	}
	if string(hdr[0:4]) != "OMNI" || hdr[4] != 1 {
		msg := "invalid protocol magic or version"
		resp := make([]byte, 3+len(msg))
		resp[0] = 1
		binary.LittleEndian.PutUint16(resp[1:3], uint16(len(msg)))
		copy(resp[3:], msg)
		_ = writeFullConn(conn, resp)
		return errors.New(msg)
	}
	if expectedHash != "" && string(hashBytes) != expectedHash {
		msg := fmt.Sprintf("schema hash mismatch: got %s expected %s", string(hashBytes), expectedHash)
		resp := make([]byte, 3+len(msg))
		resp[0] = 1
		binary.LittleEndian.PutUint16(resp[1:3], uint16(len(msg)))
		copy(resp[3:], msg)
		_ = writeFullConn(conn, resp)
		return errors.New(msg)
	}
	return writeFullConn(conn, []byte{0})
}

func probePingOnce(uri string, schemaHash string, timeout time.Duration) (string, error) {
	conn, err := dialOmniUri(uri, timeout)
	if err != nil {
		return "", err
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(timeout))

	if err := doClientHandshake(conn, schemaHash); err != nil {
		return "", err
	}
	if err := writeOmniFrame(conn, 1, 0, 0, 0, nil); err != nil {
		return "", err
	}
	_, _, _, status, payload, err := readOmniFrame(conn)
	if err != nil {
		return "", err
	}
	if status != 0 {
		return "", fmt.Errorf("ping error: %s", string(payload))
	}
	return string(payload), nil
}

func PingEndpoint(uri string, schemaHash string) PingResult {
	body, err := probePingOnce(uri, schemaHash, 3*time.Second)
	if err != nil {
		return PingResult{Ok: false, Message: err.Error()}
	}
	return PingResult{Ok: true, Message: body}
}

func CheckManifestHealth(runDir string) PingResult {
	if runDir == "" {
		runDir = os.Getenv("OMNI_RUN_DIR")
		if runDir == "" {
			runDir = "/tmp/omnipurs"
		}
	}
	mPath := filepath.Join(runDir, "manifest.json")
	raw, err := os.ReadFile(mPath)
	if err != nil {
		return PingResult{Ok: false, Message: fmt.Sprintf("cannot read %s: %v", mPath, err)}
	}
	var m runManifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return PingResult{Ok: false, Message: fmt.Sprintf("invalid manifest %s: %v", mPath, err)}
	}
	var okTargets []string
	for _, w := range m.Workers {
		body, err := probePingOnce(w.Uri, m.SchemaHash, 2*time.Second)
		if err != nil || body != "pong" {
			return PingResult{Ok: false, Message: fmt.Sprintf("worker %s (%s) unhealthy: %v", w.Target, w.Uri, err)}
		}
		okTargets = append(okTargets, w.Target)
	}
	return PingResult{Ok: true, Message: fmt.Sprintf("all %d workers healthy (%s)", len(okTargets), strings.Join(okTargets, ", "))}
}

// --- Multi-worker UDS pool proxy (used for PHP poolSize > 1) ---

type poolBackendSlot struct {
	mu   sync.Mutex
	uri  string
	conn net.Conn
}

type poolProxy struct {
	ln         net.Listener
	sockPath   string
	schemaHash string
	slots      []*poolBackendSlot
	rr         uint64
}

func startPoolProxy(frontSockPath string, backendUris []string, schemaHash string) (*poolProxy, error) {
	_ = os.Remove(frontSockPath)
	ln, err := net.Listen("unix", frontSockPath)
	if err != nil {
		return nil, err
	}
	slots := make([]*poolBackendSlot, len(backendUris))
	for i, u := range backendUris {
		slots[i] = &poolBackendSlot{uri: u}
	}
	pp := &poolProxy{
		ln:         ln,
		sockPath:   frontSockPath,
		schemaHash: schemaHash,
		slots:      slots,
	}
	go pp.acceptLoop()
	return pp, nil
}

func (pp *poolProxy) Close() {
	_ = pp.ln.Close()
	for _, s := range pp.slots {
		s.mu.Lock()
		if s.conn != nil {
			_ = s.conn.Close()
			s.conn = nil
		}
		s.mu.Unlock()
	}
	_ = os.Remove(pp.sockPath)
}

func (pp *poolProxy) forwardOne(opId uint16, flags uint8, payload []byte) (uint8, []byte) {
	n := uint64(len(pp.slots))
	startIdx := atomic.AddUint64(&pp.rr, 1) - 1
	var lastErr error
	deadline := time.Now().Add(3 * time.Second)
	for attempt := uint64(0); time.Now().Before(deadline); attempt++ {
		slot := pp.slots[(startIdx+attempt)%n]
		slot.mu.Lock()
		if slot.conn == nil {
			c, err := dialOmniUri(slot.uri, 2*time.Second)
			if err != nil {
				slot.mu.Unlock()
				lastErr = err
				time.Sleep(25 * time.Millisecond)
				continue
			}
			if err := doClientHandshake(c, pp.schemaHash); err != nil {
				_ = c.Close()
				slot.mu.Unlock()
				lastErr = err
				time.Sleep(25 * time.Millisecond)
				continue
			}
			slot.conn = c
		}
		err := writeOmniFrame(slot.conn, 1, opId, flags, 0, payload)
		if err != nil {
			_ = slot.conn.Close()
			slot.conn = nil
			slot.mu.Unlock()
			lastErr = err
			time.Sleep(25 * time.Millisecond)
			continue
		}
		_, _, _, st, body, rerr := readOmniFrame(slot.conn)
		if rerr != nil {
			_ = slot.conn.Close()
			slot.conn = nil
			slot.mu.Unlock()
			lastErr = rerr
			time.Sleep(25 * time.Millisecond)
			continue
		}
		slot.mu.Unlock()
		return st, body
	}
	if lastErr == nil {
		lastErr = errors.New("no healthy pool worker available")
	}
	return 1, []byte("omnipurs pool error: " + lastErr.Error())
}

func (pp *poolProxy) acceptLoop() {
	for {
		c, err := pp.ln.Accept()
		if err != nil {
			return
		}
		go func(conn net.Conn) {
			defer func() { _ = conn.Close() }()
			if err := doServerHandshake(conn, pp.schemaHash); err != nil {
				return
			}
			var writeMu sync.Mutex
			for {
				reqId, opId, flags, _, payload, rerr := readOmniFrame(conn)
				if rerr != nil {
					return
				}
				go func(rid uint32, oid uint16, fl uint8, body []byte) {
					st, out := pp.forwardOne(oid, fl, body)
					writeMu.Lock()
					_ = writeOmniFrame(conn, rid, oid, 0, st, out)
					writeMu.Unlock()
				}(reqId, opId, flags, payload)
			}
		}(c)
	}
}

func streamPrefixed(r io.Reader, out io.Writer, prefix string, mu *sync.Mutex) {
	sc := bufio.NewScanner(r)
	buf := make([]byte, 0, 64*1024)
	sc.Buffer(buf, 4*1024*1024)
	for sc.Scan() {
		line := sc.Text()
		mu.Lock()
		if prefix != "" && !(len(line) >= 5 && line[:5] == "[ipc]") {
			fmt.Fprintf(out, "[%s] %s\n", prefix, line)
		} else {
			fmt.Fprintln(out, line)
		}
		mu.Unlock()
	}
}

func waitForReady(uri string, schemaHash string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	var lastErr error
	for time.Now().Before(deadline) {
		body, err := probePingOnce(uri, schemaHash, 500*time.Millisecond)
		if err == nil && body == "pong" {
			return nil
		}
		lastErr = err
		time.Sleep(20 * time.Millisecond)
	}
	if lastErr != nil {
		return fmt.Errorf("timed out waiting for %s (%v)", uri, lastErr)
	}
	return fmt.Errorf("timed out waiting for %s", uri)
}

type managedWorker struct {
	target string
	mu     sync.Mutex
	cmd    *exec.Cmd
}

func (mw *managedWorker) setCmd(c *exec.Cmd) {
	mw.mu.Lock()
	mw.cmd = c
	mw.mu.Unlock()
}

func (mw *managedWorker) stopGraceful(waitDur time.Duration) {
	mw.mu.Lock()
	c := mw.cmd
	mw.mu.Unlock()
	if c == nil || c.Process == nil {
		return
	}
	_ = c.Process.Signal(syscall.SIGTERM)
	done := make(chan struct{})
	go func() {
		// Wait briefly for process exit; Wait() may already be owned by monitor goroutine,
		// so poll Signal(0) instead of double-Wait.
		deadline := time.Now().Add(waitDur)
		for time.Now().Before(deadline) {
			if err := c.Process.Signal(syscall.Signal(0)); err != nil {
				close(done)
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		close(done)
	}()
	<-done
	if c.Process.Signal(syscall.Signal(0)) == nil {
		_ = c.Process.Kill()
	}
}

func Supervise(sockDir string, healthzAddr string, sharedEnv []EnvPair, workers []WorkerSpec) int64 {
	if sockDir == "" {
		sockDir = os.Getenv("OMNI_RUN_DIR")
		if sockDir == "" {
			sockDir = "/tmp/omnipurs"
		}
	}
	if err := os.MkdirAll(sockDir, 0o700); err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] failed to create run dir %s: %v\n", sockDir, err)
		return 1
	}

	manifestPath := filepath.Join(sockDir, "manifest.json")
	defer func() {
		_ = os.Remove(manifestPath)
	}()

	baseEnv := os.Environ()
	schemaHash := ""
	for _, kv := range sharedEnv {
		baseEnv = append(baseEnv, kv.Key+"="+kv.Value)
		if kv.Key == "OMNI_SCHEMA_HASH" {
			schemaHash = kv.Value
		}
	}

	var logMu sync.Mutex
	var managed []*managedWorker
	var managedMu sync.Mutex
	var proxies []*poolProxy
	var streamWg sync.WaitGroup
	var shuttingDown atomic.Bool
	var crashLoopFailed atomic.Bool
	crashStopCh := make(chan struct{}, 1)

	var healthzSrv *http.Server
	var orchMu sync.Mutex
	var orchProc *exec.Cmd

	// Reverse-topological shutdown: stop orchestrator/gateway FIRST, then downstream workers!
	stopAll := func() {
		if shuttingDown.Swap(true) {
			return
		}
		if healthzSrv != nil {
			ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
			_ = healthzSrv.Shutdown(ctx)
			cancel()
		}
		orchMu.Lock()
		oc := orchProc
		orchMu.Unlock()
		if oc != nil && oc.Process != nil {
			_ = oc.Process.Signal(syscall.SIGTERM)
			deadline := time.Now().Add(500 * time.Millisecond)
			for time.Now().Before(deadline) {
				if err := oc.Process.Signal(syscall.Signal(0)); err != nil {
					break
				}
				time.Sleep(15 * time.Millisecond)
			}
			if oc.Process.Signal(syscall.Signal(0)) == nil {
				_ = oc.Process.Kill()
			}
		}
		for _, p := range proxies {
			p.Close()
		}
		managedMu.Lock()
		list := append([]*managedWorker(nil), managed...)
		managedMu.Unlock()
		for i := len(list) - 1; i >= 0; i-- {
			list[i].stopGraceful(300 * time.Millisecond)
		}
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		<-sigCh
		stopAll()
	}()

	spawnOne := func(targetLabel string, w WorkerSpec, listenUri string) (*exec.Cmd, error) {
		cmd := exec.Command(w.Command, w.Args...)
		env := append([]string(nil), baseEnv...)
		env = append(env, "OMNI_SELF="+w.Target)
		if listenUri != "" {
			env = append(env, "OMNI_LISTEN="+listenUri)
		}
		if w.MaxRequests > 0 {
			env = append(env, "OMNI_MAX_REQUESTS="+strconv.FormatInt(w.MaxRequests, 10))
		}
		cmd.Env = env

		stdoutPipe, err := cmd.StdoutPipe()
		if err != nil {
			return nil, err
		}
		stderrPipe, err := cmd.StderrPipe()
		if err != nil {
			return nil, err
		}
		if err := cmd.Start(); err != nil {
			return nil, err
		}

		streamWg.Add(2)
		go func(t string, r io.Reader) {
			defer streamWg.Done()
			streamPrefixed(r, os.Stdout, t, &logMu)
		}(targetLabel, stdoutPipe)
		go func(t string, r io.Reader) {
			defer streamWg.Done()
			streamPrefixed(r, os.Stderr, t, &logMu)
		}(targetLabel, stderrPipe)

		return cmd, nil
	}

	monitorLoop := func(mw *managedWorker, label string, spec WorkerSpec, listenUri string, initial *exec.Cmd) {
		cur := initial
		var crashTimes []time.Time
		backoff := 100 * time.Millisecond

		for {
			err := cur.Wait()
			if shuttingDown.Load() {
				return
			}
			if err == nil {
				// Clean exit (e.g. PHP OMNI_MAX_REQUESTS recycle): fast respawn
				backoff = 100 * time.Millisecond
				time.Sleep(25 * time.Millisecond)
			} else {
				now := time.Now()
				var recent []time.Time
				for _, t := range crashTimes {
					if now.Sub(t) < 30*time.Second {
						recent = append(recent, t)
					}
				}
				recent = append(recent, now)
				crashTimes = recent
				if len(crashTimes) >= 5 {
					fmt.Fprintf(os.Stderr, "[omnipurs] crash-loop detected on worker %s (%d crashes in 30s); marking unhealthy\n", label, len(crashTimes))
					crashLoopFailed.Store(true)
					select {
					case crashStopCh <- struct{}{}:
					default:
					}
					stopAll()
					return
				}
				fmt.Fprintf(os.Stderr, "[omnipurs] worker %s exited unexpectedly (%v); restarting in %v\n", label, err, backoff)
				time.Sleep(backoff)
				if backoff < 2*time.Second {
					backoff *= 2
				}
			}
			if shuttingDown.Load() {
				return
			}
			next, rerr := spawnOne(label, spec, listenUri)
			if rerr != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] respawn %s failed: %v\n", label, rerr)
				time.Sleep(backoff)
				continue
			}
			mw.setCmd(next)
			cur = next
		}
	}

	var manifestWorkers []runManifestWorker
	var orchSpec *WorkerSpec

	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			copyW := w
			orchSpec = &copyW
			continue
		}

		frontUri := w.ListenSock
		if frontUri != "" && !strings.HasPrefix(frontUri, "tcp://") && !strings.HasPrefix(frontUri, "unix://") {
			frontUri = "unix://" + frontUri
		}

		if w.PoolSize > 1 && strings.HasPrefix(frontUri, "unix://") {
			frontPath := strings.TrimPrefix(frontUri, "unix://")
			var backendUris []string
			for slot := int64(0); slot < w.PoolSize; slot++ {
				slotPath := fmt.Sprintf("%s-%d.sock", strings.TrimSuffix(frontPath, ".sock"), slot)
				slotUri := "unix://" + slotPath
				label := fmt.Sprintf("%s#%d", w.Target, slot)
				cmd, err := spawnOne(label, w, slotUri)
				if err != nil {
					fmt.Fprintf(os.Stderr, "[omnipurs] failed to start pool worker %s: %v\n", label, err)
					stopAll()
					return 1
				}
				mw := &managedWorker{target: label, cmd: cmd}
				managedMu.Lock()
				managed = append(managed, mw)
				managedMu.Unlock()
				go monitorLoop(mw, label, w, slotUri, cmd)

				if err := waitForReady(slotUri, schemaHash, 10*time.Second); err != nil {
					fmt.Fprintf(os.Stderr, "[omnipurs] pool worker %s failed active ping readiness: %v\n", label, err)
					stopAll()
					return 1
				}
				backendUris = append(backendUris, slotUri)
			}
			pp, err := startPoolProxy(frontPath, backendUris, schemaHash)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] failed to start pool proxy for %s: %v\n", w.Target, err)
				stopAll()
				return 1
			}
			proxies = append(proxies, pp)
			if err := waitForReady(frontUri, schemaHash, 5*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] pool proxy %s failed readiness: %v\n", w.Target, err)
				stopAll()
				return 1
			}
			manifestWorkers = append(manifestWorkers, runManifestWorker{Target: w.Target, Uri: frontUri})
			continue
		}

		cmd, err := spawnOne(w.Target, w, frontUri)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[omnipurs] failed to start worker %s (%s): %v\n", w.Target, w.Command, err)
			stopAll()
			return 1
		}
		mw := &managedWorker{target: w.Target, cmd: cmd}
		managedMu.Lock()
		managed = append(managed, mw)
		managedMu.Unlock()
		go monitorLoop(mw, w.Target, w, frontUri, cmd)

		if frontUri != "" {
			if err := waitForReady(frontUri, schemaHash, 10*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] worker %s failed active ping readiness: %v\n", w.Target, err)
				stopAll()
				return 1
			}
			manifestWorkers = append(manifestWorkers, runManifestWorker{Target: w.Target, Uri: frontUri})
		}
	}

	// Write live runtime manifest for global `omnipurs healthcheck`
	if mBytes, err := json.MarshalIndent(runManifest{SchemaHash: schemaHash, Workers: manifestWorkers}, "", "  "); err == nil {
		_ = os.WriteFile(manifestPath, mBytes, 0o644)
	}

	// Optional HTTP /healthz server for Traefik, Cloud Run, Fly.io, Render, Kubernetes
	effectiveHealthz := healthzAddr
	if effectiveHealthz == "" {
		effectiveHealthz = os.Getenv("OMNI_HEALTHZ_ADDR")
	}
	if effectiveHealthz != "" {
		mux := http.NewServeMux()
		mux.HandleFunc("/healthz", func(rw http.ResponseWriter, _ *http.Request) {
			if crashLoopFailed.Load() || shuttingDown.Load() {
				rw.Header().Set("Content-Type", "application/json")
				rw.WriteHeader(http.StatusServiceUnavailable)
				_, _ = rw.Write([]byte(`{"status":"unhealthy","reason":"shutting_down_or_crash_loop"}`))
				return
			}
			statusMap := map[string]string{}
			allOk := true
			for _, mw := range manifestWorkers {
				body, err := probePingOnce(mw.Uri, schemaHash, 1*time.Second)
				if err != nil || body != "pong" {
					allOk = false
					statusMap[mw.Target] = fmt.Sprintf("error: %v", err)
				} else {
					statusMap[mw.Target] = "ok"
				}
			}
			rw.Header().Set("Content-Type", "application/json")
			if allOk {
				rw.WriteHeader(http.StatusOK)
			} else {
				rw.WriteHeader(http.StatusServiceUnavailable)
			}
			respObj := map[string]any{
				"status":  map[bool]string{true: "ok", false: "unhealthy"}[allOk],
				"workers": statusMap,
			}
			_ = json.NewEncoder(rw).Encode(respObj)
		})
		healthzSrv = &http.Server{Addr: effectiveHealthz, Handler: mux}
		go func() {
			_ = healthzSrv.ListenAndServe()
		}()
	}

	if orchSpec == nil {
		fmt.Fprintln(os.Stderr, "[omnipurs] no orchestrator spec found")
		stopAll()
		return 1
	}

	orchCmd := exec.Command(orchSpec.Command, orchSpec.Args...)
	orchEnv := append([]string(nil), baseEnv...)
	orchEnv = append(orchEnv, "OMNI_SELF="+orchSpec.Target)
	if orchSpec.ListenSock != "" {
		if strings.HasPrefix(orchSpec.ListenSock, "tcp://") || strings.HasPrefix(orchSpec.ListenSock, "unix://") {
			orchEnv = append(orchEnv, "OMNI_LISTEN="+orchSpec.ListenSock)
		} else {
			orchEnv = append(orchEnv, "OMNI_LISTEN=unix://"+orchSpec.ListenSock)
		}
	}
	orchCmd.Env = orchEnv

	orchOut, _ := orchCmd.StdoutPipe()
	orchErr, _ := orchCmd.StderrPipe()
	if err := orchCmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] failed to start orchestrator %s: %v\n", orchSpec.Target, err)
		stopAll()
		return 1
	}
	orchMu.Lock()
	orchProc = orchCmd
	orchMu.Unlock()

	var orchWg sync.WaitGroup
	orchWg.Add(2)
	go func() {
		defer orchWg.Done()
		streamPrefixed(orchOut, os.Stdout, "", &logMu)
	}()
	go func() {
		defer orchWg.Done()
		streamPrefixed(orchErr, os.Stderr, "", &logMu)
	}()

	orchDone := make(chan error, 1)
	go func() {
		orchDone <- orchCmd.Wait()
	}()

	var orchErrRes error
	select {
	case orchErrRes = <-orchDone:
	case <-crashStopCh:
		if orchCmd.Process != nil {
			_ = orchCmd.Process.Signal(syscall.SIGTERM)
		}
		orchErrRes = <-orchDone
	}

	orchWg.Wait()
	stopAll()
	streamWg.Wait()

	if crashLoopFailed.Load() {
		return 1
	}
	if orchErrRes != nil {
		if ee, ok := orchErrRes.(*exec.ExitError); ok {
			return int64(ee.ExitCode())
		}
		return 1
	}
	return 0
}

// ServeBuiltManifest runs a pre-built Mode A `.omnipurs/build-manifest.json` directly in PID 1
// with zero compiler dependencies (intended for production Docker / Swarm / K8s runtime images).
func ServeBuiltManifest(projectDir string, runDirOverride string, healthzOverride string) int64 {
	mPath := filepath.Join(projectDir, ".omnipurs", "build-manifest.json")
	raw, err := os.ReadFile(mPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] cannot read %s (run 'omnipurs build' first): %v\n", mPath, err)
		return 1
	}
	var bm buildManifest
	if err := json.Unmarshal(raw, &bm); err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] invalid build manifest %s: %v\n", mPath, err)
		return 1
	}

	runDir := runDirOverride
	if runDir == "" {
		runDir = os.Getenv("OMNI_RUN_DIR")
	}
	if runDir == "" {
		runDir = "/tmp/omnipurs"
	}
	healthz := healthzOverride
	if healthz == "" {
		healthz = bm.HealthzAddr
	}

	traceVal := "0"
	if bm.Trace {
		traceVal = "1"
	}
	if envTrace := os.Getenv("OMNI_TRACE"); envTrace != "" {
		traceVal = envTrace
	}

	httpAddr := os.Getenv("OMNI_HTTP_ADDR")
	if httpAddr == "" {
		httpAddr = bm.HttpAddr
	}
	staticDir := os.Getenv("OMNI_STATIC_DIR")
	if staticDir == "" {
		staticDir = filepath.Join(projectDir, ".omnipurs", "public")
	}

	var envPairs []EnvPair
	envPairs = append(envPairs, EnvPair{Key: "OMNI_SCHEMA_HASH", Value: bm.SchemaHash})
	envPairs = append(envPairs, EnvPair{Key: "OMNI_TRACE", Value: traceVal})
	if httpAddr != "" {
		envPairs = append(envPairs, EnvPair{Key: "OMNI_HTTP_ADDR", Value: httpAddr})
	}
	envPairs = append(envPairs, EnvPair{Key: "OMNI_STATIC_DIR", Value: staticDir})

	resolvedWorkers := make([]WorkerSpec, len(bm.Workers))
	for i, w := range bm.Workers {
		rw := w
		if rw.ListenSock != "" && !strings.HasPrefix(rw.ListenSock, "tcp://") {
			rw.ListenSock = filepath.Join(runDir, rw.Target+".sock")
			envPairs = append(envPairs, EnvPair{
				Key:   "OMNI_ADDR_" + strings.ToUpper(rw.Target),
				Value: "unix://" + rw.ListenSock,
			})
		}
		resolvedWorkers[i] = rw
	}
	return Supervise(runDir, healthz, envPairs, resolvedWorkers)
}

func ExitCode(code int64) {
	os.Exit(int(code))
}
