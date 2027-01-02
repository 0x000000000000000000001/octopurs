package host

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"runtime/debug"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// octoDetectLinuxMemoryBytes returns the effective memory budget on Linux by combining
// /proc/meminfo MemTotal with cgroup v2/v1 memory limits (if set). Returns 0 on non-Linux.
func octoDetectLinuxMemoryBytes() int64 {
	if runtime.GOOS != "linux" {
		return 0
	}
	var mem int64
	if raw, err := os.ReadFile("/proc/meminfo"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			if strings.HasPrefix(line, "MemTotal:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					if kb, err := strconv.ParseInt(fields[1], 10, 64); err == nil && kb > 0 {
						mem = kb * 1024
					}
				}
				break
			}
		}
	}
	// Check cgroup v2 limit first, then cgroup v1 limit.
	if raw, err := os.ReadFile("/sys/fs/cgroup/memory.max"); err == nil {
		s := strings.TrimSpace(string(raw))
		if s != "" && s != "max" {
			if cg, err := strconv.ParseInt(s, 10, 64); err == nil && cg > 0 && (mem == 0 || cg < mem) {
				mem = cg
			}
		}
	} else if raw, err := os.ReadFile("/sys/fs/cgroup/memory/memory.limit_in_bytes"); err == nil {
		s := strings.TrimSpace(string(raw))
		if cg, err := strconv.ParseInt(s, 10, 64); err == nil && cg > 0 && cg < (1<<60) && (mem == 0 || cg < mem) {
			mem = cg
		}
	}
	return mem
}

// tuneMemoryPolicy overrides embedded mu's aggressive SetGCPercent(-1) / 6 GiB limit
// with a bounded, container-aware GC policy so octopurs never starves child backend
// compilers (purjs, gopurs, purust, phpurs, pypurs) on memory-constrained VPS or
// containers. Explicit GOGC / GOMEMLIMIT env vars always take precedence.
func tuneMemoryPolicy() {
	mem := octoDetectLinuxMemoryBytes()
	if os.Getenv("GOMEMLIMIT") == "" {
		var limit int64 = 4 << 30 // 4 GiB default soft cap on non-Linux hosts
		if mem > 0 {
			limit = mem * 35 / 100
			if mem < 1024<<20 {
				limit = mem / 2
			} else if limit < 512<<20 {
				limit = 512 << 20
			}
			if limit > 4<<30 {
				limit = 4 << 30
			}
		}
		debug.SetMemoryLimit(limit)
	}
	if os.Getenv("GOGC") == "" {
		gcPct := 100
		if os.Getenv("GOMEMLIMIT") == "" && mem >= 16<<30 && len(os.Args) >= 2 {
			switch os.Args[1] {
			case "build", "run", "inspect", "test", "emit", "package":
				gcPct = 150
			}
		}
		debug.SetGCPercent(gcPct)
	}
}

func init() {
	tuneMemoryPolicy()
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
	Env     []KeyVal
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
	MaxMemoryMb    int64
}

type CopyPair struct {
	Src string
	Dst string
}

type LocalJsExtractJob struct {
	EntryJsDir   string
	LocalModKeys []string
}

type FileWrite struct {
	Path    string
	Content string
}

type TargetCount struct {
	Target string `json:"target"`
	Count  int64  `json:"count"`
}

type KeyVal struct {
	K string `json:"k"`
	V string `json:"v"`
}

type OctoModSig struct {
	ModKey            string        `json:"modKey"`
	BeforeNextOp      []TargetCount `json:"beforeNextOp"`
	BeforeNextPubOp   []TargetCount `json:"beforeNextPubOp"`
	BeforeNextPush    int64         `json:"beforeNextPush"`
	BeforeCodecNextId int64         `json:"beforeCodecNextId"`
	BeforeEncMap      []KeyVal      `json:"beforeEncMap"`
	BeforeDecMap      []KeyVal      `json:"beforeDecMap"`
	EpSigHash         string        `json:"epSigHash"`
}

type SplitCacheSlice struct {
	Target          string   `json:"target"`
	EntryModule     string   `json:"entryModule"`
	IsOrchestrator  bool     `json:"isOrchestrator"`
	IsPublicGateway bool     `json:"isPublicGateway"`
	HasEndpoints    bool     `json:"hasEndpoints"`
	JsSharedOnly    bool     `json:"jsSharedOnly,omitempty"`
	JsLocalModKeys  []string `json:"jsLocalModKeys,omitempty"`
	LibOps          []KeyVal `json:"libOps,omitempty"`
	ModKeys         []string `json:"modKeys"`
	TrimmedModKeys  []string `json:"trimmedModKeys"`
	FfiFiles        []string `json:"ffiFiles"`
	FfiHash         string   `json:"ffiHash"`
}

type SplitCacheData struct {
	Ok               bool              `json:"ok"`
	CompilerStamp    string            `json:"compilerStamp,omitempty"`
	EntryTarget      string            `json:"entryTarget"`
	ServerTarget     string            `json:"serverTarget"`
	SingleTarget     string            `json:"singleTarget,omitempty"`
	EntryModule      string            `json:"entryModule"`
	SchemaHash       string            `json:"schemaHash"`
	StartOrder       []string          `json:"startOrder"`
	AllModKeys       []string          `json:"allModKeys"`
	ModDigests       []KeyVal          `json:"modDigests,omitempty"`
	OctoModKeys      []string          `json:"octoModKeys"`
	WireAdtModKeys   []string          `json:"wireAdtModKeys"`
	RewrittenModKeys []string          `json:"rewrittenModKeys"`
	TrimmedModKeys   []string          `json:"trimmedModKeys"`
	OctoModSigs      []OctoModSig      `json:"octoModSigs"`
	Hints            []string          `json:"hints"`
	Slices           []SplitCacheSlice `json:"slices"`
}

type DistStageConfig struct {
	ProjectDir      string
	BuildDir        string
	DistDir         string
	SchemaHash      string
	Trace           bool
	HealthzAddr     string
	HttpAddr        string
	CliDaemonTtl    string
	Startup         string
	PushBroker      string
	ShutdownGraceMs int64
	NodeModulesDir  string
	PackageJson     string
	ComposerJson    string
	PhpAutoload     string
	PyprojectToml   string
	Gemfile         string
	Workers         []WorkerSpec
}

type HashJob struct {
	HashPath   string
	CoreDir    string
	SliceKey   string
	ExtraFiles []string
}

type HashWriteResult struct {
	HashPath string
	Hash     string
}

type ParBuildAndHashResult struct {
	Results    []ParResult
	HashWrites []HashWriteResult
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
	SchemaHash      string       `json:"schemaHash"`
	Trace           bool         `json:"trace"`
	HealthzAddr     string       `json:"healthzAddr"`
	HttpAddr        string       `json:"httpAddr"`
	CliDaemonTtl    string       `json:"cliDaemonTtl,omitempty"`
	Startup         string       `json:"startup,omitempty"`
	PushBroker      string       `json:"pushBroker,omitempty"`
	ShutdownGraceMs int64        `json:"shutdownGraceMs,omitempty"`
	NodeModulesDir  string       `json:"nodeModulesDir,omitempty"`
	Gemfile         string       `json:"gemfile,omitempty"`
	Workers         []WorkerSpec `json:"workers"`
}

func resolveShutdownGrace(manifestMs int64, overrideMs int64) time.Duration {
	if overrideMs > 0 {
		return time.Duration(overrideMs) * time.Millisecond
	}
	if envVal := strings.TrimSpace(os.Getenv("OCTO_SHUTDOWN_GRACE_MS")); envVal != "" {
		if n, err := strconv.ParseInt(envVal, 10, 64); err == nil && n > 0 {
			return time.Duration(n) * time.Millisecond
		}
	}
	if manifestMs > 0 {
		return time.Duration(manifestMs) * time.Millisecond
	}
	return 5 * time.Second
}

func findBuildManifestPath(projectDir string, buildDir string) (string, bool, string) {
	defaultOcto := filepath.Join(projectDir, ".octopurs")
	if buildDir != "" && filepath.Clean(buildDir) != filepath.Clean(defaultOcto) {
		return filepath.Join(buildDir, "build-manifest.json"), false, buildDir
	}
	distPath := filepath.Join(projectDir, "build-manifest.json")
	if _, err := os.Stat(distPath); err == nil {
		return distPath, true, projectDir
	}
	if buildDir != "" {
		return filepath.Join(buildDir, "build-manifest.json"), false, buildDir
	}
	return filepath.Join(defaultOcto, "build-manifest.json"), false, defaultOcto
}

func mergeNodePathValue(existing string, dirs []string) string {
	sep := string(os.PathListSeparator)
	var out []string
	seen := map[string]bool{}
	add := func(d string) {
		if d == "" {
			return
		}
		if st, err := os.Stat(d); err != nil || !st.IsDir() {
			return
		}
		clean := filepath.Clean(d)
		if !seen[clean] {
			seen[clean] = true
			out = append(out, clean)
		}
	}
	for _, d := range dirs {
		add(d)
	}
	if existing != "" {
		for _, p := range strings.Split(existing, sep) {
			p = strings.TrimSpace(p)
			if p != "" && !seen[filepath.Clean(p)] {
				seen[filepath.Clean(p)] = true
				out = append(out, p)
			}
		}
	}
	return strings.Join(out, sep)
}

func appendNodePathEnv(envPairs []EnvPair, projectDir string, nodeModulesDir string) []EnvPair {
	var dirs []string
	if nodeModulesDir != "" {
		if filepath.IsAbs(nodeModulesDir) {
			dirs = append(dirs, nodeModulesDir)
		} else {
			dirs = append(dirs, filepath.Join(projectDir, nodeModulesDir))
		}
	}
	dirs = append(dirs, filepath.Join(projectDir, "node_modules"))
	merged := mergeNodePathValue(os.Getenv("NODE_PATH"), dirs)
	if merged != "" && merged != os.Getenv("NODE_PATH") {
		envPairs = append(envPairs, EnvPair{Key: "NODE_PATH", Value: merged})
	}
	return envPairs
}

func appendNodePathStrings(env []string, projectDir string, nodeModulesDir string) []string {
	var dirs []string
	if nodeModulesDir != "" {
		if filepath.IsAbs(nodeModulesDir) {
			dirs = append(dirs, nodeModulesDir)
		} else {
			dirs = append(dirs, filepath.Join(projectDir, nodeModulesDir))
		}
	}
	dirs = append(dirs, filepath.Join(projectDir, "node_modules"))
	merged := mergeNodePathValue(os.Getenv("NODE_PATH"), dirs)
	if merged != "" && merged != os.Getenv("NODE_PATH") {
		env = append(env, "NODE_PATH="+merged)
	}
	return env
}

func resolveGemfilePath(projectDir string, gemfile string) string {
	if strings.TrimSpace(gemfile) != "" {
		cand := gemfile
		if !filepath.IsAbs(cand) {
			cand = filepath.Join(projectDir, cand)
		}
		if _, err := os.Stat(cand); err == nil {
			return cand
		}
	}
	for _, rel := range []string{"Gemfile", filepath.Join("ruby", "Gemfile")} {
		cand := filepath.Join(projectDir, rel)
		if _, err := os.Stat(cand); err == nil {
			return cand
		}
	}
	return ""
}

func appendBundleGemfileEnv(envPairs []EnvPair, projectDir string, gemfile string) []EnvPair {
	if strings.TrimSpace(os.Getenv("BUNDLE_GEMFILE")) != "" {
		return envPairs
	}
	if gf := resolveGemfilePath(projectDir, gemfile); gf != "" {
		envPairs = append(envPairs, EnvPair{Key: "BUNDLE_GEMFILE", Value: gf})
	}
	return envPairs
}

func appendBundleGemfileStrings(env []string, projectDir string, gemfile string) []string {
	if strings.TrimSpace(os.Getenv("BUNDLE_GEMFILE")) != "" {
		return env
	}
	if gf := resolveGemfilePath(projectDir, gemfile); gf != "" {
		env = append(env, "BUNDLE_GEMFILE="+gf)
	}
	return env
}

func normalizeStartup(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "eager":
		return "eager"
	case "lazy":
		return "lazy"
	default:
		return ""
	}
}

func resolveStartupMode(flagOverride string, manifestVal string, fallback string) string {
	if v := normalizeStartup(flagOverride); v != "" {
		return v
	}
	if v := normalizeStartup(os.Getenv("OCTO_STARTUP")); v != "" {
		return v
	}
	if v := normalizeStartup(manifestVal); v != "" {
		return v
	}
	return fallback
}

func CliArgs() []string {
	// Re-apply after all package init() functions have finished so embedded mu's
	// SetGCPercent(-1) never wins regardless of package init order.
	tuneMemoryPolicy()
	if len(os.Args) <= 1 {
		return []string{}
	}
	return os.Args[1:]
}

func NowMs() int64 {
	return time.Now().UnixMilli()
}

func GetEnv(key string) string {
	return os.Getenv(key)
}

func Cwd() string {
	d, err := os.Getwd()
	if err != nil {
		return "."
	}
	return filepath.ToSlash(d)
}

func SelfDir() string {
	p, err := os.Executable()
	if err != nil {
		return ""
	}
	if resolved, rerr := filepath.EvalSymlinks(p); rerr == nil {
		p = resolved
	}
	return filepath.ToSlash(filepath.Dir(p))
}

func SelfStamp() string {
	p, err := os.Executable()
	if err != nil {
		return ""
	}
	return FileStamp(p)
}

func FileStamp(path string) string {
	p := strings.TrimSpace(path)
	if p == "" {
		return ""
	}
	if !strings.ContainsRune(p, os.PathSeparator) && !strings.Contains(p, "/") {
		if lp, err := exec.LookPath(p); err == nil {
			p = lp
		}
	}
	if resolved, rerr := filepath.EvalSymlinks(p); rerr == nil {
		p = resolved
	}
	st, err := os.Stat(p)
	if err != nil {
		return p
	}
	return fmt.Sprintf("%s:%d:%d", p, st.Size(), st.ModTime().UnixNano())
}

func CopyFileAtomic(src string, dst string) string {
	st, err := os.Stat(src)
	if err != nil {
		return "stat failed " + src + ": " + err.Error()
	}
	raw, err := os.ReadFile(src)
	if err != nil {
		return "read failed " + src + ": " + err.Error()
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return "mkdir failed " + filepath.Dir(dst) + ": " + err.Error()
	}
	tmp, err := os.CreateTemp(filepath.Dir(dst), ".octo-copy-*")
	if err != nil {
		return "create temp failed " + dst + ": " + err.Error()
	}
	tmpPath := tmp.Name()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return "write failed " + tmpPath + ": " + err.Error()
	}
	if err := tmp.Chmod(st.Mode().Perm()); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return "chmod failed " + tmpPath + ": " + err.Error()
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return "close failed " + tmpPath + ": " + err.Error()
	}
	if err := os.Rename(tmpPath, dst); err != nil {
		_ = os.Remove(tmpPath)
		return "rename failed " + dst + ": " + err.Error()
	}
	return ""
}

func HashFileSha256(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func RealPath(p string) string {
	abs, err := filepath.Abs(p)
	if err != nil {
		return filepath.ToSlash(p)
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return filepath.ToSlash(abs)
	}
	return filepath.ToSlash(resolved)
}

func RemoveAll(p string) {
	_ = os.RemoveAll(p)
}

func RenameFile(src string, dst string) {
	if err := os.Rename(src, dst); err != nil {
		panic(fmt.Sprintf("rename %s -> %s: %v", src, dst, err))
	}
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

// EnsureRelativeSymlink creates or updates a relative symlink at linkPath pointing to targetPath.
// Idempotent: skips filesystem modification when the link already points to the expected relative target.
func EnsureRelativeSymlink(linkPath string, targetPath string) string {
	if linkPath == "" || targetPath == "" {
		return ""
	}
	linkDir := filepath.Dir(linkPath)
	if linkDir != "" && linkDir != "." {
		if err := os.MkdirAll(linkDir, 0o755); err != nil {
			return "mkdir failed for symlink " + linkPath + ": " + err.Error()
		}
	}
	rel, err := filepath.Rel(linkDir, targetPath)
	if err != nil {
		rel = targetPath
	}
	if cur, rerr := os.Readlink(linkPath); rerr == nil {
		if cur == rel {
			return ""
		}
		_ = os.Remove(linkPath)
	} else if info, serr := os.Lstat(linkPath); serr == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			_ = os.Remove(linkPath)
		} else {
			return ""
		}
	}
	if err := os.Symlink(rel, linkPath); err != nil {
		return "symlink failed " + linkPath + " -> " + rel + ": " + err.Error()
	}
	return ""
}

func ComputeRelPath(fromDir string, targetPath string) string {
	rel, err := filepath.Rel(fromDir, targetPath)
	if err != nil {
		return filepath.ToSlash(targetPath)
	}
	return filepath.ToSlash(rel)
}

var (
	localJsRelImportRe  = regexp.MustCompile(`(['"])\.\./([A-Z][A-Za-z0-9_.]*)/index\.js(['"])`)
	sharedJsImportRe    = regexp.MustCompile(`(['"])(?:\.\./)+(?:\.octopurs/)?shared/js/([A-Z][A-Za-z0-9_.]*)/index\.js(['"])`)
	runtimeExportDeclRe = regexp.MustCompile(`^export\s+(?:async\s+)?(?:function|class|const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)`)
)

func mergePurjsRuntimeJs(a string, b string) string {
	a = strings.TrimSpace(a)
	b = strings.TrimSpace(b)
	if a == "" {
		if b == "" {
			return ""
		}
		return b + "\n"
	}
	if b == "" || a == b {
		return a + "\n"
	}
	seen := map[string]bool{}
	var blocks []string
	addBlocks := func(src string) {
		for _, raw := range strings.Split(src, "\n\n") {
			blk := strings.TrimSpace(raw)
			if blk == "" {
				continue
			}
			key := blk
			if m := runtimeExportDeclRe.FindStringSubmatch(blk); len(m) == 2 {
				key = "sym:" + m[1]
			}
			if !seen[key] {
				seen[key] = true
				blocks = append(blocks, blk)
			}
		}
	}
	addBlocks(a)
	addBlocks(b)
	return strings.Join(blocks, "\n\n") + "\n"
}

// BackupDirsIfExist temporarily moves colliding module directories in sharedJsDir
// aside to a sibling `.js-bak/` directory (outside sharedJsDir so `purjs --from-corefn`
// never scans backup copies) and snapshots `runtime.js` before compiling entry-local
// JS modules in-place against the warm shared `.purjs-cache`.
func BackupDirsIfExist(baseDir string, names []string) string {
	if baseDir == "" {
		return ""
	}
	cleanBase := filepath.Clean(baseDir)
	bakRoot := filepath.Join(filepath.Dir(cleanBase), ".js-bak")
	if err := os.MkdirAll(cleanBase, 0o755); err != nil {
		return "mkdir failed " + cleanBase + ": " + err.Error()
	}
	if err := os.MkdirAll(bakRoot, 0o755); err != nil {
		return "mkdir failed " + bakRoot + ": " + err.Error()
	}
	rtPath := filepath.Join(cleanBase, "runtime.js")
	rtBak := filepath.Join(bakRoot, "runtime.js")
	if _, berr := os.Stat(rtBak); berr != nil {
		if raw, rerr := os.ReadFile(rtPath); rerr == nil {
			_ = os.WriteFile(rtBak, raw, 0o644)
		}
	}
	for _, name := range names {
		if name == "" {
			continue
		}
		dir := filepath.Join(cleanBase, name)
		bak := filepath.Join(bakRoot, name)
		if _, berr := os.Stat(bak); berr == nil {
			// Previous run crashed mid-local-build; preserve original backup and clear temp dir.
			_ = os.RemoveAll(dir)
			continue
		}
		if _, serr := os.Stat(dir); serr == nil {
			if err := os.Rename(dir, bak); err != nil {
				return "backup rename failed " + dir + ": " + err.Error()
			}
		}
	}
	return ""
}

// RestoreBackedUpDirs restores module directories and `runtime.js` from sibling `.js-bak/`
// back into sharedJsDir (used on error recovery).
func RestoreBackedUpDirs(baseDir string, names []string) {
	if baseDir == "" {
		return
	}
	cleanBase := filepath.Clean(baseDir)
	bakRoot := filepath.Join(filepath.Dir(cleanBase), ".js-bak")
	for _, name := range names {
		if name == "" {
			continue
		}
		dir := filepath.Join(cleanBase, name)
		bak := filepath.Join(bakRoot, name)
		_ = os.RemoveAll(dir)
		if _, berr := os.Stat(bak); berr == nil {
			_ = os.Rename(bak, dir)
		}
	}
	rtPath := filepath.Join(cleanBase, "runtime.js")
	rtBak := filepath.Join(bakRoot, "runtime.js")
	if _, berr := os.Stat(rtBak); berr == nil {
		_ = os.Rename(rtBak, rtPath)
	}
	_ = os.Remove(bakRoot)
}

// ExtractLocalJsModules copies compiled `{index.js, foreign.js, index.js.map}` for each
// entry-local module out of sharedJsDir into entryJsDir, rewrites relative ESM imports
// referencing non-local modules to dynamically point into sharedJsDir, merges runtime.js,
// removes stale non-local dirs from entryJsDir, and restores sharedJsDir cleanly.
func ExtractLocalJsModules(sharedJsDir string, entryJsDir string, localModKeys []string) string {
	return ExtractLocalJsBatch(sharedJsDir, []LocalJsExtractJob{{EntryJsDir: entryJsDir, LocalModKeys: localModKeys}}, localModKeys)
}

// ExtractLocalJsBatch extracts compiled entry-local JS modules from sharedJsDir into
// multiple entryJsDir destinations in one pass (rewriting relative ESM imports for
// non-local deps, merging runtime.js, cleaning stale dirs), then removes all staged
// keys from sharedJsDir and restores any backed-up shared modules from `.js-bak/`.
func ExtractLocalJsBatch(sharedJsDir string, jobs []LocalJsExtractJob, allStagedKeys []string) string {
	cleanShared := filepath.Clean(sharedJsDir)
	bakRoot := filepath.Join(filepath.Dir(cleanShared), ".js-bak")
	curRtPath := filepath.Join(cleanShared, "runtime.js")
	bakRtPath := filepath.Join(bakRoot, "runtime.js")
	curRtBytes, _ := os.ReadFile(curRtPath)
	bakRtBytes, _ := os.ReadFile(bakRtPath)
	mergedRt := mergePurjsRuntimeJs(string(bakRtBytes), string(curRtBytes))

	for _, job := range jobs {
		entryJsDir := job.EntryJsDir
		localModKeys := job.LocalModKeys
		if err := os.MkdirAll(entryJsDir, 0o755); err != nil {
			RestoreBackedUpDirs(cleanShared, allStagedKeys)
			return "mkdir failed " + entryJsDir + ": " + err.Error()
		}
		localSet := make(map[string]bool, len(localModKeys))
		for _, k := range localModKeys {
			if k != "" {
				localSet[k] = true
			}
		}
		for _, k := range localModKeys {
			if k == "" {
				continue
			}
			srcModDir := filepath.Join(cleanShared, k)
			dstModDir := filepath.Join(entryJsDir, k)
			if err := os.MkdirAll(dstModDir, 0o755); err != nil {
				RestoreBackedUpDirs(cleanShared, allStagedKeys)
				return "mkdir failed " + dstModDir + ": " + err.Error()
			}
			relToShared := ComputeRelPath(dstModDir, cleanShared)
			for _, fname := range []string{"index.js", "foreign.js", "index.js.map"} {
				srcFile := filepath.Join(srcModDir, fname)
				dstFile := filepath.Join(dstModDir, fname)
				raw, rerr := os.ReadFile(srcFile)
				if rerr != nil {
					if fname == "foreign.js" || fname == "index.js.map" {
						_ = os.Remove(dstFile)
					}
					continue
				}
				content := string(raw)
				if fname == "index.js" || fname == "foreign.js" {
					content = localJsRelImportRe.ReplaceAllStringFunc(content, func(match string) string {
						sub := localJsRelImportRe.FindStringSubmatch(match)
						if len(sub) != 4 {
							return match
						}
						q1, depMod, q2 := sub[1], sub[2], sub[3]
						if localSet[depMod] {
							return match
						}
						return q1 + relToShared + "/" + depMod + "/index.js" + q2
					})
				}
				WriteFileIfChanged(dstFile, content)
			}
		}
		if mergedRt != "" {
			WriteFileIfChanged(filepath.Join(entryJsDir, "runtime.js"), mergedRt)
		}
		// Clean stale non-local module directories in entryJsDir
		if entries, derr := os.ReadDir(entryJsDir); derr == nil {
			for _, e := range entries {
				if !e.IsDir() {
					continue
				}
				name := e.Name()
				if name == "node_modules" || localSet[name] {
					continue
				}
				_ = os.RemoveAll(filepath.Join(entryJsDir, name))
			}
		}
	}

	if mergedRt != "" {
		WriteFileIfChanged(curRtPath, mergedRt)
	}
	_ = os.Remove(bakRtPath)

	// Clean temporary local modules out of sharedJsDir and restore any backed-up shared modules
	seen := make(map[string]bool, len(allStagedKeys))
	for _, k := range allStagedKeys {
		if k == "" || seen[k] {
			continue
		}
		seen[k] = true
		dir := filepath.Join(cleanShared, k)
		bak := filepath.Join(bakRoot, k)
		_ = os.RemoveAll(dir)
		if _, berr := os.Stat(bak); berr == nil {
			_ = os.Rename(bak, dir)
		}
	}
	_ = os.Remove(bakRoot)
	return ""
}

func resolveRuntimeCommand(cmd string) string {
	switch cmd {
	case "java":
		if v := strings.TrimSpace(os.Getenv("OCTO_JAVA")); v != "" {
			return v
		}
	case "dotnet":
		if v := strings.TrimSpace(os.Getenv("OCTO_DOTNET")); v != "" {
			return v
		}
	case "ruby":
		return ResolveRubyBin()
	}
	return cmd
}

func findRubyScriptArg(args []string) string {
	for i := len(args) - 1; i >= 0; i-- {
		a := args[i]
		if !strings.HasPrefix(a, "-") && strings.HasSuffix(strings.ToLower(a), ".rb") {
			return a
		}
	}
	for i := len(args) - 1; i >= 0; i-- {
		if !strings.HasPrefix(args[i], "-") {
			return args[i]
		}
	}
	return ""
}

func normalizeRubyArgs(rubyBin string, projectDir string, args []string) []string {
	hasYjit := RubySupportsYjit(rubyBin)
	out := make([]string, 0, len(args)+1)
	seenYjit := false
	for _, a := range args {
		if a == "--yjit" {
			if hasYjit && !seenYjit {
				out = append(out, a)
				seenYjit = true
			}
			continue
		}
		if !strings.HasPrefix(a, "-") && !filepath.IsAbs(a) {
			a = filepath.Join(projectDir, a)
		}
		out = append(out, a)
	}
	if hasYjit && !seenYjit {
		out = append([]string{"--yjit"}, out...)
	}
	return out
}

func appendDotNetWorkerEnv(env []string, target string) []string {
	if target != "dotnet" {
		return env
	}
	if os.Getenv("DOTNET_EnableDiagnostics") == "" {
		env = append(env, "DOTNET_EnableDiagnostics=0")
	}
	if os.Getenv("DOTNET_EnableCrashReport") == "" {
		env = append(env, "DOTNET_EnableCrashReport=0")
	}
	return env
}

func resolveManifestWorkers(projectDir string, workers []WorkerSpec) []WorkerSpec {
	resolveRel := func(p string) string {
		if p == "python3" {
			return ResolvePythonBin(projectDir)
		}
		if p == "ruby" || strings.HasPrefix(filepath.Base(p), "ruby") {
			if p == "ruby" {
				return ResolveRubyBin()
			}
			return p
		}
		if p == "java" || p == "dotnet" {
			return resolveRuntimeCommand(p)
		}
		if p == "" || filepath.IsAbs(p) || p == "node" || p == "php" || p == "erl" {
			return p
		}
		return filepath.Join(projectDir, p)
	}
	resolvedWorkers := make([]WorkerSpec, len(workers))
	for i, w := range workers {
		rw := w
		rawCmd := w.Command
		rw.Command = resolveRel(rw.Command)
		if len(rw.Args) > 0 {
			newArgs := make([]string, len(rw.Args))
			copy(newArgs, rw.Args)
			if rw.Command == "node" && len(newArgs) >= 3 && newArgs[0] == "-e" && !filepath.IsAbs(newArgs[2]) {
				newArgs[2] = filepath.Join(projectDir, newArgs[2])
			} else if rw.Command == "erl" {
				for ai := 0; ai+1 < len(newArgs); ai++ {
					if newArgs[ai] == "-pa" && !filepath.IsAbs(newArgs[ai+1]) {
						newArgs[ai+1] = filepath.Join(projectDir, newArgs[ai+1])
					}
				}
			} else if rawCmd == "java" {
				for ai := 0; ai+1 < len(newArgs); ai++ {
					if newArgs[ai] == "-jar" && !filepath.IsAbs(newArgs[ai+1]) {
						newArgs[ai+1] = filepath.Join(projectDir, newArgs[ai+1])
					}
				}
			} else if rawCmd == "dotnet" {
				if newArgs[0] == "exec" && len(newArgs) >= 2 && !filepath.IsAbs(newArgs[1]) {
					newArgs[1] = filepath.Join(projectDir, newArgs[1])
				} else if !filepath.IsAbs(newArgs[0]) {
					newArgs[0] = filepath.Join(projectDir, newArgs[0])
				}
			} else if w.Target == "ruby" || rawCmd == "ruby" || strings.HasPrefix(filepath.Base(rw.Command), "ruby") {
				newArgs = normalizeRubyArgs(rw.Command, projectDir, newArgs)
			} else if (rw.Command == "node" || rw.Command == "php" || strings.HasPrefix(filepath.Base(rw.Command), "python")) && !filepath.IsAbs(newArgs[0]) {
				newArgs[0] = filepath.Join(projectDir, newArgs[0])
			}
			rw.Args = newArgs
		}
		resolvedWorkers[i] = rw
	}
	return resolvedWorkers
}

func CopyFileIfChanged(src string, dst string) bool {
	data, err := os.ReadFile(src)
	if err != nil {
		return false
	}
	if existing, err2 := os.ReadFile(dst); err2 == nil && bytes.Equal(existing, data) {
		return false
	}
	dir := filepath.Dir(dst)
	if dir != "" && dir != "." {
		_ = os.MkdirAll(dir, 0o755)
	}
	if err := os.WriteFile(dst, data, 0o644); err != nil {
		panic(fmt.Sprintf("copy %s -> %s: %v", src, dst, err))
	}
	return true
}

type spagoLockDoc struct {
	Packages map[string]struct {
		Type    string `json:"type"`
		Version string `json:"version"`
		Repo    string `json:"repo"`
		Rev     string `json:"rev"`
	} `json:"packages"`
}

func findSpagoLockPath(projectDir string) string {
	dir, err := filepath.Abs(projectDir)
	if err != nil {
		dir = projectDir
	}
	for depth := 0; depth < 5; depth++ {
		cand := filepath.Join(dir, "spago.lock")
		if info, serr := os.Stat(cand); serr == nil && !info.IsDir() {
			return cand
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return ""
}

func extractTarGzSafe(r io.Reader, destRoot string) error {
	gz, err := gzip.NewReader(r)
	if err != nil {
		return err
	}
	defer gz.Close()
	tr := tar.NewReader(gz)
	cleanRoot := filepath.Clean(destRoot)
	for {
		hdr, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		rel := filepath.Clean(hdr.Name)
		if rel == "." || strings.HasPrefix(rel, "..") || filepath.IsAbs(rel) {
			continue
		}
		target := filepath.Join(cleanRoot, rel)
		if !strings.HasPrefix(target, cleanRoot+string(filepath.Separator)) && target != cleanRoot {
			return fmt.Errorf("unsafe tar entry path: %s", hdr.Name)
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
				return err
			}
			f, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
			if err != nil {
				return err
			}
			_, cerr := io.Copy(f, tr)
			f.Close()
			if cerr != nil {
				return cerr
			}
		}
	}
}

// FetchSpagoLock downloads all PureScript packages pinned in spago.lock directly
// into .spago/p/ in parallel using Go stdlib HTTP + tar.gz (zero purs / spago / npm dependency).
func FetchSpagoLock(projectDir string) ExecResult {
	lockPath := findSpagoLockPath(projectDir)
	if lockPath == "" {
		return ExecResult{
			Code:   1,
			Stderr: fmt.Sprintf("octopurs fetch: no spago.lock found in %s or parent directories", projectDir),
		}
	}
	raw, err := os.ReadFile(lockPath)
	if err != nil {
		return ExecResult{Code: 1, Stderr: fmt.Sprintf("octopurs fetch: cannot read %s: %v", lockPath, err)}
	}
	var doc spagoLockDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		return ExecResult{Code: 1, Stderr: fmt.Sprintf("octopurs fetch: invalid JSON in %s: %v", lockPath, err)}
	}
	spagoP := filepath.Join(filepath.Dir(lockPath), ".spago", "p")
	if err := os.MkdirAll(spagoP, 0o755); err != nil {
		return ExecResult{Code: 1, Stderr: fmt.Sprintf("octopurs fetch: cannot create %s: %v", spagoP, err)}
	}

	type fetchJob struct {
		name    string
		kind    string
		version string
		repo    string
		rev     string
	}
	var jobs []fetchJob
	cached := 0
	for name, pkg := range doc.Packages {
		switch pkg.Type {
		case "registry":
			if pkg.Version == "" {
				continue
			}
			destSrc := filepath.Join(spagoP, fmt.Sprintf("%s-%s", name, pkg.Version), "src")
			if info, serr := os.Stat(destSrc); serr == nil && info.IsDir() {
				cached++
				continue
			}
			jobs = append(jobs, fetchJob{name: name, kind: "registry", version: pkg.Version})
		case "git":
			if pkg.Repo == "" || pkg.Rev == "" {
				continue
			}
			destSrc := filepath.Join(spagoP, fmt.Sprintf("%s-%s", name, pkg.Rev), "src")
			if info, serr := os.Stat(destSrc); serr == nil && info.IsDir() {
				cached++
				continue
			}
			jobs = append(jobs, fetchJob{name: name, kind: "git", repo: pkg.Repo, rev: pkg.Rev})
		}
	}
	sort.Slice(jobs, func(i, j int) bool { return jobs[i].name < jobs[j].name })

	if len(jobs) == 0 {
		return ExecResult{
			Code:   0,
			Stdout: fmt.Sprintf("[octopurs fetch] %d package(s) already cached in %s", cached, spagoP),
		}
	}

	client := &http.Client{Timeout: 45 * time.Second}
	sem := make(chan struct{}, 8)
	var wg sync.WaitGroup
	var mu sync.Mutex
	var errs []string
	var fetched int64

	for _, job := range jobs {
		wg.Add(1)
		go func(j fetchJob) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()

			if j.kind == "registry" {
				url := fmt.Sprintf("https://packages.registry.purescript.org/%s/%s.tar.gz", j.name, j.version)
				var lastErr error
				for attempt := 0; attempt < 3; attempt++ {
					if attempt > 0 {
						time.Sleep(time.Duration(attempt) * 500 * time.Millisecond)
					}
					resp, rerr := client.Get(url)
					if rerr != nil {
						lastErr = rerr
						continue
					}
					if resp.StatusCode != http.StatusOK {
						resp.Body.Close()
						lastErr = fmt.Errorf("HTTP %d for %s", resp.StatusCode, url)
						continue
					}
					eerr := extractTarGzSafe(resp.Body, spagoP)
					resp.Body.Close()
					if eerr != nil {
						lastErr = fmt.Errorf("extract %s: %w", url, eerr)
						continue
					}
					lastErr = nil
					break
				}
				if lastErr != nil {
					mu.Lock()
					errs = append(errs, fmt.Sprintf("%s@%s: %v", j.name, j.version, lastErr))
					mu.Unlock()
					return
				}
				atomic.AddInt64(&fetched, 1)
			} else if j.kind == "git" {
				destDir := filepath.Join(spagoP, fmt.Sprintf("%s-%s", j.name, j.rev))
				_ = os.RemoveAll(destDir)
				cloneCmd := exec.Command("git", "clone", "--quiet", j.repo, destDir)
				cloneCmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
				if out, cerr := cloneCmd.CombinedOutput(); cerr != nil {
					mu.Lock()
					errs = append(errs, fmt.Sprintf("%s@%s: git clone failed: %v (%s)", j.name, j.rev, cerr, strings.TrimSpace(string(out))))
					mu.Unlock()
					return
				}
				coCmd := exec.Command("git", "-C", destDir, "checkout", "--quiet", j.rev)
				if out, cerr := coCmd.CombinedOutput(); cerr != nil {
					mu.Lock()
					errs = append(errs, fmt.Sprintf("%s@%s: git checkout failed: %v (%s)", j.name, j.rev, cerr, strings.TrimSpace(string(out))))
					mu.Unlock()
					return
				}
				atomic.AddInt64(&fetched, 1)
			}
		}(job)
	}
	wg.Wait()

	if len(errs) > 0 {
		sort.Strings(errs)
		return ExecResult{
			Code:   1,
			Stderr: fmt.Sprintf("octopurs fetch failed (%d error(s)):\n  %s", len(errs), strings.Join(errs, "\n  ")),
		}
	}
	return ExecResult{
		Code:   0,
		Stdout: fmt.Sprintf("[octopurs fetch] downloaded %d package(s) (%d already cached) into %s", fetched, cached, spagoP),
	}
}

func setDetachSysProcAttr(cmd *exec.Cmd) {
	if runtime.GOOS == "windows" {
		return
	}
	attr := &syscall.SysProcAttr{}
	if f := reflect.ValueOf(attr).Elem().FieldByName("Setsid"); f.IsValid() && f.CanSet() && f.Kind() == reflect.Bool {
		f.SetBool(true)
	}
	cmd.SysProcAttr = attr
}

func setProcessGroupSysProcAttr(cmd *exec.Cmd) {
	if runtime.GOOS == "windows" {
		return
	}
	attr := &syscall.SysProcAttr{}
	if f := reflect.ValueOf(attr).Elem().FieldByName("Setpgid"); f.IsValid() && f.CanSet() && f.Kind() == reflect.Bool {
		f.SetBool(true)
	}
	cmd.SysProcAttr = attr
}

func killProcessGroup(p *os.Process) {
	if p == nil {
		return
	}
	if runtime.GOOS == "windows" {
		_ = p.Kill()
		return
	}
	if pg, err := os.FindProcess(-p.Pid); err == nil {
		_ = pg.Signal(syscall.SIGTERM)
		_ = pg.Signal(syscall.SIGKILL)
	}
	_ = p.Kill()
}

// startWithOwnedPipes attaches caller-owned os.Pipe() readers to cmd.Stdout and
// cmd.Stderr, starts cmd, and closes the parent write ends immediately.
// Unlike cmd.StdoutPipe()/StderrPipe(), cmd.Wait() does not close the read ends,
// preventing premature pipe closure and silent output truncation when a process
// exits before reader goroutines finish draining the kernel pipe buffer.
func startWithOwnedPipes(cmd *exec.Cmd) (*os.File, *os.File, error) {
	outR, outW, err := os.Pipe()
	if err != nil {
		return nil, nil, err
	}
	errR, errW, err := os.Pipe()
	if err != nil {
		_ = outR.Close()
		_ = outW.Close()
		return nil, nil, err
	}
	cmd.Stdout = outW
	cmd.Stderr = errW
	if err := cmd.Start(); err != nil {
		_ = outR.Close()
		_ = outW.Close()
		_ = errR.Close()
		_ = errW.Close()
		return nil, nil, err
	}
	_ = outW.Close()
	_ = errW.Close()
	return outR, errR, nil
}

func terminateProcess(p *os.Process) {
	if p == nil {
		return
	}
	if runtime.GOOS == "windows" {
		_ = p.Kill()
		return
	}
	_ = p.Signal(syscall.SIGTERM)
}

func processAlive(p *os.Process) bool {
	if p == nil || runtime.GOOS == "windows" {
		return false
	}
	return p.Signal(syscall.Signal(0)) == nil
}

func normalizeCommand(bin string, args []string) (string, []string) {
	if strings.HasSuffix(strings.ToLower(bin), ".js") {
		out := make([]string, 0, len(args)+3)
		out = append(out, "--stack-size=4096", "--expose-gc", bin)
		out = append(out, args...)
		return "node", out
	}
	return bin, args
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

// ReleaseMemory triggers a GC cycle and scavenges unused heap pages back to the OS
// before spawning memory-intensive backend compilers.
func ReleaseMemory() {
	runtime.GC()
	debug.FreeOSMemory()
}

func isExecutableFile(p string) bool {
	fi, err := os.Stat(p)
	if err != nil || fi.IsDir() {
		return false
	}
	if runtime.GOOS == "windows" {
		return true
	}
	return fi.Mode()&0o111 != 0
}

func hasNativeBinaryMagic(p string) bool {
	f, err := os.Open(p)
	if err != nil {
		return false
	}
	defer f.Close()
	var hdr [4]byte
	n, err := io.ReadFull(f, hdr[:])
	if err != nil || n < 2 {
		return false
	}
	// PE/COFF (.exe on Windows): "MZ"
	if hdr[0] == 'M' && hdr[1] == 'Z' {
		return true
	}
	if n < 4 {
		return false
	}
	// ELF (Linux/BSD)
	if hdr[0] == 0x7f && hdr[1] == 'E' && hdr[2] == 'L' && hdr[3] == 'F' {
		return true
	}
	// Mach-O (macOS 32/64-bit little/big endian and universal fat binaries)
	if (hdr[0] == 0xfe && hdr[1] == 0xed && hdr[2] == 0xfa && (hdr[3] == 0xce || hdr[3] == 0xcf)) ||
		((hdr[0] == 0xce || hdr[0] == 0xcf) && hdr[1] == 0xfa && hdr[2] == 0xed && hdr[3] == 0xfe) ||
		(hdr[0] == 0xca && hdr[1] == 0xfe && hdr[2] == 0xba && hdr[3] == 0xbe) {
		return true
	}
	return false
}

// IsNativeBinary reports whether path runs a native compiled binary rather than a
// portable Node.js (.js) script or a wrapper falling back to Node.js.
func IsNativeBinary(path string) bool {
	if path == "" {
		return false
	}
	lower := strings.ToLower(path)
	if strings.HasSuffix(lower, ".js") || strings.HasSuffix(lower, ".mjs") || strings.HasSuffix(lower, ".cjs") ||
		strings.HasSuffix(lower, ".cmd") || strings.HasSuffix(lower, ".bat") {
		return false
	}
	resolved := path
	if r, err := filepath.EvalSymlinks(path); err == nil && r != "" {
		resolved = r
	}
	if isExecutableFile(resolved) && hasNativeBinaryMagic(resolved) {
		return true
	}
	// Launcher script with a native sibling (<resolved>-native[.exe]), unless forced to JS via *_JS=1.
	base := strings.ToUpper(strings.TrimSuffix(filepath.Base(resolved), filepath.Ext(resolved)))
	if base != "" && os.Getenv(base+"_JS") == "1" {
		return false
	}
	for _, cand := range []string{resolved + "-native", resolved + "-native.exe"} {
		if isExecutableFile(cand) && hasNativeBinaryMagic(cand) {
			return true
		}
	}
	return false
}

var (
	pyCheckMu    sync.Mutex
	pyCheckCache = map[string]bool{}
)

func isPython312Plus(bin string) bool {
	if bin == "" {
		return false
	}
	pyCheckMu.Lock()
	if ok, seen := pyCheckCache[bin]; seen {
		pyCheckMu.Unlock()
		return ok
	}
	pyCheckMu.Unlock()
	err := exec.Command(bin, "-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)").Run()
	ok := err == nil
	pyCheckMu.Lock()
	pyCheckCache[bin] = ok
	pyCheckMu.Unlock()
	return ok
}

// ResolvePythonBin finds a Python 3.12+ interpreter: OCTO_PYTHON, project .venv/venv,
// python3 (if >= 3.12), then python3.14 / python3.13 / python3.12 on PATH or Homebrew.
func ResolvePythonBin(projectDir string) string {
	return ResolvePythonBinWithManifest(projectDir, "")
}

// ResolvePythonBinWithManifest checks a .venv/venv next to pyproject_toml first,
// then falls back to projectDir/.venv, PATH, and Homebrew Python 3.12+.
func ResolvePythonBinWithManifest(projectDir string, pyprojectToml string) string {
	if envPy := strings.TrimSpace(os.Getenv("OCTO_PYTHON")); envPy != "" {
		return envPy
	}
	searchDirs := make([]string, 0, 2)
	if strings.TrimSpace(pyprojectToml) != "" {
		searchDirs = append(searchDirs, filepath.Dir(pyprojectToml))
	}
	if projectDir != "" {
		searchDirs = append(searchDirs, projectDir)
	}
	for _, dir := range searchDirs {
		for _, rel := range []string{
			filepath.Join(".venv", "bin", "python3"),
			filepath.Join(".venv", "bin", "python"),
			filepath.Join("venv", "bin", "python3"),
			filepath.Join("venv", "bin", "python"),
		} {
			cand := filepath.Join(dir, rel)
			if isPython312Plus(cand) {
				return cand
			}
		}
	}
	for _, name := range []string{"python3", "python3.14", "python3.13", "python3.12"} {
		if p, err := exec.LookPath(name); err == nil && isPython312Plus(p) {
			return p
		}
	}
	for _, abs := range []string{
		"/opt/homebrew/bin/python3.14",
		"/opt/homebrew/bin/python3.13",
		"/opt/homebrew/bin/python3.12",
		"/usr/local/bin/python3.14",
		"/usr/local/bin/python3.13",
		"/usr/local/bin/python3.12",
	} {
		if isPython312Plus(abs) {
			return abs
		}
	}
	return "python3"
}

var (
	rubyCheckMu      sync.Mutex
	rubyVerCache     = map[string]bool{}
	rubyYjitCache    = map[string]bool{}
	rubyBundlerCache = map[string]bool{}
)

func isRuby33Plus(bin string) bool {
	if bin == "" {
		return false
	}
	rubyCheckMu.Lock()
	if ok, seen := rubyVerCache[bin]; seen {
		rubyCheckMu.Unlock()
		return ok
	}
	rubyCheckMu.Unlock()
	err := exec.Command(bin, "-e", "exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.3.0') ? 0 : 1)").Run()
	ok := err == nil
	rubyCheckMu.Lock()
	rubyVerCache[bin] = ok
	rubyCheckMu.Unlock()
	return ok
}

// ResolveRubyBin finds a Ruby 3.3+ interpreter: OCTO_RUBY, ruby on PATH (if >= 3.3),
// then Homebrew / system Ruby 3.3+ locations, falling back to "ruby".
func ResolveRubyBin() string {
	if envRb := strings.TrimSpace(os.Getenv("OCTO_RUBY")); envRb != "" {
		return envRb
	}
	if p, err := exec.LookPath("ruby"); err == nil && isRuby33Plus(p) {
		return p
	}
	for _, abs := range []string{
		"/opt/homebrew/opt/ruby/bin/ruby",
		"/opt/homebrew/bin/ruby",
		"/usr/local/opt/ruby/bin/ruby",
		"/usr/local/bin/ruby",
	} {
		if isRuby33Plus(abs) {
			return abs
		}
	}
	if p, err := exec.LookPath("ruby"); err == nil {
		return p
	}
	return "ruby"
}

// RubySupportsYjit probes whether rubyBin supports --yjit cleanly (cached per path).
func RubySupportsYjit(rubyBin string) bool {
	if strings.TrimSpace(os.Getenv("OCTO_RUBY_NO_YJIT")) == "1" {
		return false
	}
	if rubyBin == "" {
		rubyBin = ResolveRubyBin()
	}
	rubyCheckMu.Lock()
	if ok, seen := rubyYjitCache[rubyBin]; seen {
		rubyCheckMu.Unlock()
		return ok
	}
	rubyCheckMu.Unlock()
	err := exec.Command(rubyBin, "--yjit", "-e", "exit(0)").Run()
	ok := err == nil
	rubyCheckMu.Lock()
	rubyYjitCache[rubyBin] = ok
	rubyCheckMu.Unlock()
	return ok
}

// RubyBundlerReady checks whether bundler/setup can activate the given Gemfile cleanly.
func RubyBundlerReady(rubyBin string, gemfile string) bool {
	gf := strings.TrimSpace(gemfile)
	if gf == "" {
		return false
	}
	if rubyBin == "" {
		rubyBin = ResolveRubyBin()
	}
	key := rubyBin + "\x00" + gf
	rubyCheckMu.Lock()
	if ok, seen := rubyBundlerCache[key]; seen {
		rubyCheckMu.Unlock()
		return ok
	}
	rubyCheckMu.Unlock()
	cmd := exec.Command(rubyBin, "-rbundler/setup", "-e", "exit(0)")
	cmd.Env = append(append([]string(nil), os.Environ()...), "BUNDLE_GEMFILE="+gf)
	ok := cmd.Run() == nil
	rubyCheckMu.Lock()
	rubyBundlerCache[key] = ok
	rubyCheckMu.Unlock()
	return ok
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
			pkgDir := filepath.Join(spagoP, e.Name())
			srcDir := filepath.Join(pkgDir, "src")
			if st, err := os.Stat(srcDir); err == nil && st.IsDir() {
				addGlob(filepath.Join(srcDir, "**", "*.purs"))
			} else if subEntries, serr := os.ReadDir(pkgDir); serr == nil {
				// Spago git extraPackages are stored as .spago/p/<pkg>/<commit>/src
				for _, se := range subEntries {
					if !se.IsDir() {
						continue
					}
					subSrc := filepath.Join(pkgDir, se.Name(), "src")
					if st2, err2 := os.Stat(subSrc); err2 == nil && st2.IsDir() {
						addGlob(filepath.Join(subSrc, "**", "*.purs"))
					}
				}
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

// DiscoverPurerlGlobs resolves concrete `<dir>/**/*.purs` source globs for purerl stdlib packages
// stored either as `<purerlDir>/<pkg>/src` or `<purerlDir>/<pkg>/<commit>/src`.
func DiscoverPurerlGlobs(purerlDir string, pkgs []string) []string {
	var globs []string
	for _, pkg := range pkgs {
		pkgDir := filepath.Join(purerlDir, pkg)
		directSrc := filepath.Join(pkgDir, "src")
		if st, err := os.Stat(directSrc); err == nil && st.IsDir() {
			globs = append(globs, filepath.Join(directSrc, "**", "*.purs"))
			continue
		}
		if entries, err := os.ReadDir(pkgDir); err == nil {
			for _, e := range entries {
				if !e.IsDir() {
					continue
				}
				subSrc := filepath.Join(pkgDir, e.Name(), "src")
				if st2, err2 := os.Stat(subSrc); err2 == nil && st2.IsDir() {
					globs = append(globs, filepath.Join(subSrc, "**", "*.purs"))
					break
				}
			}
		}
	}
	return globs
}

func RunCommandWithEnv(cmd string, args []string, workDir string, extraEnv []KeyVal) ExecResult {
	execBin, execArgs := normalizeCommand(cmd, args)
	c := exec.Command(execBin, execArgs...)
	if workDir != "" {
		c.Dir = workDir
	}
	if len(extraEnv) > 0 {
		overrides := make(map[string]string, len(extraEnv))
		for _, kv := range extraEnv {
			if kv.K != "" {
				overrides[kv.K] = kv.V
			}
		}
		base := os.Environ()
		env := make([]string, 0, len(base)+len(overrides))
		for _, e := range base {
			if eq := strings.IndexByte(e, '='); eq > 0 {
				if _, shadowed := overrides[e[:eq]]; shadowed {
					continue
				}
			}
			env = append(env, e)
		}
		for _, kv := range extraEnv {
			if kv.K != "" {
				env = append(env, kv.K+"="+kv.V)
			}
		}
		c.Env = env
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

// maxParallelBackends bounds concurrent child backend compilers to available CPU cores
// (overridable via OCTO_MAX_PARALLEL_BACKENDS) to avoid CPU/memory thrashing on small VPSes.
func maxParallelBackends(requested int) int {
	if requested <= 1 {
		return 1
	}
	limit := runtime.NumCPU()
	if raw := strings.TrimSpace(os.Getenv("OCTO_MAX_PARALLEL_BACKENDS")); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v >= 1 {
			limit = v
		}
	}
	if limit < 1 {
		limit = 1
	}
	if requested < limit {
		return requested
	}
	return limit
}

// childBackendMemEnv injects defensive GOMEMLIMIT, GOGC, and per-job CPU budgets
// for child backend compilers. On Linux hosts/containers with known RAM or cgroup limits,
// GOMEMLIMIT protects native Go binaries from inheriting GOGC=-1 / 6 GiB, while GOGC
// scales cleanly (200 when >= 2 GiB/child, 100 on tighter hosts) to avoid GC thrashing.
// Explicit caller env vars always take precedence.
func childBackendMemEnv(parallelCount int, extraEnv []KeyVal) []KeyVal {
	hasKey := func(k string) bool {
		if os.Getenv(k) != "" {
			return true
		}
		for _, kv := range extraEnv {
			if kv.K == k && kv.V != "" {
				return true
			}
		}
		return false
	}
	var added []KeyVal
	if parallelCount > 1 {
		perJobCpus := runtime.NumCPU() / parallelCount
		if perJobCpus < 1 {
			perJobCpus = 1
		}
		cpuStr := strconv.Itoa(perJobCpus)
		if !hasKey("GOMAXPROCS") {
			added = append(added, KeyVal{K: "GOMAXPROCS", V: cpuStr})
		}
		if !hasKey("CARGO_BUILD_JOBS") {
			added = append(added, KeyVal{K: "CARGO_BUILD_JOBS", V: cpuStr})
		}
	}
	mem := octoDetectLinuxMemoryBytes()
	if mem > 0 {
		n := int64(parallelCount)
		if n < 1 {
			n = 1
		}
		// octopurs calls ReleaseMemory() (~3 MiB live) right before spawning backends,
		// so children can share ~60% of host/cgroup RAM split across parallel jobs.
		perChild := (mem * 60 / 100) / n
		if mem < 1024<<20 {
			minTiny := (mem / 2) / n
			if perChild < minTiny {
				perChild = minTiny
			}
		} else if perChild < 384<<20 {
			perChild = 384 << 20
		}
		if perChild > 12<<30 {
			perChild = 12 << 30
		}
		if !hasKey("GOMEMLIMIT") {
			mib := perChild / (1 << 20)
			if mib < 128 {
				mib = 128
			}
			added = append(added, KeyVal{K: "GOMEMLIMIT", V: fmt.Sprintf("%dMiB", mib)})
		}
		if !hasKey("GOGC") && mem < 16<<30 {
			// With GOMEMLIMIT already bounding peak RSS, GOGC=200 avoids excessive GC cycles
			// during large single-child compiles (e.g. 2700-module shared JS pools on 8 GiB VPS).
			if perChild >= 2<<30 {
				added = append(added, KeyVal{K: "GOGC", V: "200"})
			} else {
				added = append(added, KeyVal{K: "GOGC", V: "100"})
			}
		}
	}
	if len(added) == 0 {
		return extraEnv
	}
	out := make([]KeyVal, 0, len(extraEnv)+len(added))
	out = append(out, extraEnv...)
	out = append(out, added...)
	return out
}

func RunCommand(cmd string, args []string, workDir string) ExecResult {
	return RunCommandWithEnv(cmd, args, workDir, childBackendMemEnv(1, nil))
}

func RunCommandsParallel(cmds []ParCmd) []ParResult {
	results := make([]ParResult, len(cmds))
	parCount := maxParallelBackends(len(cmds))
	sem := make(chan struct{}, parCount)
	var wg sync.WaitGroup
	for i, item := range cmds {
		wg.Add(1)
		go func(idx int, pc ParCmd) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			res := RunCommandWithEnv(pc.Cmd, pc.Args, pc.WorkDir, childBackendMemEnv(parCount, pc.Env))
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

func RunCommandsAndHashParallel(cmds []ParCmd, hashJobs []HashJob) ParBuildAndHashResult {
	results := make([]ParResult, len(cmds))
	hashes := make([]HashWriteResult, len(hashJobs))
	parCount := maxParallelBackends(len(cmds))
	sem := make(chan struct{}, parCount)
	var wg sync.WaitGroup
	for i, item := range cmds {
		wg.Add(1)
		go func(idx int, pc ParCmd) {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			res := RunCommandWithEnv(pc.Cmd, pc.Args, pc.WorkDir, childBackendMemEnv(parCount, pc.Env))
			results[idx] = ParResult{
				Name:   pc.Name,
				Code:   res.Code,
				Stdout: res.Stdout,
				Stderr: res.Stderr,
			}
		}(i, item)
	}
	for i, job := range hashJobs {
		wg.Add(1)
		go func(idx int, hj HashJob) {
			defer wg.Done()
			h := HashTargetSlice(hj.CoreDir, hj.SliceKey, hj.ExtraFiles)
			hashes[idx] = HashWriteResult{
				HashPath: hj.HashPath,
				Hash:     h,
			}
		}(i, job)
	}
	wg.Wait()
	return ParBuildAndHashResult{
		Results:    results,
		HashWrites: hashes,
	}
}

func dialOctoUri(uri string, timeout time.Duration) (net.Conn, error) {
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

func writeOctoFrame(w io.Writer, reqId uint32, opId uint16, flags uint8, status uint8, payload []byte) error {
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

func readOctoFrame(r io.Reader) (reqId uint32, opId uint16, flags uint8, status uint8, payload []byte, err error) {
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
	copy(hs[0:4], "OCTO")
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
	if string(hdr[0:4]) != "OCTO" || hdr[4] != 1 {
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
	conn, err := dialOctoUri(uri, timeout)
	if err != nil {
		return "", err
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(timeout))

	if err := doClientHandshake(conn, schemaHash); err != nil {
		return "", err
	}
	if err := writeOctoFrame(conn, 1, 0, 0, 0, nil); err != nil {
		return "", err
	}
	_, _, _, status, payload, err := readOctoFrame(conn)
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
		runDir = os.Getenv("OCTO_RUN_DIR")
		if runDir == "" {
			runDir = "/tmp/octopurs"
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

func (pp *poolProxy) forwardForget(opId uint16, flags uint8, payload []byte) {
	n := uint64(len(pp.slots))
	startIdx := atomic.AddUint64(&pp.rr, 1) - 1
	deadline := time.Now().Add(3 * time.Second)
	for attempt := uint64(0); time.Now().Before(deadline); attempt++ {
		slot := pp.slots[(startIdx+attempt)%n]
		slot.mu.Lock()
		if slot.conn == nil {
			c, err := dialOctoUri(slot.uri, 2*time.Second)
			if err != nil {
				slot.mu.Unlock()
				time.Sleep(25 * time.Millisecond)
				continue
			}
			if err := doClientHandshake(c, pp.schemaHash); err != nil {
				_ = c.Close()
				slot.mu.Unlock()
				time.Sleep(25 * time.Millisecond)
				continue
			}
			slot.conn = c
		}
		err := writeOctoFrame(slot.conn, 1, opId, flags, 0, payload)
		if err != nil {
			_ = slot.conn.Close()
			slot.conn = nil
			slot.mu.Unlock()
			time.Sleep(25 * time.Millisecond)
			continue
		}
		slot.mu.Unlock()
		return
	}
}

// forwardStreamOrUnary forwards a request to a healthy backend pool slot,
// transparently retrying another slot if a worker dies before emitting any frame,
// and streaming all chunk (flags=1) frames through until a terminal frame arrives.
func (pp *poolProxy) forwardStreamOrUnary(
	opId uint16,
	flags uint8,
	payload []byte,
	cancelled *atomic.Bool,
	sendFrame func(fl uint8, st uint8, body []byte) error,
) {
	n := uint64(len(pp.slots))
	startIdx := atomic.AddUint64(&pp.rr, 1) - 1
	var lastErr error
	deadline := time.Now().Add(5 * time.Second)
	for attempt := uint64(0); time.Now().Before(deadline); attempt++ {
		if cancelled.Load() {
			return
		}
		slot := pp.slots[(startIdx+attempt)%n]
		slot.mu.Lock()
		if slot.conn == nil {
			c, err := dialOctoUri(slot.uri, 2*time.Second)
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
		if err := writeOctoFrame(slot.conn, 1, opId, flags, 0, payload); err != nil {
			_ = slot.conn.Close()
			slot.conn = nil
			slot.mu.Unlock()
			lastErr = err
			time.Sleep(25 * time.Millisecond)
			continue
		}
		forwardedChunks := 0
		failedBeforeChunk := false
		for {
			_, _, rflags, st, body, rerr := readOctoFrame(slot.conn)
			if rerr != nil {
				_ = slot.conn.Close()
				slot.conn = nil
				slot.mu.Unlock()
				if forwardedChunks == 0 {
					lastErr = rerr
					failedBeforeChunk = true
					break
				}
				if !cancelled.Load() {
					_ = sendFrame(3, 1, []byte("octopurs pool worker terminated mid-stream: "+rerr.Error()))
				}
				return
			}
			if rflags == 1 && st == 0 {
				forwardedChunks++
				if cancelled.Load() {
					// Client cancelled mid-stream; close backend socket so remaining chunks never poison slot
					_ = slot.conn.Close()
					slot.conn = nil
					slot.mu.Unlock()
					return
				}
				if werr := sendFrame(1, 0, body); werr != nil {
					_ = slot.conn.Close()
					slot.conn = nil
					slot.mu.Unlock()
					return
				}
				continue
			}
			// Terminal frame (unary reply flags=0, stream end flags=2, error flags=3 or st!=0)
			slot.mu.Unlock()
			if !cancelled.Load() {
				_ = sendFrame(rflags, st, body)
			}
			return
		}
		if failedBeforeChunk {
			time.Sleep(25 * time.Millisecond)
			continue
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no healthy pool worker available")
	}
	if !cancelled.Load() {
		_ = sendFrame(0, 1, []byte("octopurs pool error: "+lastErr.Error()))
	}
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
			var activeMu sync.Mutex
			activeCancels := map[uint32]*atomic.Bool{}
			defer func() {
				activeMu.Lock()
				for _, fl := range activeCancels {
					fl.Store(true)
				}
				activeMu.Unlock()
			}()
			for {
				reqId, opId, flags, _, payload, rerr := readOctoFrame(conn)
				if rerr != nil {
					return
				}
				baseFlags := flags &^ 0x40
				if baseFlags == 4 {
					// CANCEL: mark request cancelled without forwarding as a new request
					activeMu.Lock()
					if fl, ok := activeCancels[reqId]; ok {
						fl.Store(true)
					}
					activeMu.Unlock()
					continue
				}
				if baseFlags == 5 {
					// STREAM_CREDIT: sync PHP workers do not wait on credits; ignore cleanly
					continue
				}
				if baseFlags == 7 {
					// SHM negotiate: PHP pool is UDS-only
					writeMu.Lock()
					_ = writeOctoFrame(conn, 0, 0, 7, 1, []byte("uds-only"))
					writeMu.Unlock()
					continue
				}
				if baseFlags == 6 {
					// Fire-and-forget: forward without waiting for a reply frame (preserve 0x40 trace flag)
					go pp.forwardForget(opId, flags, payload)
					continue
				}
				cancelFlag := &atomic.Bool{}
				activeMu.Lock()
				activeCancels[reqId] = cancelFlag
				activeMu.Unlock()
				go func(rid uint32, oid uint16, fl uint8, body []byte, cflag *atomic.Bool) {
					defer func() {
						activeMu.Lock()
						delete(activeCancels, rid)
						activeMu.Unlock()
					}()
					pp.forwardStreamOrUnary(oid, fl, body, cflag, func(rfl uint8, st uint8, out []byte) error {
						writeMu.Lock()
						werr := writeOctoFrame(conn, rid, oid, rfl, st, out)
						writeMu.Unlock()
						return werr
					})
				}(reqId, opId, flags, payload, cancelFlag)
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
	slot   string
	mu     sync.Mutex
	cmd    *exec.Cmd
}

func (mw *managedWorker) pid() int {
	mw.mu.Lock()
	c := mw.cmd
	mw.mu.Unlock()
	if c == nil || c.Process == nil {
		return 0
	}
	return c.Process.Pid
}

func readProcessRssBytes(pid int) int64 {
	if pid <= 0 {
		return 0
	}
	if runtime.GOOS == "linux" {
		if raw, err := os.ReadFile(fmt.Sprintf("/proc/%d/statm", pid)); err == nil {
			fields := strings.Fields(string(raw))
			if len(fields) >= 2 {
				if pages, perr := strconv.ParseInt(fields[1], 10, 64); perr == nil && pages > 0 {
					return pages * int64(os.Getpagesize())
				}
			}
		}
		return 0
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ps", "-o", "rss=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0
	}
	kb, perr := strconv.ParseInt(strings.TrimSpace(string(out)), 10, 64)
	if perr != nil || kb <= 0 {
		return 0
	}
	return kb * 1024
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
	terminateProcess(c.Process)
	done := make(chan struct{})
	go func() {
		// Wait briefly for process exit; Wait() may already be owned by monitor goroutine,
		// so poll Signal(0) instead of double-Wait.
		deadline := time.Now().Add(waitDur)
		for time.Now().Before(deadline) {
			if !processAlive(c.Process) {
				close(done)
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		close(done)
	}()
	<-done
	if processAlive(c.Process) {
		_ = c.Process.Kill()
	}
}

func Supervise(sockDir string, healthzAddr string, shutdownGraceMs int64, sharedEnv []EnvPair, workers []WorkerSpec, passArgs []string) int64 {
	graceDur := resolveShutdownGrace(shutdownGraceMs, 0)
	if sockDir == "" {
		sockDir = os.Getenv("OCTO_RUN_DIR")
		if sockDir == "" {
			sockDir = "/tmp/octopurs"
		}
	}
	if err := os.MkdirAll(sockDir, 0o700); err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs] failed to create run dir %s: %v\n", sockDir, err)
		return 1
	}

	manifestPath := filepath.Join(sockDir, "manifest.json")
	defer func() {
		_ = os.Remove(manifestPath)
	}()

	baseEnv := os.Environ()
	baseEnv = append(baseEnv, "OCTO_RUN_DIR="+sockDir)
	schemaHash := ""
	for _, kv := range sharedEnv {
		baseEnv = append(baseEnv, kv.Key+"="+kv.Value)
		if kv.Key == "OCTO_SCHEMA_HASH" {
			schemaHash = kv.Value
		}
	}
	pushRelaySock := filepath.Join(sockDir, "push-gateway.sock")
	baseEnv = append(baseEnv, "OCTO_PUSH_ADDR=unix://"+pushRelaySock)

	effectiveHealthz := healthzAddr
	if effectiveHealthz == "" {
		effectiveHealthz = os.Getenv("OCTO_HEALTHZ_ADDR")
	}

	type rpcMetricKey struct {
		from string
		to   string
		opId string
	}
	rpcBuckets := []float64{0.0001, 0.0005, 0.001, 0.005, 0.01, 0.05, 0.1, 0.5, 1.0}
	type rpcMetricEntry struct {
		okCount  int64
		errCount int64
		sumSec   float64
		total    int64
		buckets  [9]int64
	}
	var rpcMetricsMu sync.Mutex
	rpcMetrics := map[rpcMetricKey]*rpcMetricEntry{}
	var metricsUdpConn *net.UDPConn

	if effectiveHealthz != "" {
		if udpLn, uerr := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0}); uerr == nil {
			metricsUdpConn = udpLn
			baseEnv = append(baseEnv, "OCTO_METRICS_UDP="+udpLn.LocalAddr().String())
			go func() {
				buf := make([]byte, 2048)
				for {
					n, _, rerr := udpLn.ReadFromUDP(buf)
					if rerr != nil {
						return
					}
					for _, rawLine := range strings.Split(strings.TrimSpace(string(buf[:n])), "\n") {
						fields := strings.Fields(rawLine)
						if len(fields) < 5 {
							continue
						}
						ms, perr := strconv.ParseFloat(fields[4], 64)
						if perr != nil || ms < 0 {
							continue
						}
						sec := ms / 1000.0
						key := rpcMetricKey{from: fields[0], to: fields[1], opId: fields[2]}
						rpcMetricsMu.Lock()
						ent := rpcMetrics[key]
						if ent == nil {
							ent = &rpcMetricEntry{}
							rpcMetrics[key] = ent
						}
						if fields[3] == "ok" {
							ent.okCount++
						} else {
							ent.errCount++
						}
						ent.total++
						ent.sumSec += sec
						for i, bound := range rpcBuckets {
							if sec <= bound {
								ent.buckets[i]++
							}
						}
						rpcMetricsMu.Unlock()
					}
				}
			}()
		}
	}

	var logMu sync.Mutex
	var managed []*managedWorker
	var managedMu sync.Mutex
	var proxies []*poolProxy
	var streamWg sync.WaitGroup
	var monitorWg sync.WaitGroup
	var managedSocksMu sync.Mutex
	var managedSockPaths []string
	recordSockPath := func(uri string) {
		if strings.HasPrefix(uri, "unix://") {
			p := strings.TrimPrefix(uri, "unix://")
			if p != "" {
				managedSocksMu.Lock()
				managedSockPaths = append(managedSockPaths, p)
				managedSocksMu.Unlock()
			}
		}
	}
	recordSockPath("unix://" + pushRelaySock)
	var shuttingDown atomic.Bool
	var crashLoopFailed atomic.Bool
	var ready atomic.Bool
	var spawnMu sync.Mutex
	var stopAllOnce sync.Once
	shutdownCh := make(chan struct{})
	crashStopCh := make(chan struct{}, 1)

	var healthzSrv *http.Server
	var orchMu sync.Mutex
	var orchProc *exec.Cmd

	var restartsMu sync.Mutex
	workerRestarts := map[string]int64{}
	workerRecycles := map[string]int64{}
	supervisorStart := time.Now()

	var manifestWorkersMu sync.Mutex
	var manifestWorkers []runManifestWorker
	var expectedTargets []string
	for _, w := range workers {
		if !w.IsOrchestrator {
			expectedTargets = append(expectedTargets, w.Target)
		}
	}

	// Start optional HTTP /healthz and Prometheus /metrics immediately so probes
	// receive `503 {"status":"starting"}` while workers warm up, and transition to
	// `200 {"status":"ok"}` only once every worker passes ping readiness and the
	// orchestrator is running.
	if effectiveHealthz != "" {
		mux := http.NewServeMux()
		mux.HandleFunc("/healthz", func(rw http.ResponseWriter, _ *http.Request) {
			if crashLoopFailed.Load() || shuttingDown.Load() {
				rw.Header().Set("Content-Type", "application/json")
				rw.WriteHeader(http.StatusServiceUnavailable)
				_, _ = rw.Write([]byte(`{"status":"unhealthy","reason":"shutting_down_or_crash_loop"}`))
				return
			}
			manifestWorkersMu.Lock()
			mwSnap := append([]runManifestWorker(nil), manifestWorkers...)
			manifestWorkersMu.Unlock()

			if !ready.Load() {
				readySet := map[string]bool{}
				for _, mw := range mwSnap {
					readySet[mw.Target] = true
				}
				statusMap := map[string]string{}
				for _, t := range expectedTargets {
					if readySet[t] {
						statusMap[t] = "ok"
					} else {
						statusMap[t] = "starting"
					}
				}
				rw.Header().Set("Content-Type", "application/json")
				rw.WriteHeader(http.StatusServiceUnavailable)
				_ = json.NewEncoder(rw).Encode(map[string]any{
					"status":  "starting",
					"workers": statusMap,
				})
				return
			}

			statusMap := map[string]string{}
			allOk := true
			for _, mw := range mwSnap {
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
		mux.HandleFunc("/metrics", func(rw http.ResponseWriter, _ *http.Request) {
			rw.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
			uptime := time.Since(supervisorStart).Seconds()
			healthyVal := 1
			if !ready.Load() || crashLoopFailed.Load() || shuttingDown.Load() {
				healthyVal = 0
			}
			manifestWorkersMu.Lock()
			mwSnap := append([]runManifestWorker(nil), manifestWorkers...)
			manifestWorkersMu.Unlock()

			var sb strings.Builder
			sb.WriteString("# HELP octopurs_uptime_seconds Supervisor uptime in seconds.\n")
			sb.WriteString("# TYPE octopurs_uptime_seconds gauge\n")
			fmt.Fprintf(&sb, "octopurs_uptime_seconds %.3f\n", uptime)
			sb.WriteString("# HELP octopurs_supervisor_healthy Whether the supervisor is healthy (1) or unhealthy (0).\n")
			sb.WriteString("# TYPE octopurs_supervisor_healthy gauge\n")
			fmt.Fprintf(&sb, "octopurs_supervisor_healthy %d\n", healthyVal)
			sb.WriteString("# HELP octopurs_worker_up Whether a supervised worker responds to op_id=0 ping (1) or not (0).\n")
			sb.WriteString("# TYPE octopurs_worker_up gauge\n")
			for _, mw := range mwSnap {
				up := 0
				if body, err := probePingOnce(mw.Uri, schemaHash, 1*time.Second); err == nil && body == "pong" {
					up = 1
				}
				fmt.Fprintf(&sb, "octopurs_worker_up{target=%q} %d\n", mw.Target, up)
			}
			sb.WriteString("# HELP octopurs_worker_restarts_total Total worker respawns (crashes and recycles).\n")
			sb.WriteString("# TYPE octopurs_worker_restarts_total counter\n")
			restartsMu.Lock()
			seenTargets := map[string]bool{}
			for _, mw := range mwSnap {
				seenTargets[mw.Target] = true
				fmt.Fprintf(&sb, "octopurs_worker_restarts_total{target=%q} %d\n", mw.Target, workerRestarts[mw.Target])
			}
			for tgt, cnt := range workerRestarts {
				if !seenTargets[tgt] {
					fmt.Fprintf(&sb, "octopurs_worker_restarts_total{target=%q} %d\n", tgt, cnt)
				}
			}
			sb.WriteString("# HELP octopurs_worker_recycles_total Planned graceful worker recycles (max_requests or max_memory_mb).\n")
			sb.WriteString("# TYPE octopurs_worker_recycles_total counter\n")
			seenRec := map[string]bool{}
			for _, mw := range mwSnap {
				seenRec[mw.Target] = true
				fmt.Fprintf(&sb, "octopurs_worker_recycles_total{target=%q} %d\n", mw.Target, workerRecycles[mw.Target])
			}
			for tgt, cnt := range workerRecycles {
				if !seenRec[tgt] {
					fmt.Fprintf(&sb, "octopurs_worker_recycles_total{target=%q} %d\n", tgt, cnt)
				}
			}
			restartsMu.Unlock()
			managedMu.Lock()
			liveManaged := append([]*managedWorker(nil), managed...)
			managedMu.Unlock()
			if len(liveManaged) > 0 {
				sb.WriteString("# HELP octopurs_worker_rss_bytes Current resident set size (RSS) memory in bytes per supervised worker.\n")
				sb.WriteString("# TYPE octopurs_worker_rss_bytes gauge\n")
				for _, lw := range liveManaged {
					if rss := readProcessRssBytes(lw.pid()); rss > 0 {
						slotLbl := lw.slot
						if slotLbl == "" {
							slotLbl = "0"
						}
						fmt.Fprintf(&sb, "octopurs_worker_rss_bytes{target=%q,slot=%q} %d\n", lw.target, slotLbl, rss)
					}
				}
			}
			rpcMetricsMu.Lock()
			if len(rpcMetrics) > 0 {
				keys := make([]rpcMetricKey, 0, len(rpcMetrics))
				for k := range rpcMetrics {
					keys = append(keys, k)
				}
				sort.Slice(keys, func(i, j int) bool {
					if keys[i].from != keys[j].from {
						return keys[i].from < keys[j].from
					}
					if keys[i].to != keys[j].to {
						return keys[i].to < keys[j].to
					}
					return keys[i].opId < keys[j].opId
				})
				sb.WriteString("# HELP octopurs_rpc_requests_total Total internal IPC RPC requests by endpoint and status.\n")
				sb.WriteString("# TYPE octopurs_rpc_requests_total counter\n")
				for _, k := range keys {
					ent := rpcMetrics[k]
					if ent.okCount > 0 {
						fmt.Fprintf(&sb, "octopurs_rpc_requests_total{from=%q,to=%q,op_id=%q,status=\"ok\"} %d\n", k.from, k.to, k.opId, ent.okCount)
					}
					if ent.errCount > 0 {
						fmt.Fprintf(&sb, "octopurs_rpc_requests_total{from=%q,to=%q,op_id=%q,status=\"error\"} %d\n", k.from, k.to, k.opId, ent.errCount)
					}
				}
				sb.WriteString("# HELP octopurs_rpc_duration_seconds Internal IPC RPC latency distribution in seconds.\n")
				sb.WriteString("# TYPE octopurs_rpc_duration_seconds histogram\n")
				for _, k := range keys {
					ent := rpcMetrics[k]
					for i, bound := range rpcBuckets {
						fmt.Fprintf(&sb, "octopurs_rpc_duration_seconds_bucket{from=%q,to=%q,op_id=%q,le=\"%g\"} %d\n", k.from, k.to, k.opId, bound, ent.buckets[i])
					}
					fmt.Fprintf(&sb, "octopurs_rpc_duration_seconds_bucket{from=%q,to=%q,op_id=%q,le=\"+Inf\"} %d\n", k.from, k.to, k.opId, ent.total)
					fmt.Fprintf(&sb, "octopurs_rpc_duration_seconds_sum{from=%q,to=%q,op_id=%q} %.6f\n", k.from, k.to, k.opId, ent.sumSec)
					fmt.Fprintf(&sb, "octopurs_rpc_duration_seconds_count{from=%q,to=%q,op_id=%q} %d\n", k.from, k.to, k.opId, ent.total)
				}
			}
			rpcMetricsMu.Unlock()
			rw.WriteHeader(http.StatusOK)
			_, _ = io.WriteString(rw, sb.String())
		})
		healthzSrv = &http.Server{Addr: effectiveHealthz, Handler: mux}
		if hl, herr := net.Listen("tcp", effectiveHealthz); herr == nil {
			go func() {
				_ = healthzSrv.Serve(hl)
			}()
		} else {
			go func() {
				_ = healthzSrv.ListenAndServe()
			}()
		}
	}

	// Reverse-topological graceful shutdown:
	// 1. Mark shuttingDown=true so /healthz immediately returns 503 while traffic drains.
	// 2. Send SIGTERM to the orchestrator/gateway FIRST and wait up to `graceDur` while
	//    downstream workers and pool proxies remain UP to finish in-flight IPC calls.
	// 3. After the orchestrator exits (or graceDur expires), stop downstream workers
	//    in reverse topological order so Octo.Resource shutdown hooks flush cleanly.
	stopAll := func() {
		stopAllOnce.Do(func() {
			shuttingDown.Store(true)
			close(shutdownCh)
			orchMu.Lock()
			oc := orchProc
			orchMu.Unlock()
			if oc != nil && oc.Process != nil {
				terminateProcess(oc.Process)
				deadline := time.Now().Add(graceDur)
				for time.Now().Before(deadline) {
					if !processAlive(oc.Process) {
						break
					}
					time.Sleep(20 * time.Millisecond)
				}
				if processAlive(oc.Process) {
					_ = oc.Process.Kill()
				}
			}
			for _, p := range proxies {
				p.Close()
			}
			workerGrace := graceDur
			if workerGrace > 5*time.Second {
				workerGrace = 5 * time.Second
			}
			if workerGrace < 500*time.Millisecond {
				workerGrace = 500 * time.Millisecond
			}
			// Wait for any in-flight monitor respawn to observe shuttingDown and exit before killing workers.
			spawnMu.Lock()
			managedMu.Lock()
			list := append([]*managedWorker(nil), managed...)
			managedMu.Unlock()
			spawnMu.Unlock()
			for i := len(list) - 1; i >= 0; i-- {
				list[i].stopGraceful(workerGrace)
			}
			if healthzSrv != nil {
				ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
				_ = healthzSrv.Shutdown(ctx)
				cancel()
			}
			if metricsUdpConn != nil {
				_ = metricsUdpConn.Close()
			}
			managedSocksMu.Lock()
			sockSnap := append([]string(nil), managedSockPaths...)
			managedSocksMu.Unlock()
			for _, sp := range sockSnap {
				_ = os.Remove(sp)
			}
			cleanupOrphanAutoShm(sockDir)
		})
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	go func() {
		<-sigCh
		stopAll()
	}()

	spawnOne := func(targetLabel string, w WorkerSpec, listenUri string) (*exec.Cmd, error) {
		cmd := exec.Command(resolveRuntimeCommand(w.Command), w.Args...)
		env := append([]string(nil), baseEnv...)
		env = append(env, "OCTO_SELF="+w.Target)
		env = appendDotNetWorkerEnv(env, w.Target)
		if listenUri != "" {
			env = append(env, "OCTO_LISTEN="+listenUri)
		}
		if w.MaxRequests > 0 {
			env = append(env, "OCTO_MAX_REQUESTS="+strconv.FormatInt(w.MaxRequests, 10))
		}
		if w.MaxMemoryMb > 0 {
			env = append(env, "OCTO_MAX_MEMORY_MB="+strconv.FormatInt(w.MaxMemoryMb, 10))
		}
		cmd.Env = env

		stdoutPipe, stderrPipe, err := startWithOwnedPipes(cmd)
		if err != nil {
			return nil, err
		}

		streamWg.Add(2)
		go func(t string, r *os.File) {
			defer streamWg.Done()
			defer r.Close()
			streamPrefixed(r, os.Stdout, t, &logMu)
		}(targetLabel, stdoutPipe)
		go func(t string, r *os.File) {
			defer streamWg.Done()
			defer r.Close()
			streamPrefixed(r, os.Stderr, t, &logMu)
		}(targetLabel, stderrPipe)

		return cmd, nil
	}

	monitorLoop := func(mw *managedWorker, label string, spec WorkerSpec, listenUri string, initial *exec.Cmd) {
		defer monitorWg.Done()
		cur := initial
		var crashTimes []time.Time
		backoff := 100 * time.Millisecond

		for {
			err := cur.Wait()
			if shuttingDown.Load() {
				return
			}
			restartsMu.Lock()
			workerRestarts[spec.Target]++
			if err == nil {
				workerRecycles[spec.Target]++
			}
			restartsMu.Unlock()
			if err == nil {
				// Clean exit (e.g. PHP/Python/JS OCTO_MAX_REQUESTS or OCTO_MAX_MEMORY_MB recycle): fast respawn
				backoff = 100 * time.Millisecond
				select {
				case <-time.After(15 * time.Millisecond):
				case <-shutdownCh:
					return
				}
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
					fmt.Fprintf(os.Stderr, "[octopurs] crash-loop detected on worker %s (%d crashes in 30s); marking unhealthy\n", label, len(crashTimes))
					crashLoopFailed.Store(true)
					select {
					case crashStopCh <- struct{}{}:
					default:
					}
					go stopAll()
					return
				}
				fmt.Fprintf(os.Stderr, "[octopurs] worker %s exited unexpectedly (%v); restarting in %v\n", label, err, backoff)
				select {
				case <-time.After(backoff):
				case <-shutdownCh:
					return
				}
				if backoff < 2*time.Second {
					backoff *= 2
				}
			}
			spawnMu.Lock()
			if shuttingDown.Load() {
				spawnMu.Unlock()
				return
			}
			next, rerr := spawnOne(label, spec, listenUri)
			if rerr != nil {
				spawnMu.Unlock()
				fmt.Fprintf(os.Stderr, "[octopurs] respawn %s failed: %v\n", label, rerr)
				select {
				case <-time.After(backoff):
				case <-shutdownCh:
					return
				}
				continue
			}
			mw.setCmd(next)
			spawnMu.Unlock()
			cur = next
		}
	}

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
				recordSockPath(slotUri)
				label := fmt.Sprintf("%s#%d", w.Target, slot)
				cmd, err := spawnOne(label, w, slotUri)
				if err != nil {
					fmt.Fprintf(os.Stderr, "[octopurs] failed to start pool worker %s: %v\n", label, err)
					stopAll()
					monitorWg.Wait()
					return 1
				}
				mw := &managedWorker{target: w.Target, slot: strconv.FormatInt(slot, 10), cmd: cmd}
				managedMu.Lock()
				managed = append(managed, mw)
				managedMu.Unlock()
				monitorWg.Add(1)
				go monitorLoop(mw, label, w, slotUri, cmd)

				if err := waitForReady(slotUri, schemaHash, 10*time.Second); err != nil {
					fmt.Fprintf(os.Stderr, "[octopurs] pool worker %s failed active ping readiness: %v\n", label, err)
					stopAll()
					monitorWg.Wait()
					return 1
				}
				backendUris = append(backendUris, slotUri)
			}
			pp, err := startPoolProxy(frontPath, backendUris, schemaHash)
			if err != nil {
				fmt.Fprintf(os.Stderr, "[octopurs] failed to start pool proxy for %s: %v\n", w.Target, err)
				stopAll()
				monitorWg.Wait()
				return 1
			}
			proxies = append(proxies, pp)
			if err := waitForReady(frontUri, schemaHash, 5*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[octopurs] pool proxy %s failed readiness: %v\n", w.Target, err)
				stopAll()
				monitorWg.Wait()
				return 1
			}
			manifestWorkersMu.Lock()
			manifestWorkers = append(manifestWorkers, runManifestWorker{Target: w.Target, Uri: frontUri})
			manifestWorkersMu.Unlock()
			continue
		}

		recordSockPath(frontUri)
		cmd, err := spawnOne(w.Target, w, frontUri)
		if err != nil {
			fmt.Fprintf(os.Stderr, "[octopurs] failed to start worker %s (%s): %v\n", w.Target, w.Command, err)
			stopAll()
			monitorWg.Wait()
			return 1
		}
		mw := &managedWorker{target: w.Target, slot: "0", cmd: cmd}
		managedMu.Lock()
		managed = append(managed, mw)
		managedMu.Unlock()
		monitorWg.Add(1)
		go monitorLoop(mw, w.Target, w, frontUri, cmd)

		if frontUri != "" {
			if err := waitForReady(frontUri, schemaHash, 10*time.Second); err != nil {
				fmt.Fprintf(os.Stderr, "[octopurs] worker %s failed active ping readiness: %v\n", w.Target, err)
				stopAll()
				monitorWg.Wait()
				return 1
			}
			manifestWorkersMu.Lock()
			manifestWorkers = append(manifestWorkers, runManifestWorker{Target: w.Target, Uri: frontUri})
			manifestWorkersMu.Unlock()
		}
	}

	if orchSpec == nil {
		fmt.Fprintln(os.Stderr, "[octopurs] no orchestrator spec found")
		stopAll()
		return 1
	}

	orchFullArgs := append(append([]string(nil), orchSpec.Args...), passArgs...)
	orchCmd := exec.Command(resolveRuntimeCommand(orchSpec.Command), orchFullArgs...)
	orchEnv := append([]string(nil), baseEnv...)
	orchEnv = append(orchEnv, "OCTO_SELF="+orchSpec.Target)
	orchEnv = appendDotNetWorkerEnv(orchEnv, orchSpec.Target)
	orchEnv = append(orchEnv, "OCTO_PUSH_LISTEN=unix://"+pushRelaySock)
	if orchSpec.ListenSock != "" {
		if strings.HasPrefix(orchSpec.ListenSock, "tcp://") || strings.HasPrefix(orchSpec.ListenSock, "unix://") {
			orchEnv = append(orchEnv, "OCTO_LISTEN="+orchSpec.ListenSock)
		} else {
			orchEnv = append(orchEnv, "OCTO_LISTEN=unix://"+orchSpec.ListenSock)
		}
	}
	orchCmd.Env = orchEnv
	orchCmd.Stdin = os.Stdin

	orchOut, orchErr, err := startWithOwnedPipes(orchCmd)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs] failed to start orchestrator %s: %v\n", orchSpec.Target, err)
		stopAll()
		return 1
	}
	orchMu.Lock()
	orchProc = orchCmd
	orchMu.Unlock()

	// All workers have passed active op_id=0 ping readiness and the orchestrator has started.
	// Atomically publish manifest.json (for `octopurs healthcheck`) and flip /healthz to 200 OK.
	manifestWorkersMu.Lock()
	mwFinal := append([]runManifestWorker(nil), manifestWorkers...)
	manifestWorkersMu.Unlock()
	if mBytes, err := json.MarshalIndent(runManifest{SchemaHash: schemaHash, Workers: mwFinal}, "", "  "); err == nil {
		tmpManifest := manifestPath + ".tmp"
		if os.WriteFile(tmpManifest, mBytes, 0o644) == nil {
			_ = os.Rename(tmpManifest, manifestPath)
		}
	}
	ready.Store(true)

	var orchWg sync.WaitGroup
	orchWg.Add(2)
	go func() {
		defer orchWg.Done()
		defer orchOut.Close()
		streamPrefixed(orchOut, os.Stdout, "", &logMu)
	}()
	go func() {
		defer orchWg.Done()
		defer orchErr.Close()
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
			terminateProcess(orchCmd.Process)
		}
		orchErrRes = <-orchDone
	}

	orchWg.Wait()
	stopAll()
	monitorWg.Wait()
	streamWg.Wait()
	managedSocksMu.Lock()
	for _, sp := range managedSockPaths {
		_ = os.Remove(sp)
	}
	managedSocksMu.Unlock()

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

// ServeBuiltManifest runs a pre-built `build-manifest.json` directly in PID 1
// with zero compiler dependencies. Supports both self-contained `.octopurs/dist/` layout
// (`<dir>/build-manifest.json`) and project layout (`<dir>/.octopurs/build-manifest.json`).
func ServeBuiltManifest(projectDir string, buildDir string, runDirOverride string, healthzOverride string, startupOverride string, shutdownGraceOverride int64, passArgs []string) int64 {
	mPath, isDistLayout, resolvedBuildDir := findBuildManifestPath(projectDir, buildDir)
	raw, err := os.ReadFile(mPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs] cannot read %s (run 'octopurs build' first): %v\n", mPath, err)
		return 1
	}
	var bm buildManifest
	if err := json.Unmarshal(raw, &bm); err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs] invalid build manifest %s: %v\n", mPath, err)
		return 1
	}

	if resolveStartupMode(startupOverride, bm.Startup, "eager") == "lazy" {
		return ServeCliManifest(projectDir, buildDir, "lazy", shutdownGraceOverride, passArgs)
	}

	runDir := runDirOverride
	if runDir == "" {
		runDir = os.Getenv("OCTO_RUN_DIR")
	}
	if runDir == "" {
		runDir = "/tmp/octopurs"
	}
	healthz := healthzOverride
	if healthz == "" {
		healthz = bm.HealthzAddr
	}

	traceVal := "0"
	if bm.Trace {
		traceVal = "1"
	}
	if envTrace := os.Getenv("OCTO_TRACE"); envTrace != "" {
		traceVal = envTrace
	}

	httpAddr := os.Getenv("OCTO_HTTP_ADDR")
	if httpAddr == "" {
		httpAddr = bm.HttpAddr
	}
	staticDir := os.Getenv("OCTO_STATIC_DIR")
	if staticDir == "" {
		if isDistLayout {
			staticDir = filepath.Join(projectDir, "public")
		} else {
			staticDir = filepath.Join(resolvedBuildDir, "public")
		}
	}

	var envPairs []EnvPair
	envPairs = append(envPairs, EnvPair{Key: "OCTO_SCHEMA_HASH", Value: bm.SchemaHash})
	envPairs = append(envPairs, EnvPair{Key: "OCTO_TRACE", Value: traceVal})
	if httpAddr != "" {
		envPairs = append(envPairs, EnvPair{Key: "OCTO_HTTP_ADDR", Value: httpAddr})
	}
	pushBroker := os.Getenv("OCTO_PUSH_BROKER")
	if pushBroker == "" {
		pushBroker = bm.PushBroker
	}
	if pushBroker != "" {
		envPairs = append(envPairs, EnvPair{Key: "OCTO_PUSH_BROKER", Value: pushBroker})
	}
	envPairs = append(envPairs, EnvPair{Key: "OCTO_STATIC_DIR", Value: staticDir})
	envPairs = appendNodePathEnv(envPairs, projectDir, bm.NodeModulesDir)
	envPairs = appendBundleGemfileEnv(envPairs, projectDir, bm.Gemfile)

	resolvedWorkers := resolveManifestWorkers(projectDir, bm.Workers)
	for i := range resolvedWorkers {
		rw := &resolvedWorkers[i]
		if rw.ListenSock != "" && !strings.HasPrefix(rw.ListenSock, "tcp://") {
			rw.ListenSock = filepath.Join(runDir, rw.Target+".sock")
			envPairs = append(envPairs, EnvPair{
				Key:   "OCTO_ADDR_" + strings.ToUpper(rw.Target),
				Value: "unix://" + rw.ListenSock,
			})
		}
	}
	effectiveGraceMs := bm.ShutdownGraceMs
	if shutdownGraceOverride > 0 {
		effectiveGraceMs = shutdownGraceOverride
	}
	return Supervise(runDir, healthz, effectiveGraceMs, envPairs, resolvedWorkers, passArgs)
}

// ProjectUsesAff scans src/**/*.purs and test/**/*.purs for `Octo.Aff` or `Effect.Aff` imports.
func ProjectUsesAff(projectDir string) bool {
	found := false
	for _, sub := range []string{"src", "test"} {
		root := filepath.Join(projectDir, sub)
		_ = filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
			if err != nil || d.IsDir() || !strings.HasSuffix(d.Name(), ".purs") {
				return nil
			}
			b, rerr := os.ReadFile(p)
			if rerr == nil {
				s := string(b)
				if strings.Contains(s, "Octo.Aff") || strings.Contains(s, "Effect.Aff") {
					found = true
					return filepath.SkipAll
				}
			}
			return nil
		})
		if found {
			return true
		}
	}
	return false
}

// HashTargetSlice computes a deterministic SHA-256 fingerprint of a target slice's
// emitted corefn.json files, all referenced sibling native FFI files (.go/.rs/.js/.php),
// profile flag, and extra project manifests (Cargo.toml, package.json, composer.json).
// Runs file reads and per-file hashing across CPU cores for low latency on large repos.
var sliceModPathRe = regexp.MustCompile(`"modulePath"\s*:\s*"([^"]+)"`)

func HashTargetSlice(coreDir string, profile string, extraFiles []string) string {
	var cfFiles []string
	_ = filepath.WalkDir(coreDir, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			n := d.Name()
			if n == "purust_output" || n == "gopurs_output" || n == "node_modules" || n == ".purjs-cache" || n == ".mu-cache" || n == ".javapurs-cache" || n == ".sharpurs-cache" || n == ".puruby-cache" || n == "java" || n == "bin" || n == "obj" || n == "ffi_cs" || n == "ffi_fs" {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Name() == "corefn.json" {
			cfFiles = append(cfFiles, p)
		}
		return nil
	})
	sort.Strings(cfFiles)

	type cfHashItem struct {
		rel      string
		sum      [32]byte
		ok       bool
		ffiCands []string
	}
	items := make([]cfHashItem, len(cfFiles))
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	if workers < 1 {
		workers = 1
	}
	if len(cfFiles) > 0 {
		ch := make(chan int, len(cfFiles))
		for i := range cfFiles {
			ch <- i
		}
		close(ch)
		var wg sync.WaitGroup
		for w := 0; w < workers; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for i := range ch {
					cf := cfFiles[i]
					b, err := os.ReadFile(cf)
					if err != nil {
						continue
					}
					rel, _ := filepath.Rel(coreDir, cf)
					it := cfHashItem{rel: rel, sum: sha256.Sum256(b), ok: true}
					if m := sliceModPathRe.FindSubmatch(b); len(m) == 2 {
						mp := strings.ReplaceAll(string(m[1]), `\\`, `\`)
						base := strings.TrimSuffix(mp, ".purs")
						for _, ext := range []string{".go", ".rs", ".js", ".php", ".erl", ".py", ".java", ".cs", ".fs", ".rb"} {
							cand := base + ext
							if _, serr := os.Stat(cand); serr == nil {
								it.ffiCands = append(it.ffiCands, cand)
							}
						}
					}
					items[i] = it
				}
			}()
		}
		wg.Wait()
	}

	h := sha256.New()
	_, _ = io.WriteString(h, "profile:"+profile+"\n")
	ffiSeen := map[string]bool{}
	var ffiFiles []string
	for _, it := range items {
		if !it.ok {
			continue
		}
		_, _ = io.WriteString(h, "cf:"+it.rel+"\n")
		_, _ = h.Write(it.sum[:])
		for _, cand := range it.ffiCands {
			if !ffiSeen[cand] {
				ffiSeen[cand] = true
				ffiFiles = append(ffiFiles, cand)
			}
		}
	}

	for _, ef := range extraFiles {
		if ef != "" && !ffiSeen[ef] {
			if _, serr := os.Stat(ef); serr == nil {
				ffiSeen[ef] = true
				ffiFiles = append(ffiFiles, ef)
			}
		}
	}
	sort.Strings(ffiFiles)
	for _, f := range ffiFiles {
		if b, err := os.ReadFile(f); err == nil {
			_, _ = io.WriteString(h, "ffi:"+f+"\n")
			_, _ = h.Write(b)
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

func HashFilesList(files []string) string {
	sorted := make([]string, 0, len(files))
	seen := map[string]bool{}
	for _, f := range files {
		if f != "" && !seen[f] {
			seen[f] = true
			sorted = append(sorted, f)
		}
	}
	sort.Strings(sorted)
	h := sha256.New()
	for _, f := range sorted {
		if b, err := os.ReadFile(f); err == nil {
			_, _ = io.WriteString(h, "f:"+f+"\n")
			_, _ = h.Write(b)
		} else {
			_, _ = io.WriteString(h, "missing:"+f+"\n")
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

func targetFfiExts(target string) []string {
	switch target {
	case "go":
		return []string{".go"}
	case "rust":
		return []string{".rs"}
	case "php":
		return []string{".php"}
	case "erlang":
		return []string{".erl"}
	case "python":
		return []string{".py"}
	case "java":
		return []string{".java"}
	case "dotnet":
		return []string{".cs", ".fs"}
	case "ruby":
		return []string{".rb"}
	default:
		return []string{".js"}
	}
}

func dirHasPursFiles(srcDir string) bool {
	found := false
	_ = filepath.WalkDir(srcDir, func(_ string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if !d.IsDir() && strings.HasSuffix(d.Name(), ".purs") {
			found = true
			return filepath.SkipAll
		}
		return nil
	})
	return found
}

// DiscoverTargetPackagePorts scans searchDirs (in priority order) for native package ports
// matching either `<dir>/<pkgPrefix><pkg>/src`, `<dir>/<targetName>/<pkgPrefix><pkg>/src`,
// or `<dir>/<targetName>/<pkg>/src` where `src/` contains at least one `.purs` file.
func DiscoverTargetPackagePorts(searchDirs []string, targetName string, pkgPrefix string) []KeyVal {
	seenDirs := map[string]bool{}
	found := map[string]string{}
	record := func(pkg string, srcDir string) {
		if pkg == "" {
			return
		}
		if _, exists := found[pkg]; exists {
			return
		}
		if st, err := os.Stat(srcDir); err == nil && st.IsDir() && dirHasPursFiles(srcDir) {
			found[pkg] = filepath.ToSlash(srcDir)
		}
	}
	scanFlat := func(dir string, allowUnprefixed bool) {
		if dir == "" {
			return
		}
		clean := filepath.Clean(dir)
		key := clean
		if allowUnprefixed {
			key += "|unprefixed"
		}
		if seenDirs[key] {
			return
		}
		seenDirs[key] = true
		entries, err := os.ReadDir(clean)
		if err != nil {
			return
		}
		for _, e := range entries {
			if !e.IsDir() {
				continue
			}
			name := e.Name()
			if pkgPrefix != "" && strings.HasPrefix(name, pkgPrefix) {
				pkg := strings.TrimPrefix(name, pkgPrefix)
				record(pkg, filepath.Join(clean, name, "src"))
			} else if allowUnprefixed && !strings.HasPrefix(name, ".") {
				record(name, filepath.Join(clean, name, "src"))
			}
		}
	}
	for _, raw := range searchDirs {
		if raw == "" {
			continue
		}
		if targetName != "" {
			scanFlat(filepath.Join(raw, targetName), true)
		}
		scanFlat(raw, false)
	}
	out := make([]KeyVal, 0, len(found))
	for k, v := range found {
		out = append(out, KeyVal{K: k, V: v})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].K < out[j].K })
	return out
}

var (
	pursBlockCommentRe = regexp.MustCompile(`(?s)\{-.*?-\}`)
	pursLineCommentRe  = regexp.MustCompile(`--[^\n]*`)
	pursModExportRe    = regexp.MustCompile(`(?m)^\s*module\s+[A-Z][A-Za-z0-9_.]*\s*\(([\s\S]*?)\)\s*where\b`)
	pursModReExportRe  = regexp.MustCompile(`\bmodule\s+[A-Z][A-Za-z0-9_.]*`)
	pursParenListRe    = regexp.MustCompile(`\([^)]*\)`)
	pursIdentRe        = regexp.MustCompile(`\b([A-Za-z_][A-Za-z0-9_']*)\b`)
	pursValSigRe       = regexp.MustCompile(`(?m)^([a-z_][A-Za-z0-9_']*)\s*::`)
	pursForeignDeclRe  = regexp.MustCompile(`(?m)^foreign\s+import\s+(?:data\s+)?([A-Za-z_][A-Za-z0-9_']*)\s*::`)
	pursTypeDeclRe     = regexp.MustCompile(`(?m)^(?:data|newtype|type)\s+([A-Z][A-Za-z0-9_']*)`)
	pursClassDeclRe    = regexp.MustCompile(`(?m)^class\s+(?:.*=>\s*)?([A-Z][A-Za-z0-9_']*)`)
)

func dirHasJsFiles(srcDir string) bool {
	found := false
	_ = filepath.WalkDir(srcDir, func(_ string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if !d.IsDir() && strings.HasSuffix(d.Name(), ".js") {
			found = true
			return filepath.SkipAll
		}
		return nil
	})
	return found
}

func extractPursExports(pursPath string) map[string]bool {
	raw, err := os.ReadFile(pursPath)
	if err != nil {
		return nil
	}
	txt := pursLineCommentRe.ReplaceAllString(pursBlockCommentRe.ReplaceAllString(string(raw), ""), "")
	names := map[string]bool{}
	if m := pursModExportRe.FindStringSubmatch(txt); len(m) == 2 {
		body := pursModReExportRe.ReplaceAllString(m[1], "")
		body = pursParenListRe.ReplaceAllString(body, "")
		for _, id := range pursIdentRe.FindAllStringSubmatch(body, -1) {
			switch id[1] {
			case "class", "type", "data", "kind":
				continue
			default:
				names[id[1]] = true
			}
		}
		return names
	}
	for _, re := range []*regexp.Regexp{pursValSigRe, pursForeignDeclRe, pursTypeDeclRe, pursClassDeclRe} {
		for _, m := range re.FindAllStringSubmatch(txt, -1) {
			names[m[1]] = true
		}
	}
	return names
}

func portExportsSuperset(spagoSrcDir string, portSrcDir string) bool {
	ok := true
	_ = filepath.WalkDir(spagoSrcDir, func(p string, d os.DirEntry, err error) error {
		if err != nil || !ok {
			return nil
		}
		if d.IsDir() || !strings.HasSuffix(d.Name(), ".purs") {
			return nil
		}
		rel, rerr := filepath.Rel(spagoSrcDir, p)
		if rerr != nil {
			return nil
		}
		portFile := filepath.Join(portSrcDir, rel)
		if _, serr := os.Stat(portFile); serr != nil {
			ok = false
			return filepath.SkipAll
		}
		if FileContentsEqual(p, portFile) {
			return nil
		}
		want := extractPursExports(p)
		have := extractPursExports(portFile)
		for sym := range want {
			if !have[sym] {
				ok = false
				return filepath.SkipAll
			}
		}
		return nil
	})
	return ok
}

func spagoPkgFromGlobGo(g string) (string, string) {
	slash := filepath.ToSlash(g)
	idx := strings.Index(slash, "/.spago/p/")
	if idx < 0 {
		return "", ""
	}
	rest := slash[idx+len("/.spago/p/"):]
	srcIdx := strings.Index(rest, "/src/")
	if srcIdx < 0 {
		return "", ""
	}
	dirPart := rest[:srcIdx]
	srcDir := slash[:idx+len("/.spago/p/")] + dirPart + "/src"
	base := dirPart
	if sl := strings.Index(base, "/"); sl >= 0 {
		base = base[:sl]
	}
	if dash := strings.LastIndex(base, "-"); dash > 0 && dash+1 < len(base) {
		c := base[dash+1]
		if c >= '0' && c <= '9' {
			base = base[:dash]
		}
	}
	return base, srcDir
}

// FilterCompatiblePackagePorts drops optional performance overlays for 100% pure-PureScript
// `.spago/p` packages (zero `.js` FFI files) when the overlay port omits modules or exported
// identifiers present in `.spago/p`, keeping the complete portable PureScript package instead.
func FilterCompatiblePackagePorts(spagoGlobs []string, ports []KeyVal) []KeyVal {
	if len(spagoGlobs) == 0 || len(ports) == 0 {
		return ports
	}
	spagoSrcByPkg := map[string]string{}
	for _, g := range spagoGlobs {
		pkg, srcDir := spagoPkgFromGlobGo(g)
		if pkg != "" && srcDir != "" {
			spagoSrcByPkg[pkg] = srcDir
		}
	}
	out := make([]KeyVal, 0, len(ports))
	for _, kv := range ports {
		spagoSrc, exists := spagoSrcByPkg[kv.K]
		if !exists || dirHasJsFiles(spagoSrc) || portExportsSuperset(spagoSrc, kv.V) {
			out = append(out, kv)
		}
	}
	return out
}

// FileContentsEqual returns true iff both files exist and have identical bytes.
func FileContentsEqual(pathA string, pathB string) bool {
	if pathA == pathB {
		return true
	}
	stA, errA := os.Stat(pathA)
	stB, errB := os.Stat(pathB)
	if errA != nil || errB != nil || stA.Size() != stB.Size() {
		return false
	}
	bA, errA := os.ReadFile(pathA)
	if errA != nil {
		return false
	}
	bB, errB := os.ReadFile(pathB)
	if errB != nil {
		return false
	}
	return bytes.Equal(bA, bB)
}

func HashString(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// HashDirsPurs computes a deterministic SHA-256 over all `.purs` files inside dirs.
func HashDirsPurs(dirs []string) string {
	var files []string
	seen := map[string]bool{}
	for _, d := range dirs {
		if d == "" {
			continue
		}
		clean := filepath.Clean(d)
		_ = filepath.WalkDir(clean, func(p string, de os.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if !de.IsDir() && strings.HasSuffix(de.Name(), ".purs") && !seen[p] {
				seen[p] = true
				files = append(files, p)
			}
			return nil
		})
	}
	sort.Strings(files)
	h := sha256.New()
	for _, f := range files {
		_, _ = io.WriteString(h, filepath.ToSlash(f)+"\n")
		if b, err := os.ReadFile(f); err == nil {
			_, _ = h.Write(b)
		}
		_, _ = io.WriteString(h, "\n")
	}
	return hex.EncodeToString(h.Sum(nil))
}

type coreFnImportsOnly struct {
	Imports []struct {
		ModuleName []string `json:"moduleName"`
	} `json:"imports"`
}

// CopyOverlayWithDeps copies `<mod>/corefn.json` from overlayDir into coreDir for every
// module in rootModKeys, plus any transitive imported module present in overlayDir that
// is not already in existingModKeys (e.g. port-internal helper modules).
func CopyOverlayWithDeps(overlayDir string, coreDir string, rootModKeys []string, existingModKeys []string) []string {
	if overlayDir == "" || len(rootModKeys) == 0 {
		return []string{}
	}
	existing := make(map[string]bool, len(existingModKeys))
	for _, k := range existingModKeys {
		existing[k] = true
	}
	visited := make(map[string]bool, len(rootModKeys)*2)
	queue := make([]string, 0, len(rootModKeys)*2)
	for _, k := range rootModKeys {
		if k != "" && !visited[k] {
			visited[k] = true
			queue = append(queue, k)
		}
	}
	var pairs []CopyPair
	var copied []string
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		src := filepath.Join(overlayDir, cur, "corefn.json")
		raw, err := os.ReadFile(src)
		if err != nil {
			continue
		}
		dst := filepath.Join(coreDir, cur, "corefn.json")
		pairs = append(pairs, CopyPair{Src: src, Dst: dst})
		copied = append(copied, cur)
		var meta coreFnImportsOnly
		if json.Unmarshal(raw, &meta) == nil {
			for _, im := range meta.Imports {
				if len(im.ModuleName) == 0 || im.ModuleName[0] == "Prim" {
					continue
				}
				depKey := strings.Join(im.ModuleName, ".")
				if visited[depKey] || existing[depKey] {
					continue
				}
				visited[depKey] = true
				queue = append(queue, depKey)
			}
		}
	}
	CopyCoreFnBatch(pairs)
	sort.Strings(copied)
	return copied
}

func CheckNativeFfiPaths(target string, paths []string) []bool {
	out := make([]bool, len(paths))
	exts := targetFfiExts(target)
	if len(paths) == 0 {
		return out
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan int, len(paths))
	for i := range paths {
		ch <- i
	}
	close(ch)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range ch {
				p := paths[i]
				if strings.HasSuffix(p, ".purs") {
					stem := strings.TrimSuffix(p, ".purs")
					for _, ext := range exts {
						if _, err := os.Stat(stem + ext); err == nil {
							out[i] = true
							break
						}
					}
				}
			}
		}()
	}
	wg.Wait()
	return out
}

var foreignImportLineRe = regexp.MustCompile(`(?m)^foreign\s+import\b`)

// CheckNativeOrPurePursPaths checks whether each `.purs` path is compatible with `target`:
// true if either a sibling native FFI file (`<stem><ext>`) exists OR the `.purs` file
// itself exists and declares no `foreign import` bindings (pure PureScript port).
func CheckNativeOrPurePursPaths(target string, paths []string) []bool {
	out := make([]bool, len(paths))
	exts := targetFfiExts(target)
	if len(paths) == 0 {
		return out
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan int, len(paths))
	for i := range paths {
		ch <- i
	}
	close(ch)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range ch {
				p := paths[i]
				if !strings.HasSuffix(p, ".purs") {
					continue
				}
				stem := strings.TrimSuffix(p, ".purs")
				foundNative := false
				for _, ext := range exts {
					if _, err := os.Stat(stem + ext); err == nil {
						foundNative = true
						break
					}
				}
				if foundNative {
					out[i] = true
					continue
				}
				if raw, err := os.ReadFile(p); err == nil && !foreignImportLineRe.Match(raw) {
					out[i] = true
				}
			}
		}()
	}
	wg.Wait()
	return out
}

func ScanAllFfiModuleDeps(paths []string) [][]string {
	out := make([][]string, len(paths))
	if len(paths) == 0 {
		return out
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan int, len(paths))
	for i := range paths {
		ch <- i
	}
	close(ch)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range ch {
				deps := ScanFfiModuleDeps(paths[i])
				if deps == nil {
					deps = []string{}
				}
				out[i] = deps
			}
		}()
	}
	wg.Wait()
	return out
}

func WriteFilesIfChangedBatchCount(items []FileWrite) int64 {
	if len(items) == 0 {
		return 0
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan FileWrite, len(items))
	for _, it := range items {
		ch <- it
	}
	close(ch)
	var changed atomic.Int64
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for it := range ch {
				if it.Path == "" {
					continue
				}
				if existing, err := os.ReadFile(it.Path); err == nil && string(existing) == it.Content {
					continue
				}
				dir := filepath.Dir(it.Path)
				if dir != "" && dir != "." {
					_ = os.MkdirAll(dir, 0o755)
				}
				if os.WriteFile(it.Path, []byte(it.Content), 0o644) == nil {
					changed.Add(1)
				}
			}
		}()
	}
	wg.Wait()
	return changed.Load()
}

func WriteFilesIfChangedBatch(items []FileWrite) {
	_ = WriteFilesIfChangedBatchCount(items)
}

func CopyCoreFnBatch(pairs []CopyPair) {
	if len(pairs) == 0 {
		return
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan CopyPair, len(pairs))
	for _, p := range pairs {
		ch <- p
	}
	close(ch)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for p := range ch {
				if p.Src == "" || p.Dst == "" {
					continue
				}
				srcInfo, serr := os.Stat(p.Src)
				if serr != nil {
					continue
				}
				if dstInfo, derr := os.Stat(p.Dst); derr == nil && dstInfo.Size() == srcInfo.Size() && dstInfo.ModTime().Equal(srcInfo.ModTime()) {
					continue
				}
				srcBytes, rerr := os.ReadFile(p.Src)
				if rerr != nil {
					continue
				}
				if dstBytes, derr := os.ReadFile(p.Dst); derr == nil && bytes.Equal(srcBytes, dstBytes) {
					_ = os.Chtimes(p.Dst, srcInfo.ModTime(), srcInfo.ModTime())
					continue
				}
				_ = os.MkdirAll(filepath.Dir(p.Dst), 0o755)
				if os.WriteFile(p.Dst, srcBytes, 0o644) == nil {
					_ = os.Chtimes(p.Dst, srcInfo.ModTime(), srcInfo.ModTime())
				}
			}
		}()
	}
	wg.Wait()
}

func LoadSplitCache(path string) SplitCacheData {
	empty := SplitCacheData{
		Ok:               false,
		StartOrder:       []string{},
		AllModKeys:       []string{},
		OctoModKeys:      []string{},
		WireAdtModKeys:   []string{},
		RewrittenModKeys: []string{},
		TrimmedModKeys:   []string{},
		OctoModSigs:      []OctoModSig{},
		Hints:            []string{},
		Slices:           []SplitCacheSlice{},
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return empty
	}
	var out SplitCacheData
	if err := json.Unmarshal(raw, &out); err != nil {
		return empty
	}
	if out.StartOrder == nil {
		out.StartOrder = []string{}
	}
	if out.AllModKeys == nil {
		out.AllModKeys = []string{}
	}
	if out.ModDigests == nil {
		out.ModDigests = []KeyVal{}
	}
	if out.OctoModKeys == nil {
		out.OctoModKeys = []string{}
	}
	if out.WireAdtModKeys == nil {
		out.WireAdtModKeys = []string{}
	}
	if out.RewrittenModKeys == nil {
		out.RewrittenModKeys = []string{}
	}
	if out.TrimmedModKeys == nil {
		out.TrimmedModKeys = []string{}
	}
	if out.OctoModSigs == nil {
		out.OctoModSigs = []OctoModSig{}
	}
	for i := range out.OctoModSigs {
		if out.OctoModSigs[i].BeforeNextOp == nil {
			out.OctoModSigs[i].BeforeNextOp = []TargetCount{}
		}
		if out.OctoModSigs[i].BeforeNextPubOp == nil {
			out.OctoModSigs[i].BeforeNextPubOp = []TargetCount{}
		}
		if out.OctoModSigs[i].BeforeEncMap == nil {
			out.OctoModSigs[i].BeforeEncMap = []KeyVal{}
		}
		if out.OctoModSigs[i].BeforeDecMap == nil {
			out.OctoModSigs[i].BeforeDecMap = []KeyVal{}
		}
	}
	if out.Hints == nil {
		out.Hints = []string{}
	}
	if out.Slices == nil {
		out.Slices = []SplitCacheSlice{}
	}
	for i := range out.Slices {
		if out.Slices[i].JsLocalModKeys == nil {
			out.Slices[i].JsLocalModKeys = []string{}
		}
		if out.Slices[i].LibOps == nil {
			out.Slices[i].LibOps = []KeyVal{}
		}
		if out.Slices[i].ModKeys == nil {
			out.Slices[i].ModKeys = []string{}
		}
		if out.Slices[i].TrimmedModKeys == nil {
			out.Slices[i].TrimmedModKeys = []string{}
		}
		if out.Slices[i].FfiFiles == nil {
			out.Slices[i].FfiFiles = []string{}
		}
	}
	out.Ok = true
	return out
}

func SaveSplitCache(path string, data SplitCacheData) {
	data.Ok = true
	raw, err := json.Marshal(data)
	if err != nil {
		return
	}
	_ = os.MkdirAll(filepath.Dir(path), 0o755)
	_ = os.WriteFile(path, raw, 0o644)
}

func copyFileMode(src, dst string, mode os.FileMode) error {
	srcInfo, err := os.Stat(src)
	if err != nil {
		return err
	}
	if dstInfo, derr := os.Stat(dst); derr == nil && dstInfo.Size() == srcInfo.Size() && dstInfo.ModTime().Equal(srcInfo.ModTime()) && dstInfo.Mode().Perm() == mode {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer func() { _ = in.Close() }()
	tmp := dst + ".octo-copy"
	out, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		_ = out.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	_ = os.Chtimes(tmp, srcInfo.ModTime(), srcInfo.ModTime())
	return os.Rename(tmp, dst)
}

func copyDirFiltered(srcDir string, dstDir string, skipCompilerJunk bool) {
	if _, err := os.Stat(srcDir); err != nil {
		return
	}
	type task struct {
		src  string
		dst  string
		mode os.FileMode
	}
	var tasks []task
	_ = filepath.WalkDir(srcDir, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		rel, rerr := filepath.Rel(srcDir, p)
		if rerr != nil || rel == "." {
			return nil
		}
		name := d.Name()
		if name == "node_modules" || d.Type()&os.ModeSymlink != 0 {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if skipCompilerJunk {
			if d.IsDir() {
				if name == ".purjs-cache" || name == ".mu-cache" || name == ".javapurs-cache" || name == ".sharpurs-cache" || name == ".puruby-cache" || name == "purust_output" || name == "gopurs_output" {
					return filepath.SkipDir
				}
			} else if name == "corefn.json" || name == "externs.cbor" || strings.HasSuffix(name, ".map") {
				return nil
			}
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		mode := os.FileMode(0o644)
		if info, ierr := d.Info(); ierr == nil {
			mode = info.Mode().Perm()
		}
		tasks = append(tasks, task{src: p, dst: target, mode: mode})
		return nil
	})
	if len(tasks) == 0 {
		return
	}
	workers := runtime.NumCPU()
	if workers > 8 {
		workers = 8
	}
	ch := make(chan task, len(tasks))
	for _, t := range tasks {
		ch <- t
	}
	close(ch)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for t := range ch {
				_ = copyFileMode(t.src, t.dst, t.mode)
			}
		}()
	}
	wg.Wait()
}

func CopyDirContents(srcDir string, dstDir string) {
	copyDirFiltered(srcDir, dstDir, false)
}

// StageDistDir builds a completely self-contained distribution folder (`.octopurs/dist/`)
// containing the `octopurs` PID 1 supervisor binary, active runtime binaries/bundles,
// public/wgsl assets, and a portable relative-path `build-manifest.json`.
var jsFfiModImportRe = regexp.MustCompile(`\.\./([A-Z][A-Za-z0-9_.]*)/index\.js`)

// ScanFfiModuleDeps scans sibling JS FFI files for relative imports to other
// compiled PureScript modules (e.g. `../Some.Module/index.js`) so reachability
// pruning and target slicing retain FFI-imported modules.
func ScanFfiModuleDeps(pursPath string) []string {
	if !strings.HasSuffix(pursPath, ".purs") {
		return nil
	}
	jsPath := strings.TrimSuffix(pursPath, ".purs") + ".js"
	raw, err := os.ReadFile(jsPath)
	if err != nil {
		return nil
	}
	seen := map[string]bool{}
	var out []string
	for _, m := range jsFfiModImportRe.FindAllStringSubmatch(string(raw), -1) {
		if len(m) > 1 && !seen[m[1]] {
			seen[m[1]] = true
			out = append(out, m[1])
		}
	}
	return out
}

func StageGoMod(srcGoMod string, coreDir string) string {
	raw, err := os.ReadFile(srcGoMod)
	if err != nil {
		return "failed to read " + srcGoMod + ": " + err.Error()
	}
	lines := strings.Split(string(raw), "\n")
	replaced := false
	for i, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "module ") {
			lines[i] = "module gopurs/output"
			replaced = true
			break
		}
	}
	content := strings.Join(lines, "\n")
	if !replaced {
		content = "module gopurs/output\n\n" + content
	}
	if err := os.MkdirAll(coreDir, 0o755); err != nil {
		return "failed to mkdir " + coreDir + ": " + err.Error()
	}
	WriteFileIfChanged(filepath.Join(coreDir, "go.mod"), content)
	srcSum := filepath.Join(filepath.Dir(srcGoMod), "go.sum")
	if sumBytes, serr := os.ReadFile(srcSum); serr == nil {
		WriteFileIfChanged(filepath.Join(coreDir, "go.sum"), string(sumBytes))
	}
	return ""
}

func StageDistDir(cfg DistStageConfig) string {
	projectDir := cfg.ProjectDir
	buildDir := cfg.BuildDir
	if buildDir == "" {
		buildDir = filepath.Join(projectDir, ".octopurs")
	}
	distDir := cfg.DistDir
	schemaHash := cfg.SchemaHash
	// Only wipe distDir when schemaHash changed (keeps incremental --release staging instant!)
	schemaMarker := filepath.Join(distDir, ".octo-dist-schema")
	if prevSchema, err := os.ReadFile(schemaMarker); err != nil || string(prevSchema) != schemaHash {
		_ = os.RemoveAll(distDir)
	}
	if err := os.MkdirAll(distDir, 0o755); err != nil {
		return "failed to mkdir " + distDir + ": " + err.Error()
	}
	_ = os.WriteFile(schemaMarker, []byte(schemaHash), 0o644)

	if selfBin, err := os.Executable(); err == nil {
		_ = copyFileMode(selfBin, filepath.Join(distDir, "octopurs"), 0o755)
	}

	var distWorkers []WorkerSpec
	hasJS := false
	hasPHP := false
	for _, w := range cfg.Workers {
		dw := w
		switch w.Target {
		case "go", "rust":
			relBin := filepath.Join("runtimes", filepath.Base(w.Command))
			if err := copyFileMode(w.Command, filepath.Join(distDir, relBin), 0o755); err != nil {
				return "failed to copy binary " + w.Command + ": " + err.Error()
			}
			dw.Command = relBin
		case "js":
			hasJS = true
			if len(w.Args) == 1 && strings.HasSuffix(w.Args[0], "octo-entry.mjs") {
				entryScript := w.Args[0]
				entryScriptDir := filepath.Dir(entryScript)
				destModDir := filepath.Join(distDir, "runtimes", "js-modules")
				sharedJsDir := filepath.Join(projectDir, ".octopurs", "shared", "js")
				sharedExists := false
				if st, serr := os.Stat(sharedJsDir); serr == nil && st.IsDir() {
					sharedExists = true
				}
				entryRaw, _ := os.ReadFile(entryScript)
				isPureShared := sharedExists && (filepath.Clean(entryScriptDir) == filepath.Clean(buildDir) || strings.Contains(string(entryRaw), "/shared/js/"))
				isOverlayShared := sharedExists && !isPureShared && filepath.Clean(entryScriptDir) == filepath.Clean(filepath.Join(buildDir, "corefn", "js"))
				if isPureShared {
					copyDirFiltered(sharedJsDir, destModDir, true)
					rewrittenEntry := sharedJsImportRe.ReplaceAllString(string(entryRaw), `$1./$2/index.js$3`)
					WriteFileIfChanged(filepath.Join(destModDir, "octo-entry.mjs"), rewrittenEntry)
					WriteFileIfChanged(filepath.Join(destModDir, "package.json"), "{\n  \"type\": \"module\"\n}\n")
				} else if isOverlayShared {
					copyDirFiltered(sharedJsDir, destModDir, true)
					copyDirFiltered(entryScriptDir, destModDir, true)
					if localEntries, lerr := os.ReadDir(entryScriptDir); lerr == nil {
						for _, le := range localEntries {
							if !le.IsDir() || le.Name() == "node_modules" {
								continue
							}
							for _, fn := range []string{"index.js", "foreign.js"} {
								p := filepath.Join(destModDir, le.Name(), fn)
								if raw, rerr := os.ReadFile(p); rerr == nil {
									updated := sharedJsImportRe.ReplaceAllString(string(raw), `$1../$2/index.js$3`)
									if updated != string(raw) {
										_ = os.WriteFile(p, []byte(updated), 0o644)
									}
								}
							}
						}
					}
					rtShared, _ := os.ReadFile(filepath.Join(sharedJsDir, "runtime.js"))
					rtLocal, _ := os.ReadFile(filepath.Join(entryScriptDir, "runtime.js"))
					if merged := mergePurjsRuntimeJs(string(rtShared), string(rtLocal)); merged != "" {
						WriteFileIfChanged(filepath.Join(destModDir, "runtime.js"), merged)
					}
				} else {
					copyDirFiltered(entryScriptDir, destModDir, true)
				}
				dw.Args = []string{filepath.Join("runtimes", "js-modules", "octo-entry.mjs")}
			} else if len(w.Args) > 0 {
				relJs := filepath.Join("runtimes", "octo-js.mjs")
				if err := copyFileMode(w.Args[0], filepath.Join(distDir, relJs), 0o644); err != nil {
					return "failed to copy js bundle: " + err.Error()
				}
				dw.Args = []string{relJs}
			}
		case "php":
			hasPHP = true
			if len(w.Args) > 0 {
				relPhp := filepath.Join("runtimes", "octo-php.php")
				if err := copyFileMode(w.Args[0], filepath.Join(distDir, relPhp), 0o644); err != nil {
					return "failed to copy php bundle: " + err.Error()
				}
				dw.Args = []string{relPhp}
			}
		case "erlang":
			newArgs := make([]string, len(w.Args))
			copy(newArgs, w.Args)
			for ai := 0; ai+1 < len(newArgs); ai++ {
				if newArgs[ai] == "-pa" {
					srcEbin := newArgs[ai+1]
					relEbin := filepath.Join("runtimes", "erlang-ebin")
					CopyDirContents(srcEbin, filepath.Join(distDir, relEbin))
					newArgs[ai+1] = relEbin
				}
			}
			dw.Args = newArgs
		case "python":
			if len(w.Args) > 0 {
				relPy := filepath.Join("runtimes", "octo-python.py")
				if err := copyFileMode(w.Args[0], filepath.Join(distDir, relPy), 0o644); err != nil {
					return "failed to copy python bundle: " + err.Error()
				}
				dw.Command = "python3"
				dw.Args = []string{relPy}
			}
			pyDir := projectDir
			if cfg.PyprojectToml != "" {
				pyDir = filepath.Dir(cfg.PyprojectToml)
			}
			for _, f := range []string{"pyproject.toml", "uv.lock", "requirements.txt"} {
				src := filepath.Join(pyDir, f)
				if _, err := os.Stat(src); err == nil {
					_ = copyFileMode(src, filepath.Join(distDir, f), 0o644)
				}
			}
		case "java":
			if len(w.Args) >= 2 && w.Args[0] == "-jar" {
				relJar := filepath.Join("runtimes", "octo-java.jar")
				if err := copyFileMode(w.Args[1], filepath.Join(distDir, relJar), 0o644); err != nil {
					return "failed to copy java jar: " + err.Error()
				}
				dw.Command = "java"
				dw.Args = []string{"-jar", relJar}
			}
		case "dotnet":
			if len(w.Args) > 0 {
				dllArg := w.Args[0]
				if dllArg == "exec" && len(w.Args) >= 2 {
					dllArg = w.Args[1]
				}
				srcDotnetDir := filepath.Dir(dllArg)
				relDotnetDir := filepath.Join("runtimes", "dotnet")
				CopyDirContents(srcDotnetDir, filepath.Join(distDir, relDotnetDir))
				dw.Command = "dotnet"
				dw.Args = []string{filepath.Join(relDotnetDir, filepath.Base(dllArg))}
			}
		case "ruby":
			if rbScript := findRubyScriptArg(w.Args); rbScript != "" {
				relRb := filepath.Join("runtimes", "octo-ruby.bundle.rb")
				if err := copyFileMode(rbScript, filepath.Join(distDir, relRb), 0o644); err != nil {
					return "failed to copy ruby bundle: " + err.Error()
				}
				dw.Command = "ruby"
				newArgs := make([]string, 0, len(w.Args))
				for _, a := range w.Args {
					if a == "-rbundler/setup" {
						newArgs = append(newArgs, a)
					}
				}
				newArgs = append(newArgs, relRb)
				dw.Args = newArgs
			}
			rbDir := projectDir
			if cfg.Gemfile != "" {
				rbDir = filepath.Dir(cfg.Gemfile)
			}
			for _, f := range []string{"Gemfile", "Gemfile.lock"} {
				src := filepath.Join(rbDir, f)
				if _, err := os.Stat(src); err == nil {
					_ = copyFileMode(src, filepath.Join(distDir, f), 0o644)
				}
			}
		}
		if dw.ListenSock != "" && !strings.HasPrefix(dw.ListenSock, "tcp://") {
			dw.ListenSock = dw.Target + ".sock"
		}
		distWorkers = append(distWorkers, dw)
	}

	CopyDirContents(filepath.Join(buildDir, "public"), filepath.Join(distDir, "public"))
	CopyDirContents(filepath.Join(buildDir, "wgsl"), filepath.Join(distDir, "wgsl"))

	if hasJS {
		jsDir := projectDir
		if cfg.PackageJson != "" {
			jsDir = filepath.Dir(cfg.PackageJson)
		}
		for _, f := range []string{"package.json", "package-lock.json"} {
			src := filepath.Join(jsDir, f)
			if _, err := os.Stat(src); err == nil {
				_ = copyFileMode(src, filepath.Join(distDir, f), 0o644)
			}
		}
	}
	if hasPHP {
		phpDir := projectDir
		if cfg.ComposerJson != "" {
			phpDir = filepath.Dir(cfg.ComposerJson)
		}
		for _, f := range []string{"composer.json", "composer.lock"} {
			src := filepath.Join(phpDir, f)
			if _, err := os.Stat(src); err == nil {
				_ = copyFileMode(src, filepath.Join(distDir, f), 0o644)
			}
		}
		vendorDir := filepath.Join(phpDir, "vendor")
		absAutoload := filepath.Join(vendorDir, "autoload.php")
		if cfg.PhpAutoload != "" {
			absAutoload = cfg.PhpAutoload
			vendorDir = filepath.Dir(cfg.PhpAutoload)
		}
		if _, err := os.Stat(absAutoload); err == nil {
			CopyDirContents(vendorDir, filepath.Join(distDir, "vendor"))
			phpBundle := filepath.Join(distDir, "runtimes", "octo-php.php")
			if rawPhp, rerr := os.ReadFile(phpBundle); rerr == nil {
				updated := strings.ReplaceAll(string(rawPhp), "'"+absAutoload+"'", "__DIR__ . '/../vendor/autoload.php'")
				updated = strings.ReplaceAll(updated, "\""+absAutoload+"\"", "__DIR__ . '/../vendor/autoload.php'")
				_ = os.WriteFile(phpBundle, []byte(updated), 0o644)
			}
		}
	}

	distGemfile := ""
	if _, err := os.Stat(filepath.Join(distDir, "Gemfile")); err == nil {
		distGemfile = "Gemfile"
	}
	bm := buildManifest{
		SchemaHash:      schemaHash,
		Trace:           cfg.Trace,
		HealthzAddr:     cfg.HealthzAddr,
		HttpAddr:        cfg.HttpAddr,
		CliDaemonTtl:    cfg.CliDaemonTtl,
		Startup:         cfg.Startup,
		PushBroker:      cfg.PushBroker,
		ShutdownGraceMs: cfg.ShutdownGraceMs,
		Gemfile:         distGemfile,
		Workers:         distWorkers,
	}
	raw, err := json.MarshalIndent(bm, "", "  ")
	if err != nil {
		return "failed to encode dist manifest: " + err.Error()
	}
	if err := os.WriteFile(filepath.Join(distDir, "build-manifest.json"), raw, 0o644); err != nil {
		return "failed to write dist manifest: " + err.Error()
	}
	return ""
}

func ExitCode(code int64) {
	os.Exit(int(code))
}

func cleanupOrphanAutoShm(dir string) {
	if dir == "" {
		return
	}
	matches, err := filepath.Glob(filepath.Join(dir, "octo-abuf-*.shm"))
	if err != nil {
		return
	}
	for _, p := range matches {
		_ = os.Remove(p)
	}
}

// --- Targeted per-runtime hot-reload watcher (`octopurs dev --watch`) ---

func hashWorkerArtifact(w WorkerSpec) string {
	if w.Command == "erl" {
		for ai := 0; ai+1 < len(w.Args); ai++ {
			if w.Args[ai] == "-pa" {
				h := sha256.New()
				var beams []string
				_ = filepath.WalkDir(w.Args[ai+1], func(p string, d os.DirEntry, err error) error {
					if err == nil && !d.IsDir() && strings.HasSuffix(d.Name(), ".beam") {
						beams = append(beams, p)
					}
					return nil
				})
				sort.Strings(beams)
				for _, p := range beams {
					if b, err := os.ReadFile(p); err == nil {
						_, _ = io.WriteString(h, filepath.Base(p)+"\n")
						_, _ = h.Write(b)
					}
				}
				return hex.EncodeToString(h.Sum(nil))
			}
		}
		return ""
	}
	if w.Target == "dotnet" && len(w.Args) > 0 {
		dllArg := w.Args[0]
		if dllArg == "exec" && len(w.Args) >= 2 {
			dllArg = w.Args[1]
		}
		dir := filepath.Dir(dllArg)
		h := sha256.New()
		var files []string
		_ = filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
			if err == nil && !d.IsDir() && (strings.HasSuffix(d.Name(), ".dll") || strings.HasSuffix(d.Name(), ".json")) {
				files = append(files, p)
			}
			return nil
		})
		sort.Strings(files)
		for _, p := range files {
			if b, err := os.ReadFile(p); err == nil {
				_, _ = io.WriteString(h, filepath.Base(p)+"\n")
				_, _ = h.Write(b)
			}
		}
		return hex.EncodeToString(h.Sum(nil))
	}
	targetFile := w.Command
	if w.Target == "java" && len(w.Args) >= 2 && w.Args[0] == "-jar" {
		targetFile = w.Args[1]
	} else if w.Target == "ruby" {
		if rbScript := findRubyScriptArg(w.Args); rbScript != "" {
			targetFile = rbScript
		}
	} else if (w.Command == "node" || w.Command == "php" || strings.HasPrefix(filepath.Base(w.Command), "python")) && len(w.Args) > 0 {
		targetFile = w.Args[0]
	}
	b, err := os.ReadFile(targetFile)
	if err != nil {
		return ""
	}
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

func isExcludedWatchPath(p string, excludes []string) bool {
	if len(excludes) == 0 {
		return false
	}
	cp := filepath.Clean(p)
	for _, ex := range excludes {
		if ex == "" {
			continue
		}
		if cp == ex || strings.HasPrefix(cp, ex+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

func snapshotSourceMtimesMulti(roots []string, excludes []string) map[string]int64 {
	m := map[string]int64{}
	cleanedExcludes := make([]string, 0, len(excludes))
	for _, ex := range excludes {
		if ex != "" {
			cleanedExcludes = append(cleanedExcludes, filepath.Clean(ex))
		}
	}
	seenRoots := map[string]bool{}
	for _, root := range roots {
		if root == "" {
			continue
		}
		cr := filepath.Clean(root)
		if seenRoots[cr] {
			continue
		}
		seenRoots[cr] = true
		info, err := os.Stat(cr)
		if err != nil {
			continue
		}
		if !info.IsDir() {
			if !isExcludedWatchPath(cr, cleanedExcludes) {
				m[cr] = info.ModTime().UnixNano()
			}
			continue
		}
		_ = filepath.WalkDir(cr, func(p string, d os.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			name := d.Name()
			if d.IsDir() {
				if name == ".octopurs" || name == ".octopurs-cache" || name == "output" || name == ".git" || name == "node_modules" || name == "target" || name == ".spago" || name == ".purmeta" {
					return filepath.SkipDir
				}
				if isExcludedWatchPath(p, cleanedExcludes) {
					return filepath.SkipDir
				}
				return nil
			}
			if isExcludedWatchPath(p, cleanedExcludes) {
				return nil
			}
			ext := strings.ToLower(filepath.Ext(name))
			switch ext {
			case ".purs", ".go", ".rs", ".js", ".mjs", ".php", ".erl", ".py", ".java", ".cs", ".fs", ".props", ".rb", ".gemspec", ".toml", ".html", ".css", ".svg":
				if finfo, serr := d.Info(); serr == nil {
					m[p] = finfo.ModTime().UnixNano()
				}
			}
			return nil
		})
	}
	return m
}

func snapshotSourceMtimes(projectDir string) map[string]int64 {
	return snapshotSourceMtimesMulti([]string{projectDir}, nil)
}

func diffSnapshots(prev, curr map[string]int64) string {
	for k, v := range curr {
		if pv, ok := prev[k]; !ok || pv != v {
			return k
		}
	}
	for k := range prev {
		if _, ok := curr[k]; !ok {
			return k
		}
	}
	return ""
}

type devRunningWorker struct {
	spec      WorkerSpec
	listenUri string
	hash      string
	cmd       *exec.Cmd
	stopCh    chan struct{}
	doneCh    chan struct{}
	stopped   atomic.Bool
}

func (dw *devRunningWorker) stop() {
	if dw == nil || dw.stopped.Swap(true) {
		return
	}
	close(dw.stopCh)
	if dw.cmd != nil && dw.cmd.Process != nil {
		terminateProcess(dw.cmd.Process)
		select {
		case <-dw.doneCh:
			return
		case <-time.After(400 * time.Millisecond):
			_ = dw.cmd.Process.Kill()
			<-dw.doneCh
		}
	}
}

func loadBuildManifest(projectDir string, buildDir string) (*buildManifest, error) {
	mPath, _, _ := findBuildManifestPath(projectDir, buildDir)
	raw, err := os.ReadFile(mPath)
	if err != nil {
		return nil, err
	}
	var bm buildManifest
	if err := json.Unmarshal(raw, &bm); err != nil {
		return nil, err
	}
	return &bm, nil
}

func buildDevEnv(projectDir string, buildDir string, runDir string, bm *buildManifest) ([]string, []WorkerSpec) {
	traceVal := "1"
	if envTrace := os.Getenv("OCTO_TRACE"); envTrace != "" {
		traceVal = envTrace
	}
	httpAddr := os.Getenv("OCTO_HTTP_ADDR")
	if httpAddr == "" {
		httpAddr = bm.HttpAddr
	}
	staticDir := os.Getenv("OCTO_STATIC_DIR")
	if staticDir == "" {
		if buildDir != "" {
			staticDir = filepath.Join(buildDir, "public")
		} else {
			staticDir = filepath.Join(projectDir, ".octopurs", "public")
		}
	}

	env := append([]string(nil), os.Environ()...)
	env = append(env, "OCTO_RUN_DIR="+runDir)
	env = append(env, "OCTO_SCHEMA_HASH="+bm.SchemaHash)
	env = append(env, "OCTO_TRACE="+traceVal)
	if httpAddr != "" {
		env = append(env, "OCTO_HTTP_ADDR="+httpAddr)
	}
	if pushBroker := os.Getenv("OCTO_PUSH_BROKER"); pushBroker != "" {
		env = append(env, "OCTO_PUSH_BROKER="+pushBroker)
	} else if bm.PushBroker != "" {
		env = append(env, "OCTO_PUSH_BROKER="+bm.PushBroker)
	}
	env = append(env, "OCTO_STATIC_DIR="+staticDir)
	env = appendNodePathStrings(env, projectDir, bm.NodeModulesDir)
	env = appendBundleGemfileStrings(env, projectDir, bm.Gemfile)
	pushRelaySock := filepath.Join(runDir, "push-gateway.sock")
	env = append(env, "OCTO_PUSH_ADDR=unix://"+pushRelaySock)

	resolved := resolveManifestWorkers(projectDir, bm.Workers)
	for i := range resolved {
		if resolved[i].ListenSock != "" && !strings.HasPrefix(resolved[i].ListenSock, "tcp://") {
			resolved[i].ListenSock = filepath.Join(runDir, resolved[i].Target+".sock")
			env = append(env, "OCTO_ADDR_"+strings.ToUpper(resolved[i].Target)+"=unix://"+resolved[i].ListenSock)
		}
	}
	return env, resolved
}

func DevWatch(projectDir string, buildDir string, runDir string, healthzAddr string, extraWatchDirs []string, extraBuildArgs []string) int64 {
	if runDir == "" {
		runDir = os.Getenv("OCTO_RUN_DIR")
		if runDir == "" {
			runDir = "/tmp/octopurs"
		}
	}
	_ = os.MkdirAll(runDir, 0o700)
	selfBin, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs dev] cannot resolve executable: %v\n", err)
		return 1
	}

	forceNoDaemon := false
	for _, a := range extraBuildArgs {
		if a == "--no-daemon" {
			forceNoDaemon = true
			break
		}
	}
	daemonDir := filepath.Join(os.TempDir(), fmt.Sprintf("octo-devd-%d", os.Getpid()))
	useDevDaemon := !forceNoDaemon && os.Getenv("OCTO_BACKEND_DAEMON") != "0"
	if useDevDaemon {
		_ = os.MkdirAll(daemonDir, 0o700)
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	var shuttingDown atomic.Bool
	var activeBuildMu sync.Mutex
	var activeBuildCmd *exec.Cmd
	stopReqCh := make(chan struct{})
	go func() {
		<-sigCh
		shuttingDown.Store(true)
		activeBuildMu.Lock()
		c := activeBuildCmd
		activeBuildMu.Unlock()
		if c != nil && c.Process != nil {
			killProcessGroup(c.Process)
		}
		close(stopReqCh)
	}()

	cleanupDaemons := func() {
		if useDevDaemon {
			stopCmd := exec.Command(selfBin, "daemon", "stop", projectDir)
			stopCmd.Dir = projectDir
			stopCmd.Env = append(os.Environ(), "OCTO_BACKEND_DAEMON_DIR="+daemonDir)
			_ = stopCmd.Run()
			_ = os.RemoveAll(daemonDir)
		}
	}

	runBuildOnce := func() (*buildManifest, error) {
		if shuttingDown.Load() {
			return nil, errors.New("shutting down")
		}
		args := []string{"build", projectDir, "--dev", "-q"}
		args = append(args, extraBuildArgs...)
		if useDevDaemon {
			args = append(args, "--daemon")
		}
		c := exec.Command(selfBin, args...)
		c.Dir = projectDir
		setProcessGroupSysProcAttr(c)
		if useDevDaemon {
			c.Env = append(os.Environ(), "OCTO_BACKEND_DAEMON=1", "OCTO_BACKEND_DAEMON_DIR="+daemonDir)
		}
		var stdout, stderr bytes.Buffer
		c.Stdout = &stdout
		c.Stderr = &stderr
		if err := c.Start(); err != nil {
			return nil, err
		}
		activeBuildMu.Lock()
		activeBuildCmd = c
		alreadyStopping := shuttingDown.Load()
		activeBuildMu.Unlock()
		if alreadyStopping {
			killProcessGroup(c.Process)
		}
		err := c.Wait()
		activeBuildMu.Lock()
		if activeBuildCmd == c {
			activeBuildCmd = nil
		}
		activeBuildMu.Unlock()
		if err != nil {
			return nil, fmt.Errorf("%s%s", stdout.String(), stderr.String())
		}
		return loadBuildManifest(projectDir, buildDir)
	}

	fmt.Fprintf(os.Stderr, "[octopurs dev] initial build of %s...\n", projectDir)
	bm, err := runBuildOnce()
	if shuttingDown.Load() {
		cleanupOrphanAutoShm(runDir)
		cleanupDaemons()
		_ = os.Remove(filepath.Join(runDir, "manifest.json"))
		return 0
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs dev] initial build failed:\n%v\n", err)
		cleanupDaemons()
		return 1
	}

	var logMu sync.Mutex
	var activeWorkers []*devRunningWorker
	var activeOrch *devRunningWorker
	var healthzSrv *http.Server

	startOne := func(baseEnv []string, w WorkerSpec) (*devRunningWorker, error) {
		listenUri := ""
		if w.ListenSock != "" {
			if strings.HasPrefix(w.ListenSock, "tcp://") || strings.HasPrefix(w.ListenSock, "unix://") {
				listenUri = w.ListenSock
			} else {
				listenUri = "unix://" + w.ListenSock
			}
		}
		cmd := exec.Command(resolveRuntimeCommand(w.Command), w.Args...)
		env := append([]string(nil), baseEnv...)
		env = append(env, "OCTO_SELF="+w.Target)
		env = appendDotNetWorkerEnv(env, w.Target)
		if w.IsOrchestrator {
			env = append(env, "OCTO_PUSH_LISTEN=unix://"+filepath.Join(runDir, "push-gateway.sock"))
		}
		if listenUri != "" {
			env = append(env, "OCTO_LISTEN="+listenUri)
		}
		if w.MaxRequests > 0 {
			env = append(env, "OCTO_MAX_REQUESTS="+strconv.FormatInt(w.MaxRequests, 10))
		}
		if w.MaxMemoryMb > 0 {
			env = append(env, "OCTO_MAX_MEMORY_MB="+strconv.FormatInt(w.MaxMemoryMb, 10))
		}
		cmd.Env = env
		outP, errP, err := startWithOwnedPipes(cmd)
		if err != nil {
			return nil, err
		}
		dw := &devRunningWorker{
			spec:      w,
			listenUri: listenUri,
			hash:      hashWorkerArtifact(w),
			cmd:       cmd,
			stopCh:    make(chan struct{}),
			doneCh:    make(chan struct{}),
		}
		prefix := w.Target
		if w.IsOrchestrator {
			prefix = ""
		}
		go func() {
			defer outP.Close()
			streamPrefixed(outP, os.Stdout, prefix, &logMu)
		}()
		go func() {
			defer errP.Close()
			streamPrefixed(errP, os.Stderr, prefix, &logMu)
		}()
		go func() {
			_ = cmd.Wait()
			close(dw.doneCh)
		}()
		if !w.IsOrchestrator && listenUri != "" {
			if err := waitForReady(listenUri, bm.SchemaHash, 10*time.Second); err != nil {
				dw.stop()
				return nil, err
			}
		}
		return dw, nil
	}

	stopGraph := func() {
		if activeOrch != nil {
			activeOrch.stop()
			activeOrch = nil
		}
		for i := len(activeWorkers) - 1; i >= 0; i-- {
			activeWorkers[i].stop()
		}
		activeWorkers = nil
	}

	startGraph := func(curBm *buildManifest) error {
		baseEnv, resolved := buildDevEnv(projectDir, buildDir, runDir, curBm)
		var mWorkers []runManifestWorker
		for _, w := range resolved {
			if w.IsOrchestrator {
				continue
			}
			dw, err := startOne(baseEnv, w)
			if err != nil {
				stopGraph()
				return err
			}
			activeWorkers = append(activeWorkers, dw)
			if dw.listenUri != "" {
				mWorkers = append(mWorkers, runManifestWorker{Target: w.Target, Uri: dw.listenUri})
			}
		}
		if mb, merr := json.MarshalIndent(runManifest{SchemaHash: curBm.SchemaHash, Workers: mWorkers}, "", "  "); merr == nil {
			_ = os.WriteFile(filepath.Join(runDir, "manifest.json"), mb, 0o644)
		}
		for _, w := range resolved {
			if w.IsOrchestrator {
				dw, err := startOne(baseEnv, w)
				if err != nil {
					stopGraph()
					return err
				}
				activeOrch = dw
			}
		}
		return nil
	}

	if err := startGraph(bm); err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs dev] startup failed: %v\n", err)
		return 1
	}

	if healthzAddr != "" {
		mux := http.NewServeMux()
		mux.HandleFunc("/healthz", func(rw http.ResponseWriter, _ *http.Request) {
			res := CheckManifestHealth(runDir)
			rw.Header().Set("Content-Type", "application/json")
			if res.Ok {
				rw.WriteHeader(http.StatusOK)
				_, _ = rw.Write([]byte(`{"status":"ok"}`))
			} else {
				rw.WriteHeader(http.StatusServiceUnavailable)
				_, _ = rw.Write([]byte(`{"status":"unhealthy"}`))
			}
		})
		healthzSrv = &http.Server{Addr: healthzAddr, Handler: mux}
		go func() { _ = healthzSrv.ListenAndServe() }()
	}

	watchRoots := append([]string{projectDir}, extraWatchDirs...)
	fmt.Fprintf(os.Stderr, "[octopurs dev] watching %s (schema=%s, Ctrl-C to stop)\n", projectDir, bm.SchemaHash[:min(12, len(bm.SchemaHash))])

	prevSnap := snapshotSourceMtimesMulti(watchRoots, nil)
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	finishDevShutdown := func() int64 {
		fmt.Fprintln(os.Stderr, "[octopurs dev] shutting down...")
		if healthzSrv != nil {
			ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
			_ = healthzSrv.Shutdown(ctx)
			cancel()
		}
		stopGraph()
		cleanupOrphanAutoShm(runDir)
		cleanupDaemons()
		_ = os.Remove(filepath.Join(runDir, "manifest.json"))
		return 0
	}

	for {
		select {
		case <-stopReqCh:
			return finishDevShutdown()
		case <-ticker.C:
			currSnap := snapshotSourceMtimesMulti(watchRoots, nil)
			changed := diffSnapshots(prevSnap, currSnap)
			if changed == "" {
				continue
			}
			prevSnap = currSnap
			relChanged, _ := filepath.Rel(projectDir, changed)
			fmt.Fprintf(os.Stderr, "[octopurs dev] change detected (%s); rebuilding...\n", relChanged)
			nextBm, berr := runBuildOnce()
			if shuttingDown.Load() {
				return finishDevShutdown()
			}
			if berr != nil {
				fmt.Fprintf(os.Stderr, "[octopurs dev] rebuild failed (keeping previous runtimes alive):\n%v\n", berr)
				continue
			}
			if nextBm.SchemaHash != bm.SchemaHash {
				oldShort := bm.SchemaHash[:min(12, len(bm.SchemaHash))]
				newShort := nextBm.SchemaHash[:min(12, len(nextBm.SchemaHash))]
				fmt.Fprintf(os.Stderr, "[octopurs dev] schema changed (%s -> %s); restarting full graph...\n", oldShort, newShort)
				stopGraph()
				bm = nextBm
				if serr := startGraph(bm); serr != nil {
					fmt.Fprintf(os.Stderr, "[octopurs dev] full restart failed: %v\n", serr)
				}
				continue
			}

			// Schema unchanged: hot-reload ONLY targets whose compiled artifact changed!
			baseEnv, resolved := buildDevEnv(projectDir, buildDir, runDir, nextBm)
			var reloaded []string
			for _, w := range resolved {
				newHash := hashWorkerArtifact(w)
				if w.IsOrchestrator {
					if activeOrch == nil || activeOrch.hash != newHash {
						if activeOrch != nil {
							activeOrch.stop()
						}
						dw, serr := startOne(baseEnv, w)
						if serr != nil {
							fmt.Fprintf(os.Stderr, "[octopurs dev] restart %s failed: %v\n", w.Target, serr)
						} else {
							activeOrch = dw
							reloaded = append(reloaded, w.Target)
						}
					}
					continue
				}
				foundIdx := -1
				for i, aw := range activeWorkers {
					if aw.spec.Target == w.Target {
						foundIdx = i
						break
					}
				}
				if foundIdx == -1 || activeWorkers[foundIdx].hash != newHash {
					if foundIdx >= 0 {
						activeWorkers[foundIdx].stop()
					}
					dw, serr := startOne(baseEnv, w)
					if serr != nil {
						fmt.Fprintf(os.Stderr, "[octopurs dev] hot-reload %s failed: %v\n", w.Target, serr)
					} else {
						if foundIdx >= 0 {
							activeWorkers[foundIdx] = dw
						} else {
							activeWorkers = append(activeWorkers, dw)
						}
						reloaded = append(reloaded, w.Target)
					}
				}
			}
			bm = nextBm
			if len(reloaded) == 0 {
				fmt.Fprintln(os.Stderr, "[octopurs dev] rebuild OK; frontend/static assets updated (0 backend workers restarted)")
			} else {
				fmt.Fprintf(os.Stderr, "[octopurs dev] hot-reloaded target(s): %s (schema unchanged; untouched workers kept alive)\n", strings.Join(reloaded, ", "))
			}
		}
	}
}

// DevWatchLib watches project sources (including extra_sources roots) and incrementally
// rebuilds embeddable --lib artifacts (Rust crate + @Browser bundle) without spawning
// standalone UDS workers, so an external host (e.g. `cargo tauri dev`) can hot-reload them.
func DevWatchLib(projectDir string, buildDir string, extraWatchDirs []string, excludePaths []string, extraBuildArgs []string) int64 {
	selfBin, err := os.Executable()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs dev --lib] cannot resolve executable: %v\n", err)
		return 1
	}

	forceNoDaemon := false
	for _, a := range extraBuildArgs {
		if a == "--no-daemon" {
			forceNoDaemon = true
			break
		}
	}
	daemonDir := filepath.Join(os.TempDir(), fmt.Sprintf("octo-devd-%d", os.Getpid()))
	useDevDaemon := !forceNoDaemon && os.Getenv("OCTO_BACKEND_DAEMON") != "0"
	if useDevDaemon {
		_ = os.MkdirAll(daemonDir, 0o700)
	}

	cleanupDaemons := func() {
		if useDevDaemon {
			stopCmd := exec.Command(selfBin, "daemon", "stop", projectDir)
			stopCmd.Dir = projectDir
			stopCmd.Env = append(os.Environ(), "OCTO_BACKEND_DAEMON_DIR="+daemonDir)
			_ = stopCmd.Run()
			_ = os.RemoveAll(daemonDir)
		}
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	var shuttingDown atomic.Bool
	var activeBuildMu sync.Mutex
	var activeBuildCmd *exec.Cmd
	stopReqCh := make(chan struct{})
	go func() {
		<-sigCh
		shuttingDown.Store(true)
		activeBuildMu.Lock()
		c := activeBuildCmd
		activeBuildMu.Unlock()
		if c != nil && c.Process != nil {
			killProcessGroup(c.Process)
		}
		close(stopReqCh)
	}()

	runBuildOnce := func() (*buildManifest, time.Duration, error) {
		t0 := time.Now()
		if shuttingDown.Load() {
			return nil, 0, errors.New("shutting down")
		}
		args := []string{"build", projectDir, "--lib", "-q"}
		args = append(args, extraBuildArgs...)
		if useDevDaemon {
			args = append(args, "--daemon")
		}
		c := exec.Command(selfBin, args...)
		c.Dir = projectDir
		setProcessGroupSysProcAttr(c)
		if useDevDaemon {
			c.Env = append(os.Environ(), "OCTO_BACKEND_DAEMON=1", "OCTO_BACKEND_DAEMON_DIR="+daemonDir)
		}
		var stdout, stderr bytes.Buffer
		c.Stdout = &stdout
		c.Stderr = &stderr
		if err := c.Start(); err != nil {
			return nil, time.Since(t0), err
		}
		activeBuildMu.Lock()
		activeBuildCmd = c
		alreadyStopping := shuttingDown.Load()
		activeBuildMu.Unlock()
		if alreadyStopping {
			killProcessGroup(c.Process)
		}
		err := c.Wait()
		activeBuildMu.Lock()
		if activeBuildCmd == c {
			activeBuildCmd = nil
		}
		activeBuildMu.Unlock()
		if err != nil {
			return nil, time.Since(t0), fmt.Errorf("%s%s", stdout.String(), stderr.String())
		}
		bm, merr := loadBuildManifest(projectDir, buildDir)
		return bm, time.Since(t0), merr
	}

	fmt.Fprintf(os.Stderr, "[octopurs dev --lib] initial build of %s...\n", projectDir)
	bm, elapsed, err := runBuildOnce()
	if shuttingDown.Load() {
		cleanupDaemons()
		return 0
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs dev --lib] initial build failed:\n%v\n", err)
		cleanupDaemons()
		return 1
	}

	watchRoots := append([]string{projectDir}, extraWatchDirs...)
	shortHash := bm.SchemaHash[:min(12, len(bm.SchemaHash))]
	fmt.Fprintf(os.Stderr, "[octopurs dev --lib] ready in %dms (schema=%s, watching %d root(s), Ctrl-C to stop)\n",
		elapsed.Milliseconds(), shortHash, len(watchRoots))

	prevSnap := snapshotSourceMtimesMulti(watchRoots, excludePaths)
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	for {
		select {
		case <-stopReqCh:
			fmt.Fprintln(os.Stderr, "[octopurs dev --lib] shutting down...")
			cleanupDaemons()
			return 0
		case <-ticker.C:
			currSnap := snapshotSourceMtimesMulti(watchRoots, excludePaths)
			changed := diffSnapshots(prevSnap, currSnap)
			if changed == "" {
				continue
			}
			prevSnap = currSnap
			relChanged, rerr := filepath.Rel(projectDir, changed)
			if rerr != nil {
				relChanged = changed
			}
			fmt.Fprintf(os.Stderr, "[octopurs dev --lib] change detected (%s); rebuilding...\n", relChanged)
			nextBm, dt, berr := runBuildOnce()
			if shuttingDown.Load() {
				fmt.Fprintln(os.Stderr, "[octopurs dev --lib] shutting down...")
				cleanupDaemons()
				return 0
			}
			if berr != nil {
				fmt.Fprintf(os.Stderr, "[octopurs dev --lib] rebuild failed:\n%v\n", berr)
				continue
			}
			newShort := nextBm.SchemaHash[:min(12, len(nextBm.SchemaHash))]
			if nextBm.SchemaHash != bm.SchemaHash {
				oldShort := bm.SchemaHash[:min(12, len(bm.SchemaHash))]
				fmt.Fprintf(os.Stderr, "[octopurs dev --lib] rebuilt in %dms (schema changed: %s -> %s)\n",
					dt.Milliseconds(), oldShort, newShort)
			} else {
				fmt.Fprintf(os.Stderr, "[octopurs dev --lib] rebuilt in %dms (schema=%s)\n",
					dt.Milliseconds(), newShort)
			}
			bm = nextBm
		}
	}
}

// --- CLI Mode: lazy socket-activation supervisor, optional TTL daemon, and single-binary packaging ---

const (
	octoCliArcMagic = "OCTOARC1"
	octoCliEndMagic = "OCTOCLI1"
	octoCliFooterSz = 64 + 8 + 8
)

type lazyWorkerProxy struct {
	spec         WorkerSpec
	frontPath    string
	realPath     string
	schemaHash   string
	baseEnv      []string
	workerOut    io.Writer
	workerErr    io.Writer
	activeConns  *atomic.Int64
	lastActivity *atomic.Int64
	onActivated  func(*lazyWorkerProxy)

	ln       net.Listener
	mu       sync.Mutex
	started  bool
	cmd      *exec.Cmd
	exited   atomic.Bool
	stopping atomic.Bool
}

func newLazyWorkerProxy(
	spec WorkerSpec,
	frontPath string,
	realPath string,
	schemaHash string,
	baseEnv []string,
	workerOut io.Writer,
	workerErr io.Writer,
	activeConns *atomic.Int64,
	lastActivity *atomic.Int64,
	onActivated func(*lazyWorkerProxy),
) (*lazyWorkerProxy, error) {
	_ = os.Remove(frontPath)
	ln, err := net.Listen("unix", frontPath)
	if err != nil {
		return nil, err
	}
	p := &lazyWorkerProxy{
		spec:         spec,
		frontPath:    frontPath,
		realPath:     realPath,
		schemaHash:   schemaHash,
		baseEnv:      baseEnv,
		workerOut:    workerOut,
		workerErr:    workerErr,
		activeConns:  activeConns,
		lastActivity: lastActivity,
		onActivated:  onActivated,
		ln:           ln,
	}
	go p.acceptLoop()
	return p, nil
}

func (p *lazyWorkerProxy) touch() {
	if p.lastActivity != nil {
		p.lastActivity.Store(time.Now().UnixNano())
	}
}

func (p *lazyWorkerProxy) ensureStarted() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.stopping.Load() {
		return errors.New("lazy proxy shutting down")
	}
	if p.started && !p.exited.Load() {
		return nil
	}
	_ = os.Remove(p.realPath)
	realUri := "unix://" + p.realPath
	cmd := exec.Command(resolveRuntimeCommand(p.spec.Command), p.spec.Args...)
	env := append([]string(nil), p.baseEnv...)
	env = append(env, "OCTO_SELF="+p.spec.Target)
	env = appendDotNetWorkerEnv(env, p.spec.Target)
	env = append(env, "OCTO_LISTEN="+realUri)
	if p.spec.MaxRequests > 0 {
		env = append(env, "OCTO_MAX_REQUESTS="+strconv.FormatInt(p.spec.MaxRequests, 10))
	}
	cmd.Env = env
	cmd.Stdout = p.workerOut
	cmd.Stderr = p.workerErr

	p.exited.Store(false)
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("lazy start %s (%s): %w", p.spec.Target, p.spec.Command, err)
	}
	p.cmd = cmd
	go func(c *exec.Cmd) {
		_ = c.Wait()
		p.exited.Store(true)
	}(cmd)

	if err := waitForReady(realUri, p.schemaHash, 10*time.Second); err != nil {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		return fmt.Errorf("lazy worker %s failed ping readiness: %w", p.spec.Target, err)
	}
	wasStarted := p.started
	p.started = true
	if !wasStarted && p.onActivated != nil {
		p.onActivated(p)
	}
	return nil
}

func (p *lazyWorkerProxy) acceptLoop() {
	for {
		clientConn, err := p.ln.Accept()
		if err != nil {
			return
		}
		go p.handleConn(clientConn)
	}
}

func (p *lazyWorkerProxy) handleConn(clientConn net.Conn) {
	if p.activeConns != nil {
		p.activeConns.Add(1)
		defer p.activeConns.Add(-1)
	}
	p.touch()
	defer p.touch()
	defer func() { _ = clientConn.Close() }()

	if err := p.ensureStarted(); err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs cli] %v\n", err)
		return
	}
	backendConn, err := net.Dial("unix", p.realPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs cli] dial %s failed: %v\n", p.realPath, err)
		return
	}
	defer func() { _ = backendConn.Close() }()

	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(backendConn, clientConn)
		if uc, ok := backendConn.(*net.UnixConn); ok {
			_ = uc.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, backendConn)
		if uc, ok := clientConn.(*net.UnixConn); ok {
			_ = uc.CloseWrite()
		}
		done <- struct{}{}
	}()
	<-done
	<-done
}

func (p *lazyWorkerProxy) isActivated() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.started && !p.exited.Load()
}

func (p *lazyWorkerProxy) stop() {
	p.stopping.Store(true)
	if p.ln != nil {
		_ = p.ln.Close()
	}
	p.mu.Lock()
	cmd := p.cmd
	started := p.started
	p.mu.Unlock()

	if started && cmd != nil && cmd.Process != nil && !p.exited.Load() {
		terminateProcess(cmd.Process)
		deadline := time.Now().Add(300 * time.Millisecond)
		for time.Now().Before(deadline) {
			if p.exited.Load() {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		if !p.exited.Load() {
			_ = cmd.Process.Kill()
		}
	}
	_ = os.Remove(p.frontPath)
	_ = os.Remove(p.realPath)
}

func resolveManifestForCli(projectDir string, buildDir string) (*buildManifest, []WorkerSpec, string, error) {
	mPath, isDistLayout, resolvedBuildDir := findBuildManifestPath(projectDir, buildDir)
	raw, err := os.ReadFile(mPath)
	if err != nil {
		return nil, nil, "", fmt.Errorf("cannot read %s (run 'octopurs build' first): %w", mPath, err)
	}
	var bm buildManifest
	if err := json.Unmarshal(raw, &bm); err != nil {
		return nil, nil, "", fmt.Errorf("invalid build manifest %s: %w", mPath, err)
	}

	resolvedWorkers := resolveManifestWorkers(projectDir, bm.Workers)
	staticDir := filepath.Join(resolvedBuildDir, "public")
	if isDistLayout {
		staticDir = filepath.Join(projectDir, "public")
	}
	return &bm, resolvedWorkers, staticDir, nil
}

func runOrchForegroundCli(orchSpec *WorkerSpec, baseEnv []string, passArgs []string) int64 {
	fullArgs := append(append([]string(nil), orchSpec.Args...), passArgs...)
	orchCmd := exec.Command(resolveRuntimeCommand(orchSpec.Command), fullArgs...)
	orchEnv := append([]string(nil), baseEnv...)
	orchEnv = append(orchEnv, "OCTO_SELF="+orchSpec.Target)
	orchEnv = appendDotNetWorkerEnv(orchEnv, orchSpec.Target)
	orchCmd.Env = orchEnv
	orchCmd.Stdin = os.Stdin
	orchCmd.Stdout = os.Stdout
	orchCmd.Stderr = os.Stderr

	if err := orchCmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs cli] failed to start %s: %v\n", orchSpec.Target, err)
		return 1
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)
	doneCh := make(chan error, 1)
	go func() {
		doneCh <- orchCmd.Wait()
	}()

	var waitErr error
	select {
	case waitErr = <-doneCh:
	case sig := <-sigCh:
		if orchCmd.Process != nil {
			if runtime.GOOS == "windows" {
				_ = orchCmd.Process.Kill()
			} else {
				_ = orchCmd.Process.Signal(sig)
			}
		}
		waitErr = <-doneCh
	}

	if waitErr != nil {
		if ee, ok := waitErr.(*exec.ExitError); ok {
			return int64(ee.ExitCode())
		}
		return 1
	}
	return 0
}

func superviseCliEphemeral(projectDir string, bm *buildManifest, workers []WorkerSpec, staticDir string, eager bool, passArgs []string) int64 {
	cliRunDir, err := os.MkdirTemp("/tmp", "octo-cli-*")
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs cli] mkdtemp failed: %v\n", err)
		return 1
	}
	defer func() { _ = os.RemoveAll(cliRunDir) }()

	traceVal := "0"
	if os.Getenv("OCTO_TRACE") == "1" {
		traceVal = "1"
	}

	baseEnv := append([]string(nil), os.Environ()...)
	baseEnv = append(baseEnv,
		"OCTO_RUN_DIR="+cliRunDir,
		"OCTO_SCHEMA_HASH="+bm.SchemaHash,
		"OCTO_TRACE="+traceVal,
		"OCTO_STATIC_DIR="+staticDir,
	)
	baseEnv = appendNodePathStrings(baseEnv, projectDir, bm.NodeModulesDir)
	baseEnv = appendBundleGemfileStrings(baseEnv, projectDir, bm.Gemfile)
	if bm.HttpAddr != "" && os.Getenv("OCTO_HTTP_ADDR") == "" {
		baseEnv = append(baseEnv, "OCTO_HTTP_ADDR="+bm.HttpAddr)
	}
	if bm.PushBroker != "" && os.Getenv("OCTO_PUSH_BROKER") == "" {
		baseEnv = append(baseEnv, "OCTO_PUSH_BROKER="+bm.PushBroker)
	}

	var orchSpec *WorkerSpec
	var workerSpecs []WorkerSpec
	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			cp := w
			orchSpec = &cp
			continue
		}
		frontPath := filepath.Join(cliRunDir, w.Target+".sock")
		baseEnv = append(baseEnv, "OCTO_ADDR_"+strings.ToUpper(w.Target)+"=unix://"+frontPath)
		workerSpecs = append(workerSpecs, w)
	}
	if orchSpec == nil {
		fmt.Fprintln(os.Stderr, "[octopurs cli] no orchestrator found in manifest")
		return 1
	}

	var actMu sync.Mutex
	var activated []*lazyWorkerProxy
	var allProxies []*lazyWorkerProxy
	var activeConns atomic.Int64
	var lastActivity atomic.Int64
	lastActivity.Store(time.Now().UnixNano())

	for _, w := range workerSpecs {
		frontPath := filepath.Join(cliRunDir, w.Target+".sock")
		realPath := filepath.Join(cliRunDir, w.Target+"-real.sock")
		lp, lerr := newLazyWorkerProxy(
			w, frontPath, realPath, bm.SchemaHash, baseEnv,
			os.Stdout, os.Stderr,
			&activeConns, &lastActivity,
			func(p *lazyWorkerProxy) {
				actMu.Lock()
				activated = append(activated, p)
				actMu.Unlock()
			},
		)
		if lerr != nil {
			for _, prev := range allProxies {
				prev.stop()
			}
			fmt.Fprintf(os.Stderr, "[octopurs cli] listen %s failed: %v\n", frontPath, lerr)
			return 1
		}
		allProxies = append(allProxies, lp)
	}

	defer func() {
		actMu.Lock()
		order := append([]*lazyWorkerProxy(nil), activated...)
		actMu.Unlock()
		stoppedSet := map[*lazyWorkerProxy]bool{}
		for i := len(order) - 1; i >= 0; i-- {
			order[i].stop()
			stoppedSet[order[i]] = true
		}
		for _, p := range allProxies {
			if !stoppedSet[p] {
				p.stop()
			}
		}
	}()

	if eager {
		for _, lp := range allProxies {
			if err := lp.ensureStarted(); err != nil {
				fmt.Fprintf(os.Stderr, "[octopurs cli] eager warmup failed: %v\n", err)
				return 1
			}
		}
	}

	return runOrchForegroundCli(orchSpec, baseEnv, passArgs)
}

func cliDaemonDir(schemaHash string, projectDir string) string {
	h := sha256.Sum256([]byte(schemaHash + "|" + projectDir))
	short := hex.EncodeToString(h[:])[:12]
	return filepath.Join("/tmp", fmt.Sprintf("octo-d-%d-%s", os.Getuid(), short))
}

func sendDaemonCmd(daemonDir string, cmdLine string) (string, error) {
	conn, err := net.DialTimeout("unix", filepath.Join(daemonDir, "daemon.sock"), 250*time.Millisecond)
	if err != nil {
		return "", err
	}
	defer func() { _ = conn.Close() }()
	_ = conn.SetDeadline(time.Now().Add(1 * time.Second))
	if _, err := io.WriteString(conn, cmdLine+"\n"); err != nil {
		return "", err
	}
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(line), nil
}

func runCliDaemonServer() int64 {
	manifestDir := os.Getenv("OCTO_DAEMON_MANIFEST_DIR")
	daemonDir := os.Getenv("OCTO_DAEMON_DIR")
	ttlStr := os.Getenv("OCTO_DAEMON_TTL")
	if manifestDir == "" || daemonDir == "" {
		return 1
	}
	ttl, err := time.ParseDuration(ttlStr)
	if err != nil || ttl <= 0 {
		ttl = 5 * time.Minute
	}

	bm, workers, staticDir, err := resolveManifestForCli(manifestDir, os.Getenv("OCTO_DAEMON_BUILD_DIR"))
	if err != nil {
		return 1
	}
	if err := os.MkdirAll(daemonDir, 0o700); err != nil {
		return 1
	}

	logFile, err := os.OpenFile(filepath.Join(daemonDir, "daemon.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	var logOut io.Writer = io.Discard
	if err == nil {
		defer func() { _ = logFile.Close() }()
		logOut = logFile
	}

	ctlPath := filepath.Join(daemonDir, "daemon.sock")
	_ = os.Remove(ctlPath)
	ctlLn, err := net.Listen("unix", ctlPath)
	if err != nil {
		return 1
	}

	baseEnv := append([]string(nil), os.Environ()...)
	baseEnv = append(baseEnv,
		"OCTO_INTERNAL_CLI_DAEMON=",
		"OCTO_RUN_DIR="+daemonDir,
		"OCTO_SCHEMA_HASH="+bm.SchemaHash,
		"OCTO_TRACE=0",
		"OCTO_STATIC_DIR="+staticDir,
	)
	baseEnv = appendNodePathStrings(baseEnv, manifestDir, bm.NodeModulesDir)
	baseEnv = appendBundleGemfileStrings(baseEnv, manifestDir, bm.Gemfile)

	var workerSpecs []WorkerSpec
	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			continue
		}
		frontPath := filepath.Join(daemonDir, w.Target+".sock")
		baseEnv = append(baseEnv, "OCTO_ADDR_"+strings.ToUpper(w.Target)+"=unix://"+frontPath)
		workerSpecs = append(workerSpecs, w)
	}

	var activeConns atomic.Int64
	var lastActivity atomic.Int64
	lastActivity.Store(time.Now().UnixNano())

	var actMu sync.Mutex
	var activated []*lazyWorkerProxy
	var allProxies []*lazyWorkerProxy

	for _, w := range workerSpecs {
		frontPath := filepath.Join(daemonDir, w.Target+".sock")
		realPath := filepath.Join(daemonDir, w.Target+"-real.sock")
		lp, lerr := newLazyWorkerProxy(
			w, frontPath, realPath, bm.SchemaHash, baseEnv,
			logOut, logOut,
			&activeConns, &lastActivity,
			func(p *lazyWorkerProxy) {
				actMu.Lock()
				activated = append(activated, p)
				actMu.Unlock()
			},
		)
		if lerr != nil {
			for _, prev := range allProxies {
				prev.stop()
			}
			_ = ctlLn.Close()
			return 1
		}
		allProxies = append(allProxies, lp)
	}

	if os.Getenv("OCTO_DAEMON_EAGER") == "1" {
		for _, lp := range allProxies {
			if err := lp.ensureStarted(); err != nil {
				for _, prev := range allProxies {
					prev.stop()
				}
				_ = ctlLn.Close()
				return 1
			}
		}
	}

	stopCh := make(chan struct{})
	var stopOnce sync.Once
	triggerStop := func() {
		stopOnce.Do(func() {
			close(stopCh)
			_ = ctlLn.Close()
		})
	}

	go func() {
		for {
			c, aerr := ctlLn.Accept()
			if aerr != nil {
				return
			}
			go func(conn net.Conn) {
				defer func() { _ = conn.Close() }()
				_ = conn.SetDeadline(time.Now().Add(1 * time.Second))
				line, _ := bufio.NewReader(conn).ReadString('\n')
				cmd := strings.TrimSpace(line)
				lastActivity.Store(time.Now().UnixNano())
				switch cmd {
				case "TOUCH":
					_, _ = io.WriteString(conn, "OK\n")
				case "STATS":
					var names []string
					for _, p := range allProxies {
						if p.isActivated() {
							names = append(names, p.spec.Target)
						}
					}
					payload, _ := json.Marshal(map[string]any{
						"pid":       os.Getpid(),
						"activated": names,
						"ttl":       ttl.String(),
					})
					_, _ = conn.Write(append(payload, '\n'))
				case "STOP":
					_, _ = io.WriteString(conn, "OK\n")
					triggerStop()
				default:
					_, _ = io.WriteString(conn, "ERR\n")
				}
			}(c)
		}
	}()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	tick := ttl / 4
	if tick > 500*time.Millisecond {
		tick = 500 * time.Millisecond
	}
	if tick < 50*time.Millisecond {
		tick = 50 * time.Millisecond
	}
	ticker := time.NewTicker(tick)
	defer ticker.Stop()

	for {
		select {
		case <-stopCh:
			goto shutdown
		case <-sigCh:
			triggerStop()
			goto shutdown
		case <-ticker.C:
			last := time.Unix(0, lastActivity.Load())
			if activeConns.Load() == 0 && time.Since(last) >= ttl {
				triggerStop()
				goto shutdown
			}
		}
	}

shutdown:
	actMu.Lock()
	order := append([]*lazyWorkerProxy(nil), activated...)
	actMu.Unlock()
	stoppedSet := map[*lazyWorkerProxy]bool{}
	for i := len(order) - 1; i >= 0; i-- {
		order[i].stop()
		stoppedSet[order[i]] = true
	}
	for _, p := range allProxies {
		if !stoppedSet[p] {
			p.stop()
		}
	}
	_ = os.RemoveAll(daemonDir)
	return 0
}

func ServeCliManifest(projectDir string, buildDir string, startupOverride string, shutdownGraceOverride int64, passArgs []string) int64 {
	_ = shutdownGraceOverride
	bm, workers, staticDir, err := resolveManifestForCli(projectDir, buildDir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[octopurs cli] %v\n", err)
		return 1
	}

	eager := resolveStartupMode(startupOverride, bm.Startup, "lazy") == "eager"

	ttlStr := bm.CliDaemonTtl
	if envTtl, ok := os.LookupEnv("OCTO_CLI_DAEMON_TTL"); ok {
		ttlStr = strings.TrimSpace(envTtl)
	}
	var ttl time.Duration
	if ttlStr != "" && ttlStr != "0" && ttlStr != "off" && ttlStr != "false" {
		if d, derr := time.ParseDuration(ttlStr); derr == nil && d > 0 {
			ttl = d
		}
	}

	if ttl <= 0 {
		return superviseCliEphemeral(projectDir, bm, workers, staticDir, eager, passArgs)
	}

	// Warm daemon mode with automatic idle TTL shutdown
	dDir := cliDaemonDir(bm.SchemaHash, projectDir)
	if resp, derr := sendDaemonCmd(dDir, "TOUCH"); derr != nil || resp != "OK" {
		selfBin, serr := os.Executable()
		if serr != nil {
			return superviseCliEphemeral(projectDir, bm, workers, staticDir, eager, passArgs)
		}
		_ = os.MkdirAll(dDir, 0o700)
		dCmd := exec.Command(selfBin)
		dEnv := append([]string(nil), os.Environ()...)
		eagerEnv := "0"
		if eager {
			eagerEnv = "1"
		}
		dEnv = append(dEnv,
			"OCTO_INTERNAL_CLI_DAEMON=1",
			"OCTO_DAEMON_MANIFEST_DIR="+projectDir,
			"OCTO_DAEMON_BUILD_DIR="+buildDir,
			"OCTO_DAEMON_DIR="+dDir,
			"OCTO_DAEMON_TTL="+ttl.String(),
			"OCTO_DAEMON_EAGER="+eagerEnv,
		)
		dCmd.Env = dEnv
		setDetachSysProcAttr(dCmd)
		if devNull, nerr := os.OpenFile(os.DevNull, os.O_RDWR, 0); nerr == nil {
			dCmd.Stdin = devNull
			dCmd.Stdout = devNull
			dCmd.Stderr = devNull
			_ = dCmd.Start()
			_ = devNull.Close()
		} else {
			_ = dCmd.Start()
		}
		ready := false
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			if resp2, err2 := sendDaemonCmd(dDir, "TOUCH"); err2 == nil && resp2 == "OK" {
				ready = true
				break
			}
			time.Sleep(15 * time.Millisecond)
		}
		if !ready {
			return superviseCliEphemeral(projectDir, bm, workers, staticDir, eager, passArgs)
		}
	}

	traceVal := "0"
	if os.Getenv("OCTO_TRACE") == "1" {
		traceVal = "1"
	}
	baseEnv := append([]string(nil), os.Environ()...)
	baseEnv = append(baseEnv,
		"OCTO_RUN_DIR="+dDir,
		"OCTO_SCHEMA_HASH="+bm.SchemaHash,
		"OCTO_TRACE="+traceVal,
		"OCTO_STATIC_DIR="+staticDir,
	)
	baseEnv = appendNodePathStrings(baseEnv, projectDir, bm.NodeModulesDir)
	baseEnv = appendBundleGemfileStrings(baseEnv, projectDir, bm.Gemfile)

	var orchSpec *WorkerSpec
	for i := range workers {
		w := workers[i]
		if w.IsOrchestrator {
			cp := w
			orchSpec = &cp
			continue
		}
		frontPath := filepath.Join(dDir, w.Target+".sock")
		baseEnv = append(baseEnv, "OCTO_ADDR_"+strings.ToUpper(w.Target)+"=unix://"+frontPath)
	}
	if orchSpec == nil {
		fmt.Fprintln(os.Stderr, "[octopurs cli] no orchestrator found in manifest")
		return 1
	}

	code := runOrchForegroundCli(orchSpec, baseEnv, passArgs)
	_, _ = sendDaemonCmd(dDir, "TOUCH")
	return code
}

// PackageCliBinary builds a single self-extracting CLI executable by appending a
// tar.gz archive of `distDir` (excluding the redundant inner `octopurs` binary)
// plus a fixed 80-byte footer (`schemaHash` + `archiveLen` + `"OCTOCLI1"`) to a
// copy of the `octopurs` executable.
func PackageCliBinary(distDir string, outPath string, schemaHash string) string {
	selfBin, err := os.Executable()
	if err != nil {
		return "cannot locate octopurs executable: " + err.Error()
	}

	var arcBuf bytes.Buffer
	gz, err := gzip.NewWriterLevel(&arcBuf, gzip.BestSpeed)
	if err != nil {
		return "gzip init failed: " + err.Error()
	}
	tw := tar.NewWriter(gz)

	walkErr := filepath.WalkDir(distDir, func(p string, d os.DirEntry, werr error) error {
		if werr != nil {
			return werr
		}
		rel, rerr := filepath.Rel(distDir, p)
		if rerr != nil || rel == "." {
			return nil
		}
		// Skip the redundant inner octopurs supervisor binary (outer binary IS octopurs)
		if rel == "octopurs" {
			return nil
		}
		info, ierr := d.Info()
		if ierr != nil {
			return ierr
		}
		if d.IsDir() {
			hdr := &tar.Header{
				Name:     filepath.ToSlash(rel) + "/",
				Mode:     0o755,
				Typeflag: tar.TypeDir,
			}
			return tw.WriteHeader(hdr)
		}
		hdr := &tar.Header{
			Name:     filepath.ToSlash(rel),
			Mode:     int64(info.Mode().Perm()),
			Size:     info.Size(),
			Typeflag: tar.TypeReg,
		}
		if err := tw.WriteHeader(hdr); err != nil {
			return err
		}
		f, ferr := os.Open(p)
		if ferr != nil {
			return ferr
		}
		_, cerr := io.Copy(tw, f)
		_ = f.Close()
		return cerr
	})
	if walkErr != nil {
		return "tar pack failed: " + walkErr.Error()
	}
	if err := tw.Close(); err != nil {
		return "tar close failed: " + err.Error()
	}
	if err := gz.Close(); err != nil {
		return "gzip close failed: " + err.Error()
	}

	if dir := filepath.Dir(outPath); dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return "mkdir failed: " + err.Error()
		}
	}

	tmpOut := outPath + ".tmp"
	srcFile, err := os.Open(selfBin)
	if err != nil {
		return "open self binary failed: " + err.Error()
	}
	defer func() { _ = srcFile.Close() }()

	dstFile, err := os.OpenFile(tmpOut, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o755)
	if err != nil {
		return "create output binary failed: " + err.Error()
	}
	if _, err := io.Copy(dstFile, srcFile); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(tmpOut)
		return "copy base binary failed: " + err.Error()
	}
	if _, err := dstFile.Write([]byte(octoCliArcMagic)); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(tmpOut)
		return "write arc magic failed: " + err.Error()
	}
	arcBytes := arcBuf.Bytes()
	if _, err := dstFile.Write(arcBytes); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(tmpOut)
		return "write archive failed: " + err.Error()
	}
	bundleSum := sha256.Sum256(arcBytes)
	bundleHash := hex.EncodeToString(bundleSum[:])
	var footer [octoCliFooterSz]byte
	copy(footer[0:64], bundleHash)
	binary.LittleEndian.PutUint64(footer[64:72], uint64(len(arcBytes)))
	copy(footer[72:80], octoCliEndMagic)
	if _, err := dstFile.Write(footer[:]); err != nil {
		_ = dstFile.Close()
		_ = os.Remove(tmpOut)
		return "write footer failed: " + err.Error()
	}
	if err := dstFile.Close(); err != nil {
		_ = os.Remove(tmpOut)
		return "close output binary failed: " + err.Error()
	}
	if err := os.Rename(tmpOut, outPath); err != nil {
		_ = os.Remove(tmpOut)
		return "rename output binary failed: " + err.Error()
	}
	return ""
}

func extractTarGzAtomic(r io.Reader, targetDir string) error {
	readyMarker := filepath.Join(targetDir, ".ready")
	if _, err := os.Stat(readyMarker); err == nil {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(targetDir), 0o755); err != nil {
		return err
	}
	tmpDir := fmt.Sprintf("%s.tmp-%d-%d", targetDir, os.Getpid(), time.Now().UnixNano())
	if err := os.MkdirAll(tmpDir, 0o755); err != nil {
		return err
	}
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.RemoveAll(tmpDir)
		}
	}()

	gz, err := gzip.NewReader(r)
	if err != nil {
		return err
	}
	defer func() { _ = gz.Close() }()

	tr := tar.NewReader(gz)
	cleanRoot := filepath.Clean(tmpDir)
	for {
		hdr, terr := tr.Next()
		if terr == io.EOF {
			break
		}
		if terr != nil {
			return terr
		}
		cleanName := filepath.Clean(filepath.FromSlash(hdr.Name))
		if filepath.IsAbs(cleanName) || strings.HasPrefix(cleanName, "..") {
			return fmt.Errorf("unsafe tar entry: %s", hdr.Name)
		}
		dst := filepath.Join(cleanRoot, cleanName)
		if dst != cleanRoot && !strings.HasPrefix(dst, cleanRoot+string(os.PathSeparator)) {
			return fmt.Errorf("tar entry escapes root: %s", hdr.Name)
		}
		switch hdr.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(dst, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
				return err
			}
			mode := os.FileMode(hdr.Mode) & 0o777
			if mode == 0 {
				mode = 0o644
			}
			out, oerr := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
			if oerr != nil {
				return oerr
			}
			if _, cerr := io.Copy(out, tr); cerr != nil {
				_ = out.Close()
				return cerr
			}
			if cerr := out.Close(); cerr != nil {
				return cerr
			}
		}
	}

	if err := os.WriteFile(filepath.Join(tmpDir, ".ready"), []byte("ok\n"), 0o644); err != nil {
		return err
	}
	if err := os.Rename(tmpDir, targetDir); err != nil {
		// Another concurrent invocation may have won the extraction race
		if _, serr := os.Stat(readyMarker); serr == nil {
			return nil
		}
		return err
	}
	cleanupTmp = false
	return nil
}

// MaybeRunBundledCliOrDaemon runs either the detached TTL daemon server
// (`OCTO_INTERNAL_CLI_DAEMON=1`) or an embedded single-binary CLI bundle
// (`OCTOCLI1` trailer at EOF). Returns -1 for normal compiler invocations.
func MaybeRunBundledCliOrDaemon() int64 {
	if os.Getenv("OCTO_INTERNAL_CLI_DAEMON") == "1" {
		return runCliDaemonServer()
	}
	selfBin, err := os.Executable()
	if err != nil {
		return -1
	}
	f, err := os.Open(selfBin)
	if err != nil {
		return -1
	}
	defer func() { _ = f.Close() }()

	st, err := f.Stat()
	if err != nil || st.Size() < octoCliFooterSz+8 {
		return -1
	}
	var footer [octoCliFooterSz]byte
	if _, err := f.ReadAt(footer[:], st.Size()-octoCliFooterSz); err != nil {
		return -1
	}
	if string(footer[72:80]) != octoCliEndMagic {
		return -1
	}
	schemaHash := strings.TrimRight(string(footer[0:64]), "\x00")
	arcLen := binary.LittleEndian.Uint64(footer[64:72])
	arcStart := st.Size() - octoCliFooterSz - int64(arcLen) - 8
	if arcStart < 0 {
		return -1
	}
	var arcMagic [8]byte
	if _, err := f.ReadAt(arcMagic[:], arcStart); err != nil || string(arcMagic[:]) != octoCliArcMagic {
		return -1
	}

	cacheBase, cerr := os.UserCacheDir()
	if cerr != nil || cacheBase == "" {
		cacheBase = os.TempDir()
	}
	shortHash := schemaHash
	if len(shortHash) > 16 {
		shortHash = shortHash[:16]
	}
	if shortHash == "" {
		shortHash = "bundle"
	}
	cacheDir := filepath.Join(cacheBase, "octopurs-cli", shortHash)
	if _, serr := os.Stat(filepath.Join(cacheDir, ".ready")); serr != nil {
		sr := io.NewSectionReader(f, arcStart+8, int64(arcLen))
		if err := extractTarGzAtomic(sr, cacheDir); err != nil {
			fmt.Fprintf(os.Stderr, "[octopurs cli] failed to extract bundle: %v\n", err)
			return 1
		}
	}
	return ServeCliManifest(cacheDir, "", "", 0, os.Args[1:])
}

// --- Backend capability probing & persistent daemon socket helpers ---

var (
	backendCapMu    sync.Mutex
	backendCapCache = map[string]bool{}
)

func backendCapDiskPath() string {
	dir := os.Getenv("OCTOPURS_CACHE_DIR")
	if dir == "" {
		if h := os.Getenv("HOME"); h != "" {
			dir = filepath.Join(h, ".cache", "octopurs")
		} else {
			dir = filepath.Join(os.TempDir(), "octopurs-cache")
		}
	}
	return filepath.Join(dir, "backend-caps-v1.json")
}

func BackendSupportsFlag(binPath string, flag string) bool {
	if binPath == "" || flag == "" {
		return false
	}
	st, err := os.Stat(binPath)
	if err != nil {
		return false
	}
	var natMtime, natSize, jsMtime, jsSize int64
	if stN, nerr := os.Stat(binPath + "-native"); nerr == nil {
		natMtime, natSize = stN.ModTime().UnixNano(), stN.Size()
	}
	if stJ, jerr := os.Stat(binPath + ".js"); jerr == nil {
		jsMtime, jsSize = stJ.ModTime().UnixNano(), stJ.Size()
	}
	cacheKey := fmt.Sprintf("%s|%d|%d|%d|%d|%d|%d|%s", binPath, st.ModTime().UnixNano(), st.Size(), natMtime, natSize, jsMtime, jsSize, flag)
	backendCapMu.Lock()
	if len(backendCapCache) == 0 {
		if raw, rerr := os.ReadFile(backendCapDiskPath()); rerr == nil {
			_ = json.Unmarshal(raw, &backendCapCache)
		}
	}
	if v, ok := backendCapCache[cacheKey]; ok {
		backendCapMu.Unlock()
		return v
	}
	backendCapMu.Unlock()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	hBin, hArgs := normalizeCommand(binPath, []string{"--help"})
	cmd := exec.CommandContext(ctx, hBin, hArgs...)
	out, _ := cmd.CombinedOutput()
	supported := bytes.Contains(out, []byte(flag))

	backendCapMu.Lock()
	backendCapCache[cacheKey] = supported
	if raw, merr := json.Marshal(backendCapCache); merr == nil {
		dp := backendCapDiskPath()
		_ = os.MkdirAll(filepath.Dir(dp), 0o755)
		_ = os.WriteFile(dp, raw, 0o644)
	}
	backendCapMu.Unlock()
	return supported
}

func resolveBackendDaemonDir(projectDir string) string {
	if envDir := strings.TrimSpace(os.Getenv("OCTO_BACKEND_DAEMON_DIR")); envDir != "" {
		_ = os.MkdirAll(envDir, 0o700)
		return envDir
	}
	absProj, err := filepath.Abs(projectDir)
	if err != nil {
		absProj = projectDir
	}
	sum := sha256.Sum256([]byte(absProj))
	dir := filepath.Join(os.TempDir(), "octo-bd-"+hex.EncodeToString(sum[:5]))
	_ = os.MkdirAll(dir, 0o700)
	return dir
}

func BackendDaemonSocket(projectDir string, target string) string {
	dir := resolveBackendDaemonDir(projectDir)
	t := target
	if t == "browser" {
		t = "js"
	}
	return filepath.Join(dir, t+".sock")
}

func StopBackendDaemons(projectDir string, bins []KeyVal) int64 {
	dir := resolveBackendDaemonDir(projectDir)
	var wg sync.WaitGroup
	var stopped atomic.Int64
	for _, kv := range bins {
		sock := filepath.Join(dir, kv.K+".sock")
		if _, err := os.Stat(sock); err != nil {
			continue
		}
		wg.Add(1)
		go func(binPath string, sockPath string) {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			sBin, sArgs := normalizeCommand(binPath, []string{"daemon", "stop", "--socket", sockPath})
			cmd := exec.CommandContext(ctx, sBin, sArgs...)
			_ = cmd.Run()
			_ = os.Remove(sockPath)
			stopped.Add(1)
		}(kv.V, sock)
	}
	wg.Wait()
	return stopped.Load()
}

func BackendDaemonStatus(projectDir string, bins []KeyVal) string {
	dir := resolveBackendDaemonDir(projectDir)
	var sb strings.Builder
	fmt.Fprintf(&sb, "octopurs backend daemons (%s):\n", dir)
	for _, kv := range bins {
		sock := filepath.Join(dir, kv.K+".sock")
		if _, err := os.Stat(sock); err != nil {
			fmt.Fprintf(&sb, "  %-8s stopped\n", kv.K)
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		stBin, stArgs := normalizeCommand(kv.V, []string{"daemon", "status", "--socket", sock})
		cmd := exec.CommandContext(ctx, stBin, stArgs...)
		out, err := cmd.CombinedOutput()
		cancel()
		line := strings.TrimSpace(string(out))
		if err != nil {
			fmt.Fprintf(&sb, "  %-8s stale (%s)\n", kv.K, sock)
		} else if line != "" {
			fmt.Fprintf(&sb, "  %-8s running (%s)\n", kv.K, line)
		} else {
			fmt.Fprintf(&sb, "  %-8s running (%s)\n", kv.K, sock)
		}
	}
	return sb.String()
}

// --- corefn.pack v1 ("CFPK") binary IR encoder & reader ---

type packModRecord struct {
	nameId uint32
	pathId uint32
	hash   [32]byte
	body   []byte
}

type PackBuilder struct {
	strIdx  map[string]uint32
	strs    []string
	mods    []packModRecord
	curName uint32
	curPath uint32
	curBody []byte
}

type PackWriteSummary struct {
	Bytes     int64
	Modules   int64
	Strings   int64
	SliceHash string
}

type PackDirEntry struct {
	Name   string
	Path   string
	Hash   string
	Offset int64
	Length int64
}

type PackHeaderInfo struct {
	Ok          bool
	Error       string
	Version     int64
	Flags       int64
	ModuleCount int64
	StrtabOff   int64
	FileBytes   int64
	Entries     []PackDirEntry
}

type PackReader struct {
	data    []byte
	pos     int
	end     int
	errMsg  string
	header  PackHeaderInfo
	strings []string
}

func PackBuilderNew() *PackBuilder {
	return &PackBuilder{
		strIdx:  make(map[string]uint32, 2048),
		strs:    make([]string, 0, 2048),
		mods:    make([]packModRecord, 0, 128),
		curBody: make([]byte, 0, 4096),
	}
}

func (pb *PackBuilder) intern(s string) uint32 {
	if id, ok := pb.strIdx[s]; ok {
		return id
	}
	id := uint32(len(pb.strs))
	pb.strIdx[s] = id
	pb.strs = append(pb.strs, s)
	return id
}

func PackBeginModule(pb *PackBuilder, name string, path string) {
	pb.curName = pb.intern(name)
	pb.curPath = pb.intern(path)
	pb.curBody = pb.curBody[:0]
}

func PackEndModule(pb *PackBuilder) {
	bodyCopy := make([]byte, len(pb.curBody))
	copy(bodyCopy, pb.curBody)
	sum := sha256.Sum256(bodyCopy)
	pb.mods = append(pb.mods, packModRecord{
		nameId: pb.curName,
		pathId: pb.curPath,
		hash:   sum,
		body:   bodyCopy,
	})
}

func PackWriteU8(pb *PackBuilder, v int64) {
	pb.curBody = append(pb.curBody, byte(v&0xff))
}

func PackWriteI32(pb *PackBuilder, v int64) {
	var tmp [4]byte
	binary.LittleEndian.PutUint32(tmp[:], uint32(int32(v)))
	pb.curBody = append(pb.curBody, tmp[:]...)
}

func PackWriteF64(pb *PackBuilder, v float64) {
	var tmp [8]byte
	binary.LittleEndian.PutUint64(tmp[:], math.Float64bits(v))
	pb.curBody = append(pb.curBody, tmp[:]...)
}

func PackWriteStr(pb *PackBuilder, s string) {
	id := pb.intern(s)
	var tmp [4]byte
	binary.LittleEndian.PutUint32(tmp[:], id)
	pb.curBody = append(pb.curBody, tmp[:]...)
}

func PackFinishToFile(pb *PackBuilder, outPath string) PackWriteSummary {
	nMods := len(pb.mods)
	dirStart := 16
	bodyStart := dirStart + nMods*48
	totalBodies := 0
	for i := range pb.mods {
		totalBodies += len(pb.mods[i].body)
	}
	strtabOff := bodyStart + totalBodies
	strtabSize := 4
	for _, s := range pb.strs {
		strtabSize += 4 + len(s)
	}
	totalSize := strtabOff + strtabSize
	out := make([]byte, totalSize)

	// 16-byte CFPK v1 header
	copy(out[0:4], "CFPK")
	binary.LittleEndian.PutUint16(out[4:6], 1)
	binary.LittleEndian.PutUint16(out[6:8], 0)
	binary.LittleEndian.PutUint32(out[8:12], uint32(nMods))
	binary.LittleEndian.PutUint32(out[12:16], uint32(strtabOff))

	// N * 48-byte module directory + bodies + combined slice SHA-256
	sliceH := sha256.New()
	curOff := bodyStart
	for i, m := range pb.mods {
		dOff := dirStart + i*48
		binary.LittleEndian.PutUint32(out[dOff:dOff+4], m.nameId)
		binary.LittleEndian.PutUint32(out[dOff+4:dOff+8], m.pathId)
		copy(out[dOff+8:dOff+40], m.hash[:])
		binary.LittleEndian.PutUint32(out[dOff+40:dOff+44], uint32(curOff))
		binary.LittleEndian.PutUint32(out[dOff+44:dOff+48], uint32(len(m.body)))
		copy(out[curOff:curOff+len(m.body)], m.body)
		curOff += len(m.body)
		_, _ = io.WriteString(sliceH, pb.strs[m.nameId]+"\x00")
		_, _ = sliceH.Write(m.hash[:])
	}

	// String table at strtabOff
	pos := strtabOff
	binary.LittleEndian.PutUint32(out[pos:pos+4], uint32(len(pb.strs)))
	pos += 4
	for _, s := range pb.strs {
		binary.LittleEndian.PutUint32(out[pos:pos+4], uint32(len(s)))
		pos += 4
		copy(out[pos:pos+len(s)], s)
		pos += len(s)
	}

	if outPath != "" {
		_ = os.MkdirAll(filepath.Dir(outPath), 0o755)
		needWrite := true
		if existing, rerr := os.ReadFile(outPath); rerr == nil && bytes.Equal(existing, out) {
			needWrite = false
		}
		if needWrite {
			tmpPath := outPath + ".tmp"
			if werr := os.WriteFile(tmpPath, out, 0o644); werr == nil {
				_ = os.Rename(tmpPath, outPath)
			}
		}
	}

	return PackWriteSummary{
		Bytes:     int64(totalSize),
		Modules:   int64(nMods),
		Strings:   int64(len(pb.strs)),
		SliceHash: hex.EncodeToString(sliceH.Sum(nil)),
	}
}

func PackOpenFile(path string) *PackReader {
	pr := &PackReader{}
	raw, err := os.ReadFile(path)
	if err != nil {
		pr.errMsg = err.Error()
		pr.header.Error = pr.errMsg
		return pr
	}
	if len(raw) < 16 {
		pr.errMsg = "corefn.pack truncated header"
		pr.header.Error = pr.errMsg
		return pr
	}
	if string(raw[0:4]) != "CFPK" {
		pr.errMsg = "corefn.pack invalid magic"
		pr.header.Error = pr.errMsg
		return pr
	}
	ver := binary.LittleEndian.Uint16(raw[4:6])
	flags := binary.LittleEndian.Uint16(raw[6:8])
	modCount := int(binary.LittleEndian.Uint32(raw[8:12]))
	strtabOff := int(binary.LittleEndian.Uint32(raw[12:16]))
	if ver != 1 {
		pr.errMsg = fmt.Sprintf("corefn.pack unsupported version %d", ver)
		pr.header.Error = pr.errMsg
		return pr
	}
	if strtabOff < 16+modCount*48 || strtabOff+4 > len(raw) {
		pr.errMsg = "corefn.pack invalid strtab offset"
		pr.header.Error = pr.errMsg
		return pr
	}

	// Parse string table
	sPos := strtabOff
	strCount := int(binary.LittleEndian.Uint32(raw[sPos : sPos+4]))
	sPos += 4
	strs := make([]string, strCount)
	for i := 0; i < strCount; i++ {
		if sPos+4 > len(raw) {
			pr.errMsg = "corefn.pack truncated string table"
			pr.header.Error = pr.errMsg
			return pr
		}
		slen := int(binary.LittleEndian.Uint32(raw[sPos : sPos+4]))
		sPos += 4
		if sPos+slen > len(raw) {
			pr.errMsg = "corefn.pack truncated string bytes"
			pr.header.Error = pr.errMsg
			return pr
		}
		strs[i] = string(raw[sPos : sPos+slen])
		sPos += slen
	}

	// Parse module directory
	entries := make([]PackDirEntry, modCount)
	for i := 0; i < modCount; i++ {
		dOff := 16 + i*48
		nameId := int(binary.LittleEndian.Uint32(raw[dOff : dOff+4]))
		pathId := int(binary.LittleEndian.Uint32(raw[dOff+4 : dOff+8]))
		hashHex := hex.EncodeToString(raw[dOff+8 : dOff+40])
		bodyOff := int(binary.LittleEndian.Uint32(raw[dOff+40 : dOff+44]))
		bodyLen := int(binary.LittleEndian.Uint32(raw[dOff+44 : dOff+48]))
		if nameId >= strCount || pathId >= strCount || bodyOff+bodyLen > strtabOff {
			pr.errMsg = fmt.Sprintf("corefn.pack corrupt directory entry %d", i)
			pr.header.Error = pr.errMsg
			return pr
		}
		entries[i] = PackDirEntry{
			Name:   strs[nameId],
			Path:   strs[pathId],
			Hash:   hashHex,
			Offset: int64(bodyOff),
			Length: int64(bodyLen),
		}
	}

	pr.data = raw
	pr.strings = strs
	pr.header = PackHeaderInfo{
		Ok:          true,
		Version:     int64(ver),
		Flags:       int64(flags),
		ModuleCount: int64(modCount),
		StrtabOff:   int64(strtabOff),
		FileBytes:   int64(len(raw)),
		Entries:     entries,
	}
	return pr
}

func PackHeaderInfoImpl(pr *PackReader) PackHeaderInfo {
	return pr.header
}

func PackSeekModule(pr *PackReader, idx int64) bool {
	if !pr.header.Ok || idx < 0 || int(idx) >= len(pr.header.Entries) {
		pr.errMsg = fmt.Sprintf("corefn.pack invalid module index %d", idx)
		return false
	}
	e := pr.header.Entries[idx]
	pr.pos = int(e.Offset)
	pr.end = int(e.Offset + e.Length)
	pr.errMsg = ""
	return true
}

func PackReadU8(pr *PackReader) int64 {
	if pr.errMsg != "" || pr.pos+1 > pr.end {
		if pr.errMsg == "" {
			pr.errMsg = "corefn.pack EOF reading u8"
		}
		return 0
	}
	v := int64(pr.data[pr.pos])
	pr.pos++
	return v
}

func PackReadI32(pr *PackReader) int64 {
	if pr.errMsg != "" || pr.pos+4 > pr.end {
		if pr.errMsg == "" {
			pr.errMsg = "corefn.pack EOF reading i32"
		}
		return 0
	}
	v := int64(int32(binary.LittleEndian.Uint32(pr.data[pr.pos : pr.pos+4])))
	pr.pos += 4
	return v
}

func PackReadF64(pr *PackReader) float64 {
	if pr.errMsg != "" || pr.pos+8 > pr.end {
		if pr.errMsg == "" {
			pr.errMsg = "corefn.pack EOF reading f64"
		}
		return 0
	}
	v := math.Float64frombits(binary.LittleEndian.Uint64(pr.data[pr.pos : pr.pos+8]))
	pr.pos += 8
	return v
}

func PackReadStr(pr *PackReader) string {
	if pr.errMsg != "" || pr.pos+4 > pr.end {
		if pr.errMsg == "" {
			pr.errMsg = "corefn.pack EOF reading str id"
		}
		return ""
	}
	id := int(binary.LittleEndian.Uint32(pr.data[pr.pos : pr.pos+4]))
	pr.pos += 4
	if id < 0 || id >= len(pr.strings) {
		pr.errMsg = fmt.Sprintf("corefn.pack invalid string id %d", id)
		return ""
	}
	return pr.strings[id]
}

func PackReaderError(pr *PackReader) string {
	return pr.errMsg
}
