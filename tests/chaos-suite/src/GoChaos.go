package gochaos

import (
	"os"
	"strings"
	"syscall"
	"time"
)

func KillPidAfterMs(pid int64, delayMs int64) {
	if pid <= 1 {
		return
	}
	go func() {
		if delayMs > 0 {
			time.Sleep(time.Duration(delayMs) * time.Millisecond)
		}
		_ = syscall.Kill(int(pid), syscall.SIGKILL)
	}()
}

func KillPidNow(pid int64) {
	if pid <= 1 {
		return
	}
	_ = syscall.Kill(int(pid), syscall.SIGKILL)
	time.Sleep(10 * time.Millisecond)
}

func NowMs() int64 {
	return time.Now().UnixMilli()
}

func CountLeakedShmFiles() int64 {
	dir := os.Getenv("OCTO_RUN_DIR")
	if dir == "" {
		dir = "/tmp/octopurs"
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return 0
	}
	var count int64
	for _, e := range entries {
		name := e.Name()
		if strings.HasSuffix(name, ".shm") || (strings.HasPrefix(name, "shm-") && strings.HasSuffix(name, ".bin")) {
			count++
		}
	}
	return count
}

func GetEnvStr(key string) string {
	return os.Getenv(key)
}
