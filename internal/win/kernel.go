//go:build windows

package win

import (
	"sync"
	"sync/atomic"
)

// Kernel is a running receiver kernel owned by the GUI shell. It listens on
// the configured ports, creates the video display window on demand when a
// sender starts casting, and can be stopped and restarted with new settings.
type Kernel struct {
	app      atomic.Pointer[App]
	done     chan struct{}
	stopCh   chan struct{}
	stopOnce sync.Once
	stopped  atomic.Bool

	lastMu sync.Mutex
	last   KernelStatus
}

// StartKernel starts a receiver kernel in lazy-window (GUI) mode and returns
// once its listeners are up. A startup error (for example a port in use) is
// returned directly.
func StartKernel(opts ServerOptions) (*Kernel, error) {
	opts.LazyWindow = true
	k := &Kernel{
		done:   make(chan struct{}),
		stopCh: make(chan struct{}),
	}
	ready := make(chan error, 1)
	go func() {
		defer close(k.done)
		runServer(opts, ready, k.stopCh, k)
		k.stopped.Store(true)
	}()
	if err := <-ready; err != nil {
		<-k.done
		return nil, err
	}
	return k, nil
}

// Stop requests shutdown and waits until the kernel has fully exited (its
// listeners are closed, the display window destroyed and the decoder stopped).
func (k *Kernel) Stop() {
	k.stopOnce.Do(func() { close(k.stopCh) })
	<-k.done
}

// Done is closed when the kernel has exited.
func (k *Kernel) Done() <-chan struct{} { return k.done }

// Status returns a snapshot of the kernel state for the GUI shell.
func (k *Kernel) Status() KernelStatus {
	if app := k.app.Load(); app != nil && !k.stopped.Load() {
		st := app.kernelStatus()
		k.lastMu.Lock()
		k.last = st
		k.lastMu.Unlock()
		return st
	}
	k.lastMu.Lock()
	st := k.last
	k.lastMu.Unlock()
	st.Running = false
	if st.State != "error" {
		st.State = "stopped"
	}
	return st
}

// DeviceName returns this PC's host name as announced to senders.
func DeviceName() string { return hostname() }

// LocalIP returns this PC's LAN IPv4 address as shown to the user.
func LocalIP() string { return localIPv4() }

// kernelStatus builds a KernelStatus snapshot from the live App state.
func (a *App) kernelStatus() KernelStatus {
	st := KernelStatus{
		Running:       true,
		DeviceName:    a.deviceName,
		LocalIP:       a.localIP,
		Pin:           a.pin,
		TCPPort:       a.opts.TCPPort,
		UDPPort:       a.opts.UDPPort,
		DiscoveryPort: a.opts.DiscoveryPort,
		Fullscreen:    a.opts.Fullscreen,
	}
	if a.id != nil {
		st.Fingerprint = a.id.Fingerprint
	}
	a.mu.Lock()
	s := a.sess
	state := a.state
	st.PeerName = a.peerName
	st.PeerIP = a.peerIP
	pairing := a.pairingName
	st.LastError = a.lastError
	st.DecoderPath = a.decoderPath
	a.mu.Unlock()
	switch {
	case s != nil:
		st.State = "streaming"
		s.mu.Lock()
		if s.decoderPath != "" {
			st.DecoderPath = s.decoderPath
		}
		s.mu.Unlock()
		st.FramesDecoded = s.framesDecoded.Load()
	case pairing != "":
		st.State = "pairing"
		st.PeerName = pairing
	case st.LastError != "":
		st.State = "error"
	case state == "streaming" || state == "":
		st.State = "waiting"
	default:
		st.State = state
	}
	a.statMu.Lock()
	st.DecodeFps = a.rateDecodeFps
	st.RxMbps = a.rateRxMbps
	a.statMu.Unlock()
	return st
}
