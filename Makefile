GO ?= go
BIN := bin

.PHONY: all build test vet linux-arm64 linux-amd64 clean

all: build

build:
	$(GO) build -o $(BIN)/simgated ./cmd/simgated
	$(GO) build -o $(BIN)/simgaterelay ./cmd/simgaterelay

test:
	$(GO) test ./...

vet:
	$(GO) vet ./...

linux-arm64:
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 $(GO) build -trimpath -ldflags="-s -w" -o $(BIN)/simgated-linux-arm64 ./cmd/simgated
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 $(GO) build -trimpath -ldflags="-s -w" -o $(BIN)/simgaterelay-linux-arm64 ./cmd/simgaterelay

linux-amd64:
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 $(GO) build -trimpath -ldflags="-s -w" -o $(BIN)/simgated-linux-amd64 ./cmd/simgated
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 $(GO) build -trimpath -ldflags="-s -w" -o $(BIN)/simgaterelay-linux-amd64 ./cmd/simgaterelay

clean:
	rm -rf $(BIN)
