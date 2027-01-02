package selfupdate

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	// DefaultHealthDelay is how long a freshly started version must keep
	// answering /api/v1/info before its pending marker is committed.
	DefaultHealthDelay = 20 * time.Second
	// MaxStartupAttempts is how many trial starts the new binary gets. The
	// next start after that (attempt MaxStartupAttempts+1) restores the
	// previous binary. Each failed health check / crash causes a restart, so
	// a crash loop is rolled back quickly.
	MaxStartupAttempts = 3

	pendingName = "pending.json"
	prevName    = "prev"
)

// Pending is the on-disk marker that tells the next start of simgated that
// an update is on trial and may need to be rolled back.
type Pending struct {
	Version     string `json:"version"`
	PrevVersion string `json:"prev_version"`
	PrevSHA256  string `json:"prev_sha256,omitempty"`
	Target      string `json:"target"`
	Attempts    int    `json:"attempts"`
	StartedAt   string `json:"started_at"`
}

// Result describes a successfully staged update.
type Result struct {
	Version     string
	PrevVersion string
	Size        int64
	SHA256      string
}

// StartupAction tells the daemon what OnStartup decided.
type StartupAction int

const (
	// StartupNone: no pending update for this version.
	StartupNone StartupAction = iota
	// StartupTentative: this process is the new version on trial. Run the
	// health check and call Commit when healthy, or exit so the next start
	// counts another attempt and eventually rolls back.
	StartupTentative
	// StartupRolledBack: the previous binary was restored over Target; the
	// process must exit so the supervisor starts the previous version.
	StartupRolledBack
)

// Updater holds the paths and policy for signed self-updates on one device.
// File operations are serialised by mu; Apply is additionally guarded by busy
// so two concurrent uploads cannot race on the target binary.
type Updater struct {
	Dir            string // persistent state, e.g. /etc/simgate/update
	Target         string // binary to replace, e.g. /usr/bin/simgated
	CurrentVersion string // version of the running binary
	Keys           map[string]ed25519.PublicKey
	GOOS           string
	GOARCH         string
	// SkipExecVerify disables running the staged binary's `version`
	// subcommand (tests on a non-Linux host cannot execute it).
	SkipExecVerify bool
	// HealthDelay is how long WaitHealthy polls before giving up.
	HealthDelay time.Duration
	// Restart is invoked asynchronously after Apply; nil = no-op. The
	// daemon wires it to os.Exit(0) so procd respawns the new binary.
	Restart func()
	Logf    func(format string, args ...any)

	mu   sync.Mutex
	busy bool
}

// New returns an Updater using the production signing keys and the host's
// OS/architecture.
func New(dir, target, currentVersion string) *Updater {
	return &Updater{
		Dir:            dir,
		Target:         target,
		CurrentVersion: currentVersion,
		Keys:           ProductionKeys,
		GOOS:           runtime.GOOS,
		GOARCH:         runtime.GOARCH,
		HealthDelay:    DefaultHealthDelay,
	}
}

func (u *Updater) logf(format string, args ...any) {
	if u.Logf != nil {
		u.Logf(format, args...)
	}
}

func (u *Updater) keys() map[string]ed25519.PublicKey {
	if u.Keys != nil {
		return u.Keys
	}
	return ProductionKeys
}

func (u *Updater) goos() string {
	if u.GOOS != "" {
		return u.GOOS
	}
	return runtime.GOOS
}

func (u *Updater) goarch() string {
	if u.GOARCH != "" {
		return u.GOARCH
	}
	return runtime.GOARCH
}

func (u *Updater) pendingPath() string { return filepath.Join(u.Dir, pendingName) }
func (u *Updater) prevPath() string    { return filepath.Join(u.Dir, prevName) }

// Apply verifies a package and installs it: it stages the new binary next to
// the target, self-checks it, backs up the current binary, writes the pending
// marker and atomically renames the staged binary over the target. The
// running process keeps its old inode until it restarts.
//
// Nothing is replaced unless the signature, platform, size and SHA-256 all
// verify and the staged binary reports the manifest version.
func (u *Updater) Apply(data []byte) (*Result, error) {
	u.mu.Lock()
	if u.busy {
		u.mu.Unlock()
		return nil, ErrBusy
	}
	u.busy = true
	u.mu.Unlock()
	defer func() {
		u.mu.Lock()
		u.busy = false
		u.mu.Unlock()
	}()

	pkg, err := ParsePackage(data)
	if err != nil {
		return nil, err
	}
	if err := Verify(pkg, u.keys(), u.goos(), u.goarch()); err != nil {
		return nil, err
	}
	if u.Target == "" {
		return nil, errors.New("未配置更新目标路径")
	}
	if pkg.Manifest.Version == u.CurrentVersion {
		return nil, ErrSameVersion
	}
	if err := os.MkdirAll(u.Dir, 0o700); err != nil {
		return nil, fmt.Errorf("创建更新目录失败: %w", err)
	}
	targetDir := filepath.Dir(u.Target)
	if err := os.MkdirAll(targetDir, 0o755); err != nil {
		return nil, fmt.Errorf("创建目标目录失败: %w", err)
	}

	// 1. Stage the new binary in the target directory so the final rename is
	// atomic (same filesystem). Never write directly over the target in place.
	staged := filepath.Join(targetDir, fmt.Sprintf(".simgated.new-%d", time.Now().UnixNano()))
	if err := writeFileSync(staged, pkg.Binary, 0o755); err != nil {
		return nil, fmt.Errorf("写入新二进制失败: %w", err)
	}
	stagedKept := false
	defer func() {
		if !stagedKept {
			_ = os.Remove(staged)
		}
	}()

	// 2. Self-check: the staged binary must run and report the manifest version.
	if !u.SkipExecVerify {
		if err := verifyStagedBinary(staged, pkg.Manifest.Version); err != nil {
			return nil, fmt.Errorf("%w: %v", ErrStagedVerify, err)
		}
	}

	// 3. Back up the current binary and persist the pending marker *before*
	// touching the target, so an interruption after the rename still leaves
	// enough state to roll back.
	prevSHA := ""
	if cur, err := os.ReadFile(u.Target); err == nil {
		sum := sha256.Sum256(cur)
		prevSHA = hex.EncodeToString(sum[:])
		if err := writeFileSync(u.prevPath()+".tmp", cur, 0o755); err != nil {
			return nil, fmt.Errorf("备份当前版本失败: %w", err)
		}
		if err := os.Rename(u.prevPath()+".tmp", u.prevPath()); err != nil {
			_ = os.Remove(u.prevPath() + ".tmp")
			return nil, fmt.Errorf("备份当前版本失败: %w", err)
		}
		_ = syncDir(u.Dir)
	} else if !os.IsNotExist(err) {
		return nil, fmt.Errorf("读取当前版本失败: %w", err)
	}
	p := &Pending{
		Version:     pkg.Manifest.Version,
		PrevVersion: u.CurrentVersion,
		PrevSHA256:  prevSHA,
		Target:      u.Target,
		Attempts:    0,
		StartedAt:   time.Now().UTC().Format(time.RFC3339),
	}
	if err := u.writePendingLocked(p); err != nil {
		return nil, fmt.Errorf("写入更新标记失败: %w", err)
	}

	// 4. Atomic swap.
	if err := os.Rename(staged, u.Target); err != nil {
		_ = u.clearPendingLocked()
		return nil, fmt.Errorf("替换 %s 失败: %w", u.Target, err)
	}
	stagedKept = true
	_ = syncDir(targetDir)

	u.logf("update staged: %s -> %s sha256=%s size=%d", u.CurrentVersion, pkg.Manifest.Version, pkg.Manifest.SHA256, pkg.Manifest.Size)
	return &Result{
		Version:     pkg.Manifest.Version,
		PrevVersion: u.CurrentVersion,
		Size:        pkg.Manifest.Size,
		SHA256:      pkg.Manifest.SHA256,
	}, nil
}

// ScheduleRestart calls Restart after delay in a goroutine (no-op when
// Restart is nil). The HTTP handler flushes its response first.
func (u *Updater) ScheduleRestart(delay time.Duration) {
	if u.Restart == nil {
		return
	}
	go func() {
		time.Sleep(delay)
		u.Restart()
	}()
}

// OnStartup reconciles a pending update marker with the running version:
//
//   - no marker: StartupNone.
//   - marker for another version (rolled back manually / reinstalled):
//     discard the marker, StartupNone.
//   - marker for this version: count the attempt; once MaxStartupAttempts is
//     exceeded, restore the previous binary over Target and return
//     StartupRolledBack; otherwise return StartupTentative so the caller runs
//     the health check and Commit.
func (u *Updater) OnStartup() (StartupAction, error) {
	u.mu.Lock()
	defer u.mu.Unlock()
	p, err := u.loadPendingLocked()
	if err != nil {
		// Unreadable or corrupt marker: drop it, never block startup on it.
		_ = u.clearPendingLocked()
		u.logf("update marker unreadable, ignored: %v", err)
		return StartupNone, nil
	}
	if p == nil {
		return StartupNone, nil
	}
	if p.Version != u.CurrentVersion {
		_ = u.clearPendingLocked()
		u.logf("update marker for %s ignored: running %s", p.Version, u.CurrentVersion)
		return StartupNone, nil
	}
	if p.Attempts >= MaxStartupAttempts {
		if err := u.rollbackLocked(p); err != nil {
			// Keep the device running the current binary rather than looping.
			_ = u.clearPendingLocked()
			u.logf("update to %s rollback FAILED: %v", p.Version, err)
			return StartupNone, err
		}
		_ = u.clearPendingLocked()
		u.logf("update to %s rolled back to %s after %d start attempts", p.Version, p.PrevVersion, p.Attempts)
		return StartupRolledBack, nil
	}
	p.Attempts++
	if err := u.writePendingLocked(p); err != nil {
		return StartupNone, err
	}
	u.logf("update %s on trial (attempt %d/%d), waiting for health check", p.Version, p.Attempts, MaxStartupAttempts)
	return StartupTentative, nil
}

// Commit marks the running (pending) version as healthy: the marker is
// removed and no future start will roll it back. Returns nil when there is
// nothing to commit.
func (u *Updater) Commit() error {
	u.mu.Lock()
	defer u.mu.Unlock()
	p, err := u.loadPendingLocked()
	if err != nil || p == nil {
		return nil
	}
	if p.Version != u.CurrentVersion {
		return nil
	}
	if err := u.clearPendingLocked(); err != nil {
		return err
	}
	u.logf("update to %s committed (health check passed)", p.Version)
	return nil
}

// WaitHealthy polls ok every 250 ms until it returns true or timeout elapses.
func (u *Updater) WaitHealthy(timeout time.Duration, ok func() bool) bool {
	if timeout <= 0 {
		timeout = DefaultHealthDelay
	}
	deadline := time.Now().Add(timeout)
	for {
		if ok != nil && ok() {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		time.Sleep(250 * time.Millisecond)
	}
}

// rollbackLocked restores the previous binary over Target atomically. The
// backup must match the recorded SHA-256 (when one was recorded).
func (u *Updater) rollbackLocked(p *Pending) error {
	data, err := os.ReadFile(u.prevPath())
	if err != nil {
		return fmt.Errorf("%w: %v", ErrNoPrev, err)
	}
	if p.PrevSHA256 != "" {
		sum := sha256.Sum256(data)
		if hex.EncodeToString(sum[:]) != p.PrevSHA256 {
			return fmt.Errorf("%w: 备份哈希不一致", ErrNoPrev)
		}
	}
	target := u.Target
	if target == "" {
		target = p.Target
	}
	if target == "" {
		return errors.New("缺少回滚目标路径")
	}
	tmp := filepath.Join(filepath.Dir(target), fmt.Sprintf(".simgated.rollback-%d", time.Now().UnixNano()))
	if err := writeFileSync(tmp, data, 0o755); err != nil {
		return err
	}
	if err := os.Rename(tmp, target); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	_ = syncDir(filepath.Dir(target))
	return nil
}

func (u *Updater) loadPendingLocked() (*Pending, error) {
	b, err := os.ReadFile(u.pendingPath())
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var p Pending
	if err := json.Unmarshal(b, &p); err != nil {
		return nil, err
	}
	if p.Version == "" {
		return nil, errors.New("pending marker without version")
	}
	return &p, nil
}

func (u *Updater) writePendingLocked(p *Pending) error {
	b, err := json.MarshalIndent(p, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(u.Dir, 0o700); err != nil {
		return err
	}
	tmp := u.pendingPath() + ".tmp"
	if err := writeFileSync(tmp, b, 0o600); err != nil {
		return err
	}
	if err := os.Rename(tmp, u.pendingPath()); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return syncDir(u.Dir)
}

func (u *Updater) clearPendingLocked() error {
	err := os.Remove(u.pendingPath())
	if err != nil && os.IsNotExist(err) {
		return nil
	}
	return err
}

// verifyStagedBinary runs `<staged> version` and checks it reports wantVersion.
func verifyStagedBinary(path, wantVersion string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, runErr := exec.CommandContext(ctx, path, "version").Output()
	if ctx.Err() == context.DeadlineExceeded {
		return errors.New("执行超时")
	}
	if runErr != nil {
		return fmt.Errorf("执行失败: %v", runErr)
	}
	fields := strings.Fields(string(out))
	if len(fields) < 2 || fields[0] != "simgated" {
		return fmt.Errorf("输出格式异常: %q", strings.TrimSpace(string(out)))
	}
	if fields[1] != wantVersion {
		return fmt.Errorf("版本不符: 输出 %q，清单 %q", fields[1], wantVersion)
	}
	return nil
}

// writeFileSync writes data to path (creating/truncating), fsyncs it and
// closes it with the given permissions.
func writeFileSync(path string, data []byte, mode os.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, mode)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		f.Close()
		_ = os.Remove(path)
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		_ = os.Remove(path)
		return err
	}
	if err := f.Chmod(mode); err != nil {
		_ = err // best-effort: FAT/exFAT style filesystems may not support it
	}
	return f.Close()
}

// syncDir asks the kernel to flush a directory entry after a rename so the
// change survives power loss. Best effort: some filesystems (and non-Linux
// hosts in tests) refuse to sync a directory handle.
func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return nil
	}
	defer d.Close()
	_ = d.Sync()
	return nil
}
