//go:build windows

package main

import (
	"crypto/rand"
	"math/big"
	"strings"

	"github.com/egoist/mygo/plugins/preferences"
)

const (
	defaultTCPPort       = 47800
	defaultUDPPort       = 47801
	defaultDiscoveryPort = 47802
)

// settings are the receiver settings persisted through MyGo's preferences
// store (%APPDATA%\LanCast\preferences.json).
type settings struct {
	TCPPort    int
	UDPPort    int
	Pin        string
	Fullscreen bool
}

func defaultSettings() settings {
	return settings{
		TCPPort:    defaultTCPPort,
		UDPPort:    defaultUDPPort,
		Pin:        randomPin(),
		Fullscreen: true,
	}
}

// loadSettings reads the saved settings, writing defaults on first launch.
func loadSettings() settings {
	s := defaultSettings()
	needSave := false
	if !preferences.Get("tcpPort", &s.TCPPort) || !validPort(s.TCPPort) {
		s.TCPPort = defaultTCPPort
		needSave = true
	}
	if !preferences.Get("udpPort", &s.UDPPort) || !validPort(s.UDPPort) {
		s.UDPPort = defaultUDPPort
		needSave = true
	}
	if !preferences.Get("pin", &s.Pin) || !validPin(s.Pin) {
		s.Pin = randomPin()
		needSave = true
	}
	if !preferences.Get("fullscreen", &s.Fullscreen) {
		needSave = true
	}
	if s.TCPPort == s.UDPPort {
		s.UDPPort = defaultUDPPort
		if s.TCPPort == s.UDPPort {
			s.TCPPort = defaultTCPPort
		}
		needSave = true
	}
	if needSave {
		_ = saveSettings(s)
	}
	return s
}

func saveSettings(s settings) error {
	if err := preferences.Set("tcpPort", s.TCPPort); err != nil {
		return err
	}
	if err := preferences.Set("udpPort", s.UDPPort); err != nil {
		return err
	}
	if err := preferences.Set("pin", s.Pin); err != nil {
		return err
	}
	return preferences.Set("fullscreen", s.Fullscreen)
}

func validPort(p int) bool { return p >= 1024 && p <= 65535 }

func validPin(p string) bool {
	if len(p) != 6 {
		return false
	}
	for _, c := range p {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

func randomPin() string {
	var b strings.Builder
	for i := 0; i < 6; i++ {
		n, err := rand.Int(rand.Reader, big.NewInt(10))
		if err != nil {
			b.WriteByte('0')
			continue
		}
		b.WriteByte(byte('0' + n.Int64()))
	}
	return b.String()
}
