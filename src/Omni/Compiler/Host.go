package host

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

type PingResult struct {
	Ok      bool
	Message string
}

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

func probePingOnce(uri string, schemaHash string, timeout time.Duration) (string, error) {
	conn, err := dialOmniUri(uri, timeout)
	if err != nil {
		return "", err
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(timeout))

	hs := make([]byte, 7+len(schemaHash))
	copy(hs[0:4], "OMNI")
	hs[4] = 1
	binary.LittleEndian.PutUint16(hs[5:7], uint16(len(schemaHash)))
	copy(hs[7:], schemaHash)
	if _, err := conn.Write(hs); err != nil {
		return "", err
	}
	var st [1]byte
	if _, err := io.ReadFull(conn, st[:]); err != nil {
		return "", err
	}
	if st[0] != 0 {
		var lbuf [2]byte
		if _, err := io.ReadFull(conn, lbuf[:]); err != nil {
			return "", fmt.Errorf("handshake rejected")
		}
		mLen := binary.LittleEndian.Uint16(lbuf[:])
		msg := make([]byte, mLen)
		_, _ = io.ReadFull(conn, msg)
		return "", fmt.Errorf("handshake rejected: %s", string(msg))
	}

	// Send reserved op_id = 0 ping frame
	var reqHdr [12]byte
	binary.LittleEndian.PutUint32(reqHdr[0:4], 0)
	binary.LittleEndian.PutUint32(reqHdr[4:8], 1)
	binary.LittleEndian.PutUint16(reqHdr[8:10], 0)
	reqHdr[10] = 0
	reqHdr[11] = 0
	if _, err := conn.Write(reqHdr[:]); err != nil {
		return "", err
	}

	var respHdr [12]byte
	if _, err := io.ReadFull(conn, respHdr[:]); err != nil {
		return "", err
	}
	pLen := binary.LittleEndian.Uint32(respHdr[0:4])
	status := respHdr[11]
	payload := make([]byte, pLen)
	if pLen > 0 {
		if _, err := io.ReadFull(conn, payload); err != nil {
			return "", err
		}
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

func Supervise(sockDir string, sharedEnv []EnvPair, workers []WorkerSpec) int64 {
	_ = os.RemoveAll(sockDir)
	if err := os.MkdirAll(sockDir, 0o700); err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] failed to create socket dir %s: %v\n", sockDir, err)
		return 1
	}
	defer func() {
		_ = os.RemoveAll(sockDir)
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
	var procs []*exec.Cmd
	var procMu sync.Mutex
	var streamWg sync.WaitGroup
	var shuttingDown atomic.Bool

	stopAll := func() {
		shuttingDown.Store(true)
		procMu.Lock()
		list := append([]*exec.Cmd(nil), procs...)
		procMu.Unlock()
		for _, p := range list {
			if p != nil && p.Process != nil {
				_ = p.Process.Signal(syscall.SIGTERM)
			}
		}
		time.Sleep(100 * time.Millisecond)
		for _, p := range list {
			if p != nil && p.Process != nil {
				_ = p.Process.Kill()
			}
		}
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		stopAll()
	}()

	startWorkerProc := func(w WorkerSpec) (*exec.Cmd, error) {
		cmd := exec.Command(w.Command, w.Args...)
		env := append([]string(nil), baseEnv...)
		env = append(env, "OMNI_SELF="+w.Target)
		if w.ListenSock != "" {
			if strings.HasPrefix(w.ListenSock, "tcp://") || strings.HasPrefix(w.ListenSock, "unix://") {
				env = append(env, "OMNI_LISTEN="+w.ListenSock)
			} else {
				env = append(env, "OMNI_LISTEN=unix://"+w.ListenSock)
			}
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

		procMu.Lock()
		procs = append(procs, cmd)
		procMu.Unlock()

		streamWg.Add(2)
		go func(t string, r io.Reader) {
			defer streamWg.Done()
			streamPrefixed(r, os.Stdout, t, &logMu)
		}(w.Target, stdoutPipe)
		go func(t string, r io.Reader) {
			defer streamWg.Done()
			streamPrefixed(r, os.Stderr, t, &logMu)
		}(w.Target, stderrPipe)

		return cmd, nil
	}

	var orchSpec *WorkerSpec
	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			copyW := w
			orchSpec = &copyW
			continue
		}

		cmd, err := startWorkerProc(w)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[omnipurs] failed to start worker %s (%s): %v\n", w.Target, w.Command, err)
			stopAll()
			return 1
		}

		// Auto-respawn worker if it recycles (e.g. PHP OMNI_MAX_REQUESTS) before shutdown
		go func(spec WorkerSpec, initial *exec.Cmd) {
			cur := initial
			for {
				_ = cur.Wait()
				if shuttingDown.Load() {
					return
				}
				time.Sleep(50 * time.Millisecond)
				if shuttingDown.Load() {
					return
				}
				next, rerr := startWorkerProc(spec)
				if rerr != nil {
					return
				}
				cur = next
			}
		}(w, cmd)

		if w.ListenSock != "" {
			uri := w.ListenSock
			if !strings.HasPrefix(uri, "tcp://") && !strings.HasPrefix(uri, "unix://") {
				uri = "unix://" + uri
			}
			if err := waitForReady(uri, schemaHash, 10*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] worker %s failed active ping readiness: %v\n", w.Target, err)
				stopAll()
				return 1
			}
		}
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
		orchEnv = append(orchEnv, "OMNI_LISTEN=unix://"+orchSpec.ListenSock)
	}
	orchCmd.Env = orchEnv

	orchOut, _ := orchCmd.StdoutPipe()
	orchErr, _ := orchCmd.StderrPipe()
	if err := orchCmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "[omnipurs] failed to start orchestrator %s: %v\n", orchSpec.Target, err)
		stopAll()
		return 1
	}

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

	err := orchCmd.Wait()
	orchWg.Wait()
	stopAll()
	streamWg.Wait()

	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			return int64(ee.ExitCode())
		}
		return 1
	}
	return 0
}

func ExitCode(code int64) {
	os.Exit(int(code))
}
