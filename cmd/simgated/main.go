// simgated is the device-side SIMGate daemon: it exposes the modem (SMS,
// calls, voice PCM) as a local HTTP API and optionally tunnels it to a relay.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/hashicorp/mdns"

	"simgate/internal/modem"
	"simgate/internal/relay"
	"simgate/internal/selfupdate"
	"simgate/internal/server"
)

var version = "0.9.9" // device-side version; the iOS app is versioned separately (ios/SIMGate.xcodeproj)

func defaultPairFile() string {
	return filepath.Join(os.TempDir(), "simgate-pair.json")
}

func main() {
	args := os.Args[1:]
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		switch args[0] {
		case "pair":
			os.Exit(runPair(args[1:]))
		case "version":
			fmt.Println("simgated", version)
			return
		case "run":
			args = args[1:]
		default:
			fmt.Fprintf(os.Stderr, "未知子命令 %q（支持: run | pair | version）\n", args[0])
			os.Exit(2)
		}
	}
	os.Exit(runDaemon(args))
}

// runPair opens a pairing window by writing the code file the daemon reads.
func runPair(args []string) int {
	fs := flag.NewFlagSet("simgated pair", flag.ContinueOnError)
	pairFile := fs.String("pair-file", defaultPairFile(), "pairing code file")
	ttl := fs.Int("ttl", 120, "validity in seconds")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	pc, err := server.WritePairFile(*pairFile, time.Duration(*ttl)*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, "写入配对码失败:", err)
		return 1
	}
	fmt.Printf("配对码: %s （%d 秒内有效）\n", pc.Code, *ttl)
	fmt.Printf("在浏览器/App 的配对页输入该码；文件: %s\n", *pairFile)
	return 0
}

func runDaemon(args []string) int {
	fs := flag.NewFlagSet("simgated", flag.ContinueOnError)
	listen := fs.String("listen", ":8080", "LAN HTTP listen address")
	tlsAddr := fs.String("tls-addr", ":8443", "LAN HTTPS listen address for phone mic (empty disables)")
	stateDir := fs.String("state", "", "state directory (default /etc/simgate on Linux)")
	pairFile := fs.String("pair-file", defaultPairFile(), "pairing code file")
	name := fs.String("name", "", "device display name")
	backend := fs.String("modem", "mock", "modem backend: mock | at | e5")
	atDev := fs.String("at", "", "AT serial device for -modem at (e.g. /dev/ttyUSB2)")
	baud := fs.Int("baud", 115200, "AT serial baud")
	audioIn := fs.String("audio-in", "", "arecord ALSA device (optional)")
	audioOut := fs.String("audio-out", "", "aplay ALSA device (optional)")
	rate := fs.Int("rate", 8000, "voice PCM sample rate")
	relayAddr := fs.String("relay", "", "relay control address host:port (optional)")
	relayID := fs.String("relay-id", "", "device ID on the relay (default: device id)")
	relaySecret := fs.String("relay-secret", "", "shared secret for the relay")
	relayFP := fs.String("relay-fp", "", "relay control certificate SHA-256 fingerprint (hex) enabling TLS on the tunnel")
	useMDNS := fs.Bool("mdns", true, "announce _simgate._tcp via mDNS/Bonjour")
	updateTarget := fs.String("update-target", "/usr/bin/simgated", "binary path replaced by signed self-updates")
	selfUpdate := fs.Bool("self-update", true, "enable signed self-update via POST /api/v1/system/update")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *stateDir == "" {
		if runtime.GOOS == "linux" {
			*stateDir = "/etc/simgate"
		} else {
			*stateDir = "./simgate-state"
		}
	}

	// Signed self-update: an update that was rolled out by a previous
	// process is on trial until this binary has answered /api/v1/info for
	// HealthDelay seconds. A binary that keeps failing to come up is
	// replaced by the previous one before we even open the modem.
	upd := selfupdate.New(filepath.Join(*stateDir, "update"), *updateTarget, version)
	upd.Logf = log.Printf
	upd.Restart = func() {
		log.Printf("自更新：退出进程，由 procd 重新拉起新版本")
		os.Exit(0)
	}
	updAction := selfupdate.StartupNone
	if *selfUpdate {
		action, err := upd.OnStartup()
		if err != nil {
			log.Printf("自更新：启动检查失败: %v", err)
		}
		updAction = action
		if updAction == selfupdate.StartupRolledBack {
			log.Printf("自更新：新版本未能稳定启动，已恢复上一版本；退出后重新拉起")
			time.Sleep(200 * time.Millisecond)
			return 3
		}
	}

	var m modem.Modem
	switch *backend {
	case "mock":
		m = modem.NewMock()
	case "at":
		at, err := modem.NewAT(modem.ATConfig{Device: *atDev, Baud: *baud, AudioIn: *audioIn, AudioOut: *audioOut, SampleRate: *rate})
		if err != nil {
			log.Fatalf("AT 后端初始化失败: %v", err)
		}
		m = at
	case "e5":
		// Vendor firmware layer: ModemManager + e5-sms + e5-voice-native.
		// See internal/modem/e5.go for why the AT port is never opened here.
		m = modem.NewE5()
	default:
		log.Fatalf("未知 -modem %q（支持 mock | at | e5）", *backend)
	}
	defer m.Close()

	srv, err := server.New(server.Config{
		Listen:     *listen,
		StateDir:   *stateDir,
		PairFile:   *pairFile,
		DeviceName: *name,
		Version:    version,
		TLSAddr:    *tlsAddr,
	}, m)
	if err != nil {
		log.Fatalf("初始化失败: %v", err)
	}
	if *selfUpdate {
		srv.SetUpdater(upd)
	}
	if updAction == selfupdate.StartupTentative {
		// Health check: the new version must answer /api/v1/info with its own
		// version for the whole delay before the pending marker is committed.
		// Otherwise exit non-zero so procd restarts us (another attempt, and
		// after MaxStartupAttempts the previous binary is restored).
		addr := localAddr(*listen)
		go func() {
			ok := upd.WaitHealthy(upd.HealthDelay, func() bool {
				return infoReportsVersion(addr, version)
			})
			if ok {
				if err := upd.Commit(); err != nil {
					log.Printf("自更新：提交记录失败: %v", err)
				}
				return
			}
			log.Printf("自更新：新版本 %s 健康检查未通过（%s 未正常响应），退出等待重启或回滚", version, addr)
			time.Sleep(200 * time.Millisecond)
			os.Exit(3)
		}()
	}

	// First run: open a pairing window automatically so the device is usable
	// without an extra terminal command.
	if !srv.HasClients() {
		if pc, err := srv.OpenPairWindow(0); err == nil {
			log.Printf("尚未配对，已生成配对码 %s（120 秒内有效；之后可运行 `simgated pair` 重新生成）", pc.Code)
		}
	}
	log.Printf("设备 ID: %s  名称: %s", srv.DeviceID(), srv.DeviceName())

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Optional relay tunnel.
	if *relayAddr != "" {
		id := *relayID
		if id == "" {
			id = srv.DeviceID()
		}
		srv.SetRelay("connecting", "")
		rc := &relay.Client{
			Addr:     *relayAddr,
			ID:       id,
			Secret:   *relaySecret,
			Pin:      *relayFP,
			LocalAPI: localAddr(*listen),
			OnState: func(state, errMsg string) {
				srv.SetRelay(state, errMsg)
				if errMsg != "" {
					log.Printf("relay: %s (%s)", state, errMsg)
				} else {
					log.Printf("relay: %s", state)
				}
			},
		}
		go rc.Run(ctx)
	} else {
		srv.SetRelay("disabled", "")
	}

	// Optional mDNS / Bonjour announcement.
	var mdnsSrv *mdns.Server
	if *useMDNS {
		zone := &mdns.MDNSService{
			Instance: "SIMGate-" + srv.DeviceID(),
			Service:  "_simgate._tcp",
			Domain:   "local.",
			Port:     portOf(*listen),
			TXT:      []string{"id=" + srv.DeviceID(), "version=" + version, "backend=" + m.Name()},
		}
		if s, err := mdns.NewServer(&mdns.Config{Zone: zone}); err != nil {
			log.Printf("mDNS 未启用: %v", err)
		} else {
			mdnsSrv = s
			defer mdnsSrv.Shutdown()
		}
	}

	// Run the HTTP server and wait for a signal.
	errCh := make(chan error, 1)
	go func() { errCh <- srv.Start() }()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	select {
	case <-sigCh:
		log.Println("正在关闭…")
	case err := <-errCh:
		if err != nil {
			log.Println("服务退出:", err)
		}
	}
	cancel()
	shutCtx, shutCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer shutCancel()
	_ = srv.Shutdown(shutCtx)
	return 0
}

func localAddr(listen string) string {
	_, port, err := net.SplitHostPort(listen)
	if err != nil || port == "" {
		return "127.0.0.1:8080"
	}
	return "127.0.0.1:" + port
}

func portOf(addr string) int {
	_, port, err := net.SplitHostPort(addr)
	if err != nil {
		return 8080
	}
	n, err := strconv.Atoi(port)
	if err != nil || n <= 0 {
		return 8080
	}
	return n
}

// infoReportsVersion probes the local HTTP API and reports whether /api/v1/info
// answers with version == want (the self-update health check).
func infoReportsVersion(addr, want string) bool {
	client := &http.Client{Timeout: 1500 * time.Millisecond}
	resp, err := client.Get("http://" + addr + "/api/v1/info")
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false
	}
	var info struct {
		Version string `json:"version"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&info); err != nil {
		return false
	}
	return info.Version == want
}
