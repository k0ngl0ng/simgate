// Package selfupdate implements signed self-update for the simgated device
// daemon.
//
// A release is a single SGUP1 container:
//
//	"SGUP1\n" | uint32 big-endian manifest length | manifest JSON | binary
//
// The manifest carries the version, OS/arch, binary size, SHA-256 and an
// Ed25519 signature (key_id selects the public key embedded in the device).
// The signature covers a canonical text form of the manifest fields, so a
// device can verify a package completely offline: wrong key, tampered
// binary, wrong platform or wrong size are all rejected before anything is
// written to the target path.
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
	"fmt"
	"regexp"
	"strconv"
	"time"
)

const (
	// Magic is the container prefix of a signed update package.
	Magic = "SGUP1\n"
	// FormatVersion is the manifest format this package understands.
	FormatVersion = 1
	// MaxManifestSize caps the manifest JSON (it is tiny in practice).
	MaxManifestSize = 64 << 10
	// MaxBinarySize caps the binary inside a package (the real one is ~10 MB).
	MaxBinarySize = 32 << 20
	// MaxPackageSize caps the whole request body.
	MaxPackageSize = len(Magic) + 4 + MaxManifestSize + MaxBinarySize
	// SignaturePrefix is the domain separation prefix of the signed payload.
	SignaturePrefix = "simgate-update-v1\n"
)

// Errors returned by verification. The HTTP layer maps them to user-facing
// messages; tests match them with errors.Is.
var (
	ErrNotPackage        = errors.New("不是 SGUP1 更新包")
	ErrBadManifest       = errors.New("更新包清单无效")
	ErrUnsupportedFormat = errors.New("不支持的更新包格式版本")
	ErrUnknownKey        = errors.New("更新包签名密钥未知")
	ErrBadSignature      = errors.New("更新包签名校验失败")
	ErrTooLarge          = errors.New("更新包超出大小上限")
	ErrSizeMismatch      = errors.New("更新包大小与清单不一致")
	ErrHashMismatch      = errors.New("更新包 SHA-256 与清单不一致")
	ErrBadPlatform       = errors.New("更新包平台或架构与设备不匹配")
	ErrBadVersion        = errors.New("更新包版本号无效")
	ErrBadCreatedAt      = errors.New("更新包时间字段无效")
	ErrSameVersion       = errors.New("设备已是该版本，无需更新")
	ErrBusy              = errors.New("已有更新正在进行")
	ErrStagedVerify      = errors.New("新版本自检失败，未替换")
	ErrNoPrev            = errors.New("找不到可回滚的上一版本")
)

var (
	versionRe = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$`)
	sha256Re  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	keyIDRe   = regexp.MustCompile(`^[A-Za-z0-9._-]{1,32}$`)
)

// Manifest describes one signed release.
type Manifest struct {
	Format    int    `json:"format"`
	KeyID     string `json:"key_id"`
	Version   string `json:"version"`
	OS        string `json:"os"`
	Arch      string `json:"arch"`
	Size      int64  `json:"size"`
	SHA256    string `json:"sha256"`
	CreatedAt string `json:"created_at"`
	Signature string `json:"signature,omitempty"`
}

// SigningPayload returns the canonical bytes covered by the Ed25519
// signature. Every field is validated (fixed charsets, no newlines) before a
// signature is checked, so the joined form is unambiguous.
func (m Manifest) SigningPayload() []byte {
	var b bytes.Buffer
	b.Grow(192)
	b.WriteString(SignaturePrefix)
	b.WriteString(strconv.Itoa(m.Format))
	b.WriteByte('\n')
	b.WriteString(m.KeyID)
	b.WriteByte('\n')
	b.WriteString(m.Version)
	b.WriteByte('\n')
	b.WriteString(m.OS)
	b.WriteByte('\n')
	b.WriteString(m.Arch)
	b.WriteByte('\n')
	b.WriteString(strconv.FormatInt(m.Size, 10))
	b.WriteByte('\n')
	b.WriteString(m.SHA256)
	b.WriteByte('\n')
	b.WriteString(m.CreatedAt)
	b.WriteByte('\n')
	return b.Bytes()
}

// NewManifest fills the digest/size fields for binary. The caller sets KeyID
// and then calls SignManifest before packaging.
func NewManifest(version, osName, arch, keyID string, binary []byte, createdAt time.Time) Manifest {
	sum := sha256.Sum256(binary)
	if createdAt.IsZero() {
		createdAt = time.Now()
	}
	return Manifest{
		Format:    FormatVersion,
		KeyID:     keyID,
		Version:   version,
		OS:        osName,
		Arch:      arch,
		Size:      int64(len(binary)),
		SHA256:    hex.EncodeToString(sum[:]),
		CreatedAt: createdAt.UTC().Format(time.RFC3339),
	}
}

// SignManifest computes and stores the manifest signature.
func SignManifest(m *Manifest, priv ed25519.PrivateKey) error {
	if len(priv) != ed25519.PrivateKeySize {
		return errors.New("私钥长度无效")
	}
	if !versionRe.MatchString(m.Version) {
		return ErrBadVersion
	}
	if !keyIDRe.MatchString(m.KeyID) {
		return fmt.Errorf("%w: key_id", ErrBadManifest)
	}
	if _, err := time.Parse(time.RFC3339, m.CreatedAt); err != nil {
		return ErrBadCreatedAt
	}
	if !sha256Re.MatchString(m.SHA256) {
		return fmt.Errorf("%w: sha256", ErrBadManifest)
	}
	m.Format = FormatVersion
	m.Signature = base64.StdEncoding.EncodeToString(ed25519.Sign(priv, m.SigningPayload()))
	return nil
}

// Package is a parsed SGUP1 container.
type Package struct {
	Manifest Manifest
	Binary   []byte
}

// BuildPackage serialises manifest + bin into an SGUP1 container.
func BuildPackage(m Manifest, bin []byte) ([]byte, error) {
	if len(bin) == 0 || len(bin) > MaxBinarySize {
		return nil, ErrTooLarge
	}
	mb, err := json.Marshal(m)
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBadManifest, err)
	}
	if len(mb) == 0 || len(mb) > MaxManifestSize {
		return nil, ErrBadManifest
	}
	out := make([]byte, 0, len(Magic)+4+len(mb)+len(bin))
	out = append(out, Magic...)
	var l [4]byte
	binary.BigEndian.PutUint32(l[:], uint32(len(mb)))
	out = append(out, l[:]...)
	out = append(out, mb...)
	out = append(out, bin...)
	return out, nil
}

// ParsePackage splits an SGUP1 container without trusting its contents. The
// manifest is parsed with unknown fields rejected so a future field cannot be
// silently ignored.
func ParsePackage(data []byte) (*Package, error) {
	if len(data) < len(Magic)+4 || string(data[:len(Magic)]) != Magic {
		return nil, ErrNotPackage
	}
	n := int(binary.BigEndian.Uint32(data[len(Magic) : len(Magic)+4]))
	if n <= 0 || n > MaxManifestSize {
		return nil, fmt.Errorf("%w: 清单长度 %d", ErrBadManifest, n)
	}
	off := len(Magic) + 4
	if off+n > len(data) {
		return nil, fmt.Errorf("%w: 清单被截断", ErrBadManifest)
	}
	var m Manifest
	dec := json.NewDecoder(bytes.NewReader(data[off : off+n]))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&m); err != nil {
		return nil, fmt.Errorf("%w: %v", ErrBadManifest, err)
	}
	bin := data[off+n:]
	if len(bin) > MaxBinarySize {
		return nil, ErrTooLarge
	}
	return &Package{Manifest: m, Binary: bin}, nil
}

// Verify checks a parsed package for osName/arch against the authorised keys
// (key_id -> Ed25519 public key). No file is written here.
func Verify(pkg *Package, keys map[string]ed25519.PublicKey, osName, arch string) error {
	m := &pkg.Manifest
	if m.Format != FormatVersion {
		return fmt.Errorf("%w: %d", ErrUnsupportedFormat, m.Format)
	}
	if !keyIDRe.MatchString(m.KeyID) {
		return fmt.Errorf("%w: key_id", ErrBadManifest)
	}
	if !versionRe.MatchString(m.Version) {
		return ErrBadVersion
	}
	if !sha256Re.MatchString(m.SHA256) {
		return fmt.Errorf("%w: sha256", ErrBadManifest)
	}
	if _, err := time.Parse(time.RFC3339, m.CreatedAt); err != nil {
		return ErrBadCreatedAt
	}
	if m.OS == "" || m.Arch == "" {
		return ErrBadPlatform
	}
	if m.Size <= 0 || m.Size > MaxBinarySize {
		return ErrTooLarge
	}
	if len(pkg.Binary) > MaxBinarySize {
		return ErrTooLarge
	}
	pub, ok := keys[m.KeyID]
	if !ok || len(pub) != ed25519.PublicKeySize {
		return fmt.Errorf("%w: %s", ErrUnknownKey, m.KeyID)
	}
	sig, err := base64.StdEncoding.DecodeString(m.Signature)
	if err != nil || len(sig) != ed25519.SignatureSize {
		return ErrBadSignature
	}
	if !ed25519.Verify(pub, m.SigningPayload(), sig) {
		return ErrBadSignature
	}
	// Only after the signature is valid do the metadata checks that depend on
	// this device / binary matter.
	if m.OS != osName || m.Arch != arch {
		return fmt.Errorf("%w: 包为 %s/%s，设备为 %s/%s", ErrBadPlatform, m.OS, m.Arch, osName, arch)
	}
	if int64(len(pkg.Binary)) != m.Size {
		return fmt.Errorf("%w: 清单 %d 字节，实际 %d 字节", ErrSizeMismatch, m.Size, len(pkg.Binary))
	}
	sum := sha256.Sum256(pkg.Binary)
	if hex.EncodeToString(sum[:]) != m.SHA256 {
		return ErrHashMismatch
	}
	return nil
}
