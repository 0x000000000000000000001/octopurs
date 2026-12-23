package host

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"sync"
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

func waitForSocket(sockPath string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(sockPath); err == nil {
			return nil
		}
		time.Sleep(15 * time.Millisecond)
	}
	return fmt.Errorf("timed out waiting for socket %s", sockPath)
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
	for _, kv := range sharedEnv {
		baseEnv = append(baseEnv, kv.Key+"="+kv.Value)
	}

	var logMu sync.Mutex
	var procs []*exec.Cmd
	var procMu sync.Mutex
	var streamWg sync.WaitGroup

	stopAll := func() {
		procMu.Lock()
		list := append([]*exec.Cmd(nil), procs...)
		procMu.Unlock()
		for _, p := range list {
			if p != nil && p.Process != nil {
				_ = p.Process.Signal(syscall.SIGTERM)
			}
		}
		time.Sleep(80 * time.Millisecond)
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

	var orchSpec *WorkerSpec
	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			copyW := w
			orchSpec = &copyW
			continue
		}

		cmd := exec.Command(w.Command, w.Args...)
		env := append([]string(nil), baseEnv...)
		env = append(env, "OMNI_SELF="+w.Target)
		if w.ListenSock != "" {
			env = append(env, "OMNI_LISTEN=unix://"+w.ListenSock)
		}
		if w.MaxRequests > 0 {
			env = append(env, "OMNI_MAX_REQUESTS="+strconv.FormatInt(w.MaxRequests, 10))
		}
		cmd.Env = env

		stdoutPipe, err := cmd.StdoutPipe()
		if err != nil {
			fmt.Fprintf(os.Stderr, "[omnipurs] stdout pipe for %s: %v\n", w.Target, err)
			stopAll()
			return 1
		}
		stderrPipe, err := cmd.StderrPipe()
		if err != nil {
			fmt.Fprintf(os.Stderr, "[omnipurs] stderr pipe for %s: %v\n", w.Target, err)
			stopAll()
			return 1
		}

		if err := cmd.Start(); err != nil {
			fmt.Fprintf(os.Stderr, "[omnipurs] failed to start worker %s (%s): %v\n", w.Target, w.Command, err)
			stopAll()
			return 1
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

		if w.ListenSock != "" {
			if err := waitForSocket(w.ListenSock, 10*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[omnipurs] worker %s failed readiness: %v\n", w.Target, err)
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
