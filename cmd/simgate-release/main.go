// simgate-release builds and checks signed SGUP1 self-update packages for
// simgated (see internal/selfupdate).
//
//	simgate-release keygen -out <file>
//	simgate-release sign   -key <file> -version 0.9.9 -os linux -arch arm64 \
//	                       -in bin/simgated-linux-arm64 -out dist/simgated-0.9.9-linux-arm64.sgup
//	simgate-release verify -in dist/simgated-0.9.9-linux-arm64.sgup
//
// The private key is a 32-byte Ed25519 seed stored as hex (mode 0600). Keep
// it out of the repository and off the devices.
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"simgate/internal/selfupdate"
)

const defaultKeyID = "simgate-2027"

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var code int
	switch os.Args[1] {
	case "keygen":
		code = runKeygen(os.Args[2:])
	case "sign":
		code = runSign(os.Args[2:])
	case "verify":
		code = runVerify(os.Args[2:])
	case "help", "-h", "--help":
		usage()
	default:
		fmt.Fprintf(os.Stderr, "未知子命令 %q\n", os.Args[1])
		usage()
		code = 2
	}
	os.Exit(code)
}

func usage() {
	fmt.Fprintln(os.Stderr, `用法:
  simgate-release keygen -out <keyfile>
  simgate-release sign   -key <keyfile> -version <ver> -in <binary> [-os linux] [-arch arm64] [-key-id simgate-2027] [-created-at RFC3339] -out <pkg.sgup>
  simgate-release verify -in <pkg.sgup> [-pub <hex>]`)
}

func runKeygen(args []string) int {
	fs := flag.NewFlagSet("keygen", flag.ContinueOnError)
	out := fs.String("out", "", "private key output file (hex seed, 0600)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *out == "" {
		fmt.Fprintln(os.Stderr, "需要 -out <keyfile>")
		return 2
	}
	if _, err := os.Stat(*out); err == nil {
		fmt.Fprintf(os.Stderr, "拒绝覆盖已存在的密钥文件 %s\n", *out)
		return 1
	}
	seed := make([]byte, ed25519.SeedSize)
	if _, err := rand.Read(seed); err != nil {
		fmt.Fprintln(os.Stderr, "生成随机数失败:", err)
		return 1
	}
	priv := ed25519.NewKeyFromSeed(seed)
	pub := priv.Public().(ed25519.PublicKey)
	if err := os.MkdirAll(filepath.Dir(*out), 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "创建目录失败:", err)
		return 1
	}
	f, err := os.OpenFile(*out, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		fmt.Fprintln(os.Stderr, "写入密钥失败:", err)
		return 1
	}
	if _, err := fmt.Fprintf(f, "%s\n", hex.EncodeToString(seed)); err != nil {
		f.Close()
		fmt.Fprintln(os.Stderr, "写入密钥失败:", err)
		return 1
	}
	if err := f.Close(); err != nil {
		fmt.Fprintln(os.Stderr, "关闭密钥失败:", err)
		return 1
	}
	fmt.Printf("已生成私钥: %s（务必妥善保管，勿提交到仓库或放到设备上）\n", *out)
	fmt.Printf("公钥 hex（填到 internal/selfupdate/keys.go 的 ProductionKeys）:\n%s\n", hex.EncodeToString(pub))
	return 0
}

func runSign(args []string) int {
	fs := flag.NewFlagSet("sign", flag.ContinueOnError)
	keyFile := fs.String("key", "", "private key file (hex seed)")
	in := fs.String("in", "", "binary to package")
	out := fs.String("out", "", "output .sgup package")
	version := fs.String("version", "", "release version, e.g. 0.9.9")
	osName := fs.String("os", "linux", "target OS")
	arch := fs.String("arch", "arm64", "target architecture")
	keyID := fs.String("key-id", defaultKeyID, "key id embedded in the manifest")
	createdAt := fs.String("created-at", "", "RFC3339 timestamp (default now)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *keyFile == "" || *in == "" || *out == "" || *version == "" {
		fmt.Fprintln(os.Stderr, "sign 需要 -key -version -in -out")
		return 2
	}
	seed, err := loadPrivateKey(*keyFile)
	if err != nil {
		fmt.Fprintln(os.Stderr, "读取私钥失败:", err)
		return 1
	}
	priv := ed25519.NewKeyFromSeed(seed)
	bin, err := os.ReadFile(*in)
	if err != nil {
		fmt.Fprintln(os.Stderr, "读取二进制失败:", err)
		return 1
	}
	ts := time.Now()
	if *createdAt != "" {
		ts, err = time.Parse(time.RFC3339, *createdAt)
		if err != nil {
			fmt.Fprintln(os.Stderr, "-created-at 需要 RFC3339 时间:", err)
			return 2
		}
	}
	m := selfupdate.NewManifest(*version, *osName, *arch, *keyID, bin, ts)
	if err := selfupdate.SignManifest(&m, priv); err != nil {
		fmt.Fprintln(os.Stderr, "清单签名失败:", err)
		return 1
	}
	pkg, err := selfupdate.BuildPackage(m, bin)
	if err != nil {
		fmt.Fprintln(os.Stderr, "打包失败:", err)
		return 1
	}
	// Self-check with the embedded public key before writing the artifact.
	parsed, err := selfupdate.ParsePackage(pkg)
	if err != nil {
		fmt.Fprintln(os.Stderr, "自检解析失败:", err)
		return 1
	}
	if err := selfupdate.Verify(parsed, selfupdate.ProductionKeys, *osName, *arch); err != nil {
		fmt.Fprintf(os.Stderr, "自检失败（公钥是否已填入 keys.go？）: %v\n", err)
		return 1
	}
	if err := os.MkdirAll(filepath.Dir(*out), 0o755); err != nil {
		fmt.Fprintln(os.Stderr, "创建输出目录失败:", err)
		return 1
	}
	if err := os.WriteFile(*out, pkg, 0o644); err != nil {
		fmt.Fprintln(os.Stderr, "写入更新包失败:", err)
		return 1
	}
	fmt.Printf("已签名: %s\n  版本 %s  %s/%s  大小 %d  sha256 %s\n  包大小 %d 字节\n",
		*out, m.Version, m.OS, m.Arch, m.Size, m.SHA256, len(pkg))
	return 0
}

func runVerify(args []string) int {
	fs := flag.NewFlagSet("verify", flag.ContinueOnError)
	in := fs.String("in", "", "package to verify")
	pubHex := fs.String("pub", "", "override public key (hex) instead of embedded keys")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *in == "" {
		fmt.Fprintln(os.Stderr, "需要 -in <pkg.sgup>")
		return 2
	}
	data, err := os.ReadFile(*in)
	if err != nil {
		fmt.Fprintln(os.Stderr, "读取更新包失败:", err)
		return 1
	}
	pkg, err := selfupdate.ParsePackage(data)
	if err != nil {
		fmt.Fprintln(os.Stderr, "解析失败:", err)
		return 1
	}
	keys := selfupdate.ProductionKeys
	if *pubHex != "" {
		b, err := hex.DecodeString(strings.TrimSpace(*pubHex))
		if err != nil || len(b) != ed25519.PublicKeySize {
			fmt.Fprintln(os.Stderr, "-pub 需要 64 位十六进制公钥")
			return 2
		}
		keys = map[string]ed25519.PublicKey{pkg.Manifest.KeyID: ed25519.PublicKey(b)}
	}
	m := pkg.Manifest
	if err := selfupdate.Verify(pkg, keys, m.OS, m.Arch); err != nil {
		fmt.Fprintln(os.Stderr, "校验失败:", err)
		return 1
	}
	fmt.Printf("校验通过: 版本 %s  %s/%s  大小 %d  sha256 %s\n  key_id %s  created_at %s\n",
		m.Version, m.OS, m.Arch, m.Size, m.SHA256, m.KeyID, m.CreatedAt)
	return 0
}

// loadPrivateKey reads the 32-byte Ed25519 seed stored as hex.
func loadPrivateKey(path string) ([]byte, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	seed, err := hex.DecodeString(strings.TrimSpace(string(raw)))
	if err != nil {
		return nil, err
	}
	if len(seed) != ed25519.SeedSize {
		return nil, errors.New("私钥长度必须为 32 字节（64 位十六进制）")
	}
	return seed, nil
}
