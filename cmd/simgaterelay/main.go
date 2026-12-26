// simgaterelay is the optional public relay: devices dial in, apps reach
// them at http(s)://<relay>/d/<deviceID>/...
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"simgate/internal/relay"
)

func main() {
	control := flag.String("control", ":7443", "device tunnel listen address")
	httpAddr := flag.String("http", ":8080", "app-facing HTTP listen address")
	devices := flag.String("devices", "", "comma separated id:secret pairs")
	devicesFile := flag.String("devices-file", "", "JSON file: {\"deviceID\":\"secret\"}")
	flag.Parse()

	list := map[string]string{}
	if *devices != "" {
		for _, pair := range strings.Split(*devices, ",") {
			pair = strings.TrimSpace(pair)
			if pair == "" {
				continue
			}
			parts := strings.SplitN(pair, ":", 2)
			if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
				fmt.Fprintf(os.Stderr, "invalid -devices entry %q (want id:secret)\n", pair)
				os.Exit(2)
			}
			list[parts[0]] = parts[1]
		}
	}
	if *devicesFile != "" {
		b, err := os.ReadFile(*devicesFile)
		if err != nil {
			log.Fatalf("read devices file: %v", err)
		}
		var m map[string]string
		if err := json.Unmarshal(b, &m); err != nil {
			log.Fatalf("parse devices file: %v", err)
		}
		for k, v := range m {
			list[k] = v
		}
	}
	if len(list) == 0 {
		fmt.Fprintln(os.Stderr, "no devices configured: pass -devices id:secret or -devices-file")
		os.Exit(2)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	srv := relay.NewServer(relay.ServerConfig{
		ControlAddr: *control,
		HTTPAddr:    *httpAddr,
		Devices:     list,
	})

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		cancel()
	}()

	if err := srv.Run(ctx); err != nil {
		log.Println("relay stopped:", err)
	}
	time.Sleep(100 * time.Millisecond)
}
