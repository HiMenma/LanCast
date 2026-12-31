//go:build windows

// Command receiver is the LanCast Windows receiver (pure Go standard library).
package main

import (
	"os"

	"lancast/internal/win"
)

func main() {
	os.Exit(win.RunCLI(os.Args[1:]))
}
