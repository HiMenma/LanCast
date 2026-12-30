//go:build !windows

// Command receiver is the LanCast Windows receiver. On non-Windows platforms
// this stub keeps `go build ./...` and `go test ./...` clean.
package main

import (
	"fmt"
	"os"
)

func main() {
	fmt.Fprintln(os.Stderr, "LanCast receiver is a Windows-only executable; build with GOOS=windows GOARCH=amd64 CGO_ENABLED=0.")
	os.Exit(2)
}
