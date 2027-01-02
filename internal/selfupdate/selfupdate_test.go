package selfupdate

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func testKey(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	seed := make([]byte, ed25519.SeedSize)
	for i := range seed {
		seed[i] = byte(i + 1)
	}
	priv := ed25519.NewKeyFromSeed(seed)
	return priv.Public().(ed25519.PublicKey), priv
}

func testKeys(pub ed25519.PublicKey) map[string]ed25519.PublicKey {
	return map[string]ed25519.PublicKey{"test-key": pub}
}

// signedPackage builds a valid signed package for version/arch with a custom
// binary body.
func signedPackage(t *testing.T, priv ed25519.PrivateKey, version, osName, arch string, binary []byte) []byte {
	t.Helper()
	m := NewManifest(version, osName, arch, "test-key", binary, time.Unix(1767225600, 0))
	if err := SignManifest(&m, priv); err != nil {
		t.Fatalf("SignManifest: %v", err)
	}
	pkg, err := BuildPackage(m, binary)
	if err != nil {
		t.Fatalf("BuildPackage: %v", err)
	}
	return pkg
}

func TestPackageRoundTripAndVerify(t *testing.T) {
	pub, priv := testKey(t)
	binary := []byte("fake simgated binary payload v0.9.9")
	pkg, err := ParsePackage(signedPackage(t, priv, "0.9.9", "linux", "arm64", binary))
	if err != nil {
		t.Fatalf("ParsePackage: %v", err)
	}
	if err := Verify(pkg, testKeys(pub), "linux", "arm64"); err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if pkg.Manifest.Version != "0.9.9" || !bytes.Equal(pkg.Binary, binary) {
		t.Fatalf("unexpected package content: %+v", pkg.Manifest)
	}
	sum := sha256.Sum256(binary)
	if pkg.Manifest.SHA256 != hex.EncodeToString(sum[:]) {
		t.Fatalf("sha256 not recorded: %s", pkg.Manifest.SHA256)
	}
	if pkg.Manifest.Size != int64(len(binary)) || pkg.Manifest.Format != FormatVersion {
		t.Fatalf("manifest fields: %+v", pkg.Manifest)
	}
}

func TestParsePackageRejectsNonPackage(t *testing.T) {
	for _, name := range []string{"empty", "wrong magic", "short header", "manifest truncated", "huge manifest length", "bad json", "unknown field"} {
		var data []byte
		switch name {
		case "empty":
			data = nil
		case "wrong magic":
			data = []byte("SGUP2\nxxxx")
		case "short header":
			data = []byte("SGUP1\n")
		case "manifest truncated":
			var b bytes.Buffer
			b.WriteString(Magic)
			_ = binary.Write(&b, binary.BigEndian, uint32(50))
			b.WriteString(`{"format":1}`)
			data = b.Bytes()
		case "huge manifest length":
			var b bytes.Buffer
			b.WriteString(Magic)
			_ = binary.Write(&b, binary.BigEndian, uint32(MaxManifestSize+1))
			b.WriteString("{}")
			data = b.Bytes()
		case "bad json":
			data = rawContainer([]byte("{not json"), []byte("bin"))
		case "unknown field":
			data = rawContainer([]byte(`{"format":1,"future_field":true}`), []byte("bin"))
		}
		if _, err := ParsePackage(data); err == nil {
			t.Errorf("%s: expected error", name)
		} else if !errors.Is(err, ErrNotPackage) && !errors.Is(err, ErrBadManifest) {
			t.Errorf("%s: unexpected error %v", name, err)
		}
	}
}

func rawContainer(manifest, binaryBody []byte) []byte {
	var b bytes.Buffer
	b.WriteString(Magic)
	_ = binary.Write(&b, binary.BigEndian, uint32(len(manifest)))
	b.Write(manifest)
	b.Write(binaryBody)
	return b.Bytes()
}

func TestVerifyRejectsTamperedPackage(t *testing.T) {
	pub, priv := testKey(t)
	binary := []byte("fake simgated binary payload v0.9.9")
	keys := testKeys(pub)

	base := func() *Package {
		p, err := ParsePackage(signedPackage(t, priv, "0.9.9", "linux", "arm64", binary))
		if err != nil {
			t.Fatal(err)
		}
		return p
	}

	t.Run("tampered binary", func(t *testing.T) {
		d := signedPackage(t, priv, "0.9.9", "linux", "arm64", binary)
		d[len(d)-1] ^= 0xff
		p, err := ParsePackage(d)
		if err != nil {
			t.Fatal(err)
		}
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrHashMismatch) {
			t.Fatalf("want ErrHashMismatch, got %v", err)
		}
	})

	t.Run("tampered manifest field invalidates signature", func(t *testing.T) {
		p := base()
		p.Manifest.Version = "0.9.10"
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrBadSignature) {
			t.Fatalf("want ErrBadSignature, got %v", err)
		}
	})

	t.Run("invalid version rejected before signature", func(t *testing.T) {
		p := base()
		p.Manifest.Version = "0.9.9\ninjected"
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrBadVersion) {
			t.Fatalf("want ErrBadVersion, got %v", err)
		}
	})

	t.Run("unknown key id", func(t *testing.T) {
		if err := Verify(base(), map[string]ed25519.PublicKey{"other-key": pub}, "linux", "arm64"); !errors.Is(err, ErrUnknownKey) {
			t.Fatalf("want ErrUnknownKey, got %v", err)
		}
	})

	t.Run("signature from another key", func(t *testing.T) {
		p := base()
		p.Manifest.Signature = base64.StdEncoding.EncodeToString(make([]byte, ed25519.SignatureSize))
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrBadSignature) {
			t.Fatalf("want ErrBadSignature, got %v", err)
		}
	})

	t.Run("wrong platform", func(t *testing.T) {
		if err := Verify(base(), keys, "linux", "amd64"); !errors.Is(err, ErrBadPlatform) {
			t.Fatalf("want ErrBadPlatform, got %v", err)
		}
	})

	t.Run("wrong os", func(t *testing.T) {
		if err := Verify(base(), keys, "darwin", "arm64"); !errors.Is(err, ErrBadPlatform) {
			t.Fatalf("want ErrBadPlatform, got %v", err)
		}
	})

	t.Run("manifest size mismatch with valid signature", func(t *testing.T) {
		m := NewManifest("0.9.9", "linux", "arm64", "test-key", binary, time.Unix(1767225600, 0))
		m.Size = int64(len(binary)) + 10
		if err := SignManifest(&m, priv); err != nil {
			t.Fatal(err)
		}
		d, err := BuildPackage(m, binary)
		if err != nil {
			t.Fatal(err)
		}
		p, err := ParsePackage(d)
		if err != nil {
			t.Fatal(err)
		}
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrSizeMismatch) {
			t.Fatalf("want ErrSizeMismatch, got %v", err)
		}
	})

	t.Run("unsupported format version", func(t *testing.T) {
		m := NewManifest("0.9.9", "linux", "arm64", "test-key", binary, time.Unix(1767225600, 0))
		if err := SignManifest(&m, priv); err != nil {
			t.Fatal(err)
		}
		m.Format = 2
		d, _ := BuildPackage(m, binary)
		p, err := ParsePackage(d)
		if err != nil {
			t.Fatal(err)
		}
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrUnsupportedFormat) {
			t.Fatalf("want ErrUnsupportedFormat, got %v", err)
		}
	})

	t.Run("bad created_at", func(t *testing.T) {
		m := NewManifest("0.9.9", "linux", "arm64", "test-key", binary, time.Unix(1767225600, 0))
		m.CreatedAt = "yesterday"
		if err := SignManifest(&m, priv); !errors.Is(err, ErrBadCreatedAt) {
			t.Fatalf("SignManifest want ErrBadCreatedAt, got %v", err)
		}
		p := base()
		p.Manifest.CreatedAt = "yesterday"
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrBadCreatedAt) {
			t.Fatalf("want ErrBadCreatedAt, got %v", err)
		}
	})

	t.Run("oversize binary", func(t *testing.T) {
		p := base()
		p.Binary = make([]byte, MaxBinarySize+1)
		if err := Verify(p, keys, "linux", "arm64"); !errors.Is(err, ErrTooLarge) {
			t.Fatalf("want ErrTooLarge, got %v", err)
		}
	})
}

func TestSigningPayloadIsUnambiguousAndVersioned(t *testing.T) {
	m := Manifest{
		Format: 1, KeyID: "k", Version: "0.9.9", OS: "linux", Arch: "arm64",
		Size: 12, SHA256: strings.Repeat("a", 64), CreatedAt: "2027-01-02T00:00:00Z",
	}
	got := string(m.SigningPayload())
	wantPrefix := "simgate-update-v1\n1\nk\n0.9.9\nlinux\narm64\n12\n" + strings.Repeat("a", 64) + "\n2027-01-02T00:00:00Z\n"
	if got != wantPrefix {
		t.Fatalf("payload mismatch:\n got %q\nwant %q", got, wantPrefix)
	}
	// The signature itself is not part of the signed payload.
	m.Signature = "whatever"
	if string(m.SigningPayload()) != wantPrefix {
		t.Fatal("signature must not influence the payload")
	}
}

func TestProductionKeysAreUsable(t *testing.T) {
	if len(ProductionKeys) == 0 {
		t.Fatal("no production keys")
	}
	for id, k := range ProductionKeys {
		if len(k) != ed25519.PublicKeySize {
			t.Fatalf("key %q has bad size %d", id, len(k))
		}
	}
}

// ---- Updater -------------------------------------------------------------

const oldBinary = "#!/bin/old simgated binary"

type testEnv struct {
	t      *testing.T
	root   string
	dir    string
	target string
	pub    ed25519.PublicKey
	priv   ed25519.PrivateKey
	keys   map[string]ed25519.PublicKey
}

func newTestEnv(t *testing.T, current string) *testEnv {
	t.Helper()
	root := t.TempDir()
	dir := filepath.Join(root, "update")
	target := filepath.Join(root, "bin", "simgated")
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, []byte(oldBinary), 0o755); err != nil {
		t.Fatal(err)
	}
	pub, priv := testKey(t)
	return &testEnv{t: t, root: root, dir: dir, target: target, pub: pub, priv: priv, keys: testKeys(pub)}
}

func (e *testEnv) updater(current string) *Updater {
	u := New(e.dir, e.target, current)
	u.Keys = e.keys
	u.GOOS = "linux"
	u.GOARCH = "arm64"
	u.SkipExecVerify = true
	u.Logf = e.t.Logf
	return u
}

func (e *testEnv) pkg(version string, binary []byte) []byte {
	return signedPackage(e.t, e.priv, version, "linux", "arm64", binary)
}

func (e *testEnv) readTarget() string {
	e.t.Helper()
	b, err := os.ReadFile(e.target)
	if err != nil {
		e.t.Fatal(err)
	}
	return string(b)
}

func (e *testEnv) pending() *Pending {
	e.t.Helper()
	b, err := os.ReadFile(filepath.Join(e.dir, pendingName))
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		e.t.Fatal(err)
	}
	var p Pending
	if err := json.Unmarshal(b, &p); err != nil {
		e.t.Fatal(err)
	}
	return &p
}

func (e *testEnv) targetDirEntries() []string {
	e.t.Helper()
	ents, err := os.ReadDir(filepath.Dir(e.target))
	if err != nil {
		e.t.Fatal(err)
	}
	var names []string
	for _, en := range ents {
		names = append(names, en.Name())
	}
	return names
}

func TestApplySwapsTargetAndRecordsPending(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	newBinary := []byte("#!/bin/new simgated 0.9.9 binary")
	res, err := e.updater("0.9.8").Apply(e.pkg("0.9.9", newBinary))
	if err != nil {
		t.Fatalf("Apply: %v", err)
	}
	if res.Version != "0.9.9" || res.PrevVersion != "0.9.8" || res.Size != int64(len(newBinary)) {
		t.Fatalf("unexpected result: %+v", res)
	}
	if got := e.readTarget(); got != string(newBinary) {
		t.Fatalf("target not replaced: %q", got)
	}
	// No leftover staging files next to the target.
	if names := e.targetDirEntries(); len(names) != 1 || names[0] != "simgated" {
		t.Fatalf("unexpected files next to target: %v", names)
	}
	// Previous binary backed up with its hash recorded.
	prev, err := os.ReadFile(filepath.Join(e.dir, prevName))
	if err != nil {
		t.Fatalf("prev backup missing: %v", err)
	}
	if string(prev) != oldBinary {
		t.Fatalf("prev backup content: %q", prev)
	}
	p := e.pending()
	if p == nil {
		t.Fatal("pending marker not written")
	}
	sum := sha256.Sum256([]byte(oldBinary))
	if p.Version != "0.9.9" || p.PrevVersion != "0.9.8" || p.Attempts != 0 ||
		p.Target != e.target || p.PrevSHA256 != hex.EncodeToString(sum[:]) {
		t.Fatalf("pending marker: %+v", p)
	}
}

func TestApplyRejectionsLeaveTargetUntouched(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	u := e.updater("0.9.8")

	cases := []struct {
		name string
		pkg  []byte
		want error
	}{
		{"garbage", []byte("hello"), ErrNotPackage},
		{"same version", e.pkg("0.9.8", []byte("other 0.9.8")), ErrSameVersion},
		{"wrong arch", signedPackage(t, e.priv, "0.9.9", "linux", "amd64", []byte("amd64 bin")), ErrBadPlatform},
		{"wrong key", func() []byte {
			otherSeed := make([]byte, ed25519.SeedSize)
			for i := range otherSeed {
				otherSeed[i] = 0x5a
			}
			return signedPackage(t, ed25519.NewKeyFromSeed(otherSeed), "0.9.9", "linux", "arm64", []byte("x"))
		}(), ErrBadSignature},
	}
	for _, c := range cases {
		if _, err := u.Apply(c.pkg); !errors.Is(err, c.want) {
			t.Errorf("%s: want %v, got %v", c.name, c.want, err)
		}
		if got := e.readTarget(); got != oldBinary {
			t.Fatalf("%s: target modified: %q", c.name, got)
		}
		if e.pending() != nil {
			t.Fatalf("%s: pending marker left behind", c.name)
		}
		if names := e.targetDirEntries(); len(names) != 1 {
			t.Fatalf("%s: staged leftovers: %v", c.name, names)
		}
	}
}

func TestApplyStagedSelfCheckFailureKeepsTarget(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	u := e.updater("0.9.8")
	u.SkipExecVerify = false // run the staged file: plain text is not runnable / wrong output
	_, err := u.Apply(e.pkg("0.9.9", []byte("not an executable")))
	if !errors.Is(err, ErrStagedVerify) {
		t.Fatalf("want ErrStagedVerify, got %v", err)
	}
	if got := e.readTarget(); got != oldBinary {
		t.Fatalf("target modified after failed self-check: %q", got)
	}
	if e.pending() != nil {
		t.Fatal("pending marker written despite failed self-check")
	}
	if names := e.targetDirEntries(); len(names) != 1 {
		t.Fatalf("staged leftovers: %v", names)
	}
}

func TestTrialCommitFlow(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	if _, err := e.updater("0.9.8").Apply(e.pkg("0.9.9", []byte("new binary"))); err != nil {
		t.Fatal(err)
	}
	// First start of the new version: on trial, attempt counted.
	u := e.updater("0.9.9")
	act, err := u.OnStartup()
	if err != nil || act != StartupTentative {
		t.Fatalf("first start: act=%v err=%v", act, err)
	}
	if p := e.pending(); p == nil || p.Attempts != 1 {
		t.Fatalf("pending after first start: %+v", p)
	}
	if err := u.Commit(); err != nil {
		t.Fatalf("Commit: %v", err)
	}
	if e.pending() != nil {
		t.Fatal("pending marker should be removed after Commit")
	}
	// Subsequent starts are plain starts.
	u2 := e.updater("0.9.9")
	if act, err := u2.OnStartup(); err != nil || act != StartupNone {
		t.Fatalf("after commit: act=%v err=%v", act, err)
	}
}

func TestCrashLoopRollsBackToPreviousBinary(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	newBinary := []byte("new broken binary")
	if _, err := e.updater("0.9.8").Apply(e.pkg("0.9.9", newBinary)); err != nil {
		t.Fatal(err)
	}
	u := e.updater("0.9.9")
	for i := 1; i <= MaxStartupAttempts; i++ {
		act, err := u.OnStartup()
		if err != nil || act != StartupTentative {
			t.Fatalf("start %d: act=%v err=%v", i, act, err)
		}
		if p := e.pending(); p == nil || p.Attempts != i {
			t.Fatalf("start %d pending: %+v", i, p)
		}
		// Crash before Commit: next process start runs OnStartup again.
		u = e.updater("0.9.9")
	}
	// The next start rolls the previous binary back.
	u = e.updater("0.9.9")
	act, err := u.OnStartup()
	if err != nil || act != StartupRolledBack {
		t.Fatalf("rollback start: act=%v err=%v", act, err)
	}
	if got := e.readTarget(); got != oldBinary {
		t.Fatalf("target not rolled back: %q", got)
	}
	if e.pending() != nil {
		t.Fatal("pending marker should be cleared after rollback")
	}
	// The restored old binary starts cleanly (no marker).
	if act, err := e.updater("0.9.8").OnStartup(); err != nil || act != StartupNone {
		t.Fatalf("after rollback: act=%v err=%v", act, err)
	}
}

func TestRollbackRefusesCorruptBackup(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	if _, err := e.updater("0.9.8").Apply(e.pkg("0.9.9", []byte("new"))); err != nil {
		t.Fatal(err)
	}
	u := e.updater("0.9.9")
	for i := 0; i < MaxStartupAttempts; i++ {
		if _, err := u.OnStartup(); err != nil {
			t.Fatal(err)
		}
	}
	// Corrupt the backup: rollback must not write it over the target.
	if err := os.WriteFile(filepath.Join(e.dir, prevName), []byte("tampered backup"), 0o755); err != nil {
		t.Fatal(err)
	}
	act, err := u.OnStartup()
	if !errors.Is(err, ErrNoPrev) {
		t.Fatalf("want ErrNoPrev, got act=%v err=%v", act, err)
	}
	if got := e.readTarget(); got != "new" {
		t.Fatalf("target overwritten with corrupt backup: %q", got)
	}
	if e.pending() != nil {
		t.Fatal("pending marker should be cleared when rollback is impossible")
	}
}

func TestRollbackWithoutBackupFailsSafely(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	// Simulate an update where the target did not exist before: no backup file.
	if err := os.Remove(e.target); err != nil {
		t.Fatal(err)
	}
	if _, err := e.updater("0.9.8").Apply(e.pkg("0.9.9", []byte("new"))); err != nil {
		t.Fatal(err)
	}
	p := e.pending()
	if p == nil || p.PrevSHA256 != "" {
		t.Fatalf("pending: %+v", p)
	}
	u := e.updater("0.9.9")
	for i := 0; i < MaxStartupAttempts; i++ {
		if act, err := u.OnStartup(); err != nil || act != StartupTentative {
			t.Fatalf("trial %d: act=%v err=%v", i, act, err)
		}
	}
	act, err := u.OnStartup()
	if !errors.Is(err, ErrNoPrev) {
		t.Fatalf("want ErrNoPrev, got act=%v err=%v", act, err)
	}
	if got := e.readTarget(); got != "new" {
		t.Fatalf("target changed: %q", got)
	}
}

func TestStalePendingMarkerIsDiscarded(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	// A marker naming another version (manual reinstall / manual rollback).
	u := e.updater("0.9.8")
	if err := u.writePendingLocked(&Pending{Version: "0.9.9", PrevVersion: "0.9.8", Target: e.target}); err != nil {
		t.Fatal(err)
	}
	act, err := u.OnStartup()
	if err != nil || act != StartupNone {
		t.Fatalf("act=%v err=%v", act, err)
	}
	if e.pending() != nil {
		t.Fatal("stale marker should be discarded")
	}
}

func TestCorruptPendingMarkerDoesNotBlockStartup(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	if err := os.MkdirAll(e.dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(e.dir, pendingName), []byte("{corrupt"), 0o600); err != nil {
		t.Fatal(err)
	}
	act, err := e.updater("0.9.8").OnStartup()
	if err != nil || act != StartupNone {
		t.Fatalf("act=%v err=%v", act, err)
	}
	if e.pending() != nil {
		t.Fatal("corrupt marker should be removed")
	}
}

func TestWaitHealthy(t *testing.T) {
	u := New(t.TempDir(), "", "x")
	u.HealthDelay = 150 * time.Millisecond
	calls := 0
	if !u.WaitHealthy(u.HealthDelay, func() bool { calls++; return calls >= 2 }) {
		t.Fatal("expected healthy")
	}
	if u.WaitHealthy(120*time.Millisecond, func() bool { return false }) {
		t.Fatal("expected unhealthy")
	}
}

func TestApplyIsRejectedWhileBusy(t *testing.T) {
	e := newTestEnv(t, "0.9.8")
	u := e.updater("0.9.8")
	u.mu.Lock()
	u.busy = true
	u.mu.Unlock()
	if _, err := u.Apply(e.pkg("0.9.9", []byte("new"))); !errors.Is(err, ErrBusy) {
		t.Fatalf("want ErrBusy, got %v", err)
	}
	if got := e.readTarget(); got != oldBinary {
		t.Fatalf("target modified while busy: %q", got)
	}
}
