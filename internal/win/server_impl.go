//go:build windows

package win

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"lancast/internal/crypto"
	"lancast/internal/decoderapi"
	"lancast/internal/protocol"
	"lancast/internal/stream"
)

type decodeJob struct {
	enqueuedAt time.Time
	frame      *stream.Frame
	sess       *Session
}

// mediaPacket is one received UDP datagram plus its socket-read timestamp, so
// frame deadlines measure network arrival spread rather than mediaLoop lag.
type mediaPacket struct {
	pkt []byte
	at  time.Time
}

type decodeResult struct {
	frameID uint32
	ok      bool
}

type snapReq struct {
	reply chan protocol.SnapshotDoneMsg
}

// displayReq asks the kernel UI thread to show or hide the video display
// window in lazy (GUI kernel) mode.
type displayReq struct {
	show bool
	done chan error
}

// Session is one active streaming session.
type Session struct {
	wmu         sync.Mutex
	app         *App
	conn        net.Conn
	codec       string
	width       int
	height      int
	epoch       uint32
	forceFFmpeg atomic.Bool
	keys        *crypto.SessionKeys
	rcv         *stream.Receiver

	pktCh         chan mediaPacket
	decodeResults chan decodeResult
	idrReqCh      chan uint64
	done          chan struct{}
	closeOnce     sync.Once

	peerMu  sync.Mutex
	peerUDP *net.UDPAddr
	fbSeq   atomic.Uint64

	clockOffsetUs  atomic.Int64
	rttUs          atomic.Int64
	texW           atomic.Int32
	texH           atomic.Int32
	rxPkts         atomic.Uint64
	rxBytes        atomic.Uint64
	framesDecoded  atomic.Uint64
	decodeGapDrops atomic.Uint64
	decodeCalls    atomic.Uint64
	outFramesTotal atomic.Uint64
	mftBuffered    atomic.Int64
	fedToDecoder   atomic.Uint64

	recvStats atomic.Pointer[stream.ReceiverStats]

	mu                sync.Mutex
	decodeMs          []float64
	pipeline          []float64
	captureToComplete []float64
	localRxToPresent  []float64
	postDecodeMs      []float64
	mftWaitMs         []float64
	decoderPath       string
	lastErr           string
	started           time.Time
}

func (s *Session) writeControl(msgType byte, v any) {
	s.wmu.Lock()
	_ = s.conn.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
	_ = sendControl(s.conn, msgType, v)
	_ = s.conn.SetWriteDeadline(time.Time{})
	s.wmu.Unlock()
}

func (s *Session) close() {
	s.closeOnce.Do(func() { close(s.done) })
}

func (s *Session) setPeerUDP(addr *net.UDPAddr) {
	s.peerMu.Lock()
	if s.peerUDP == nil || s.peerUDP.Port != addr.Port || !s.peerUDP.IP.Equal(addr.IP) {
		s.peerUDP = &net.UDPAddr{IP: append(net.IP(nil), addr.IP...), Port: addr.Port}
	}
	s.peerMu.Unlock()
}

func (s *Session) getPeerUDP() *net.UDPAddr {
	s.peerMu.Lock()
	defer s.peerMu.Unlock()
	if s.peerUDP == nil {
		return nil
	}
	return &net.UDPAddr{IP: s.peerUDP.IP, Port: s.peerUDP.Port}
}

func (s *Session) sendFeedback(pktType byte, frameID uint32, payload []byte) {
	peer := s.getPeerUDP()
	if peer == nil || s.app.udpConn == nil {
		return
	}
	blk, err := protocol.PutBlock(payload)
	if err != nil {
		return
	}
	seq := s.fbSeq.Add(1)
	hdr := protocol.Header{
		Version:    protocol.Version,
		PktType:    pktType,
		Flags:      0,
		Epoch:      s.epoch,
		PacketSeq:  seq,
		FrameID:    frameID,
		PayloadLen: protocol.ShardSize,
		PTSUs:      uint64(time.Now().UnixMicro()),
	}
	wire, err := crypto.Seal(s.keys.K_R2S, s.keys.SaltR2S, hdr, blk)
	if err != nil {
		return
	}
	_, _ = s.app.udpConn.WriteToUDP(wire[:], peer)
}

func (s *Session) sendDecodeResult(frameID uint32, ok bool) {
	// Must never drop results: a dropped successful-IDR result would leave the
	// stream receiver stuck in NEED_IDR. decodeLoop is separable from mediaLoop
	// by the bounded channel, so a blocking send with session-done escape is safe.
	select {
	case s.decodeResults <- decodeResult{frameID: frameID, ok: ok}:
	case <-s.done:
	}
}

func (s *Session) recordDecode(ms float64) {
	s.mu.Lock()
	s.decodeMs = append(s.decodeMs, ms)
	if len(s.decodeMs) > 240 {
		s.decodeMs = s.decodeMs[len(s.decodeMs)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) recordCaptureToComplete(ms float64) {
	s.mu.Lock()
	s.captureToComplete = append(s.captureToComplete, ms)
	if len(s.captureToComplete) > 240 {
		s.captureToComplete = s.captureToComplete[len(s.captureToComplete)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) recordLocalRxToPresent(ms float64) {
	s.mu.Lock()
	s.localRxToPresent = append(s.localRxToPresent, ms)
	if len(s.localRxToPresent) > 240 {
		s.localRxToPresent = s.localRxToPresent[len(s.localRxToPresent)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) recordPostDecodeMs(ms float64) {
	s.mu.Lock()
	s.postDecodeMs = append(s.postDecodeMs, ms)
	if len(s.postDecodeMs) > 240 {
		s.postDecodeMs = s.postDecodeMs[len(s.postDecodeMs)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) recordMFTMs(ms float64) {
	s.mu.Lock()
	s.mftWaitMs = append(s.mftWaitMs, ms)
	if len(s.mftWaitMs) > 240 {
		s.mftWaitMs = s.mftWaitMs[len(s.mftWaitMs)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) recordPipeline(ms float64) {
	s.mu.Lock()
	s.pipeline = append(s.pipeline, ms)
	if len(s.pipeline) > 240 {
		s.pipeline = s.pipeline[len(s.pipeline)-240:]
	}
	s.mu.Unlock()
}

func (s *Session) setDecoderPath(p string) {
	s.mu.Lock()
	if p != "" {
		s.decoderPath = p
	}
	s.mu.Unlock()
}

func (s *Session) mediaLoop() {
	ticker := time.NewTicker(time.Millisecond)
	defer ticker.Stop()
	lastStore := time.Now()
	for {
		// Drain currently buffered packets in batches up to 256 before yielding.
		batch := 0
	drain:
		for batch < 256 {
			select {
			case mp := <-s.pktCh:
				s.rcv.HandlePacket(mp.pkt, mp.at)
				batch++
			default:
				break drain
			}
		}
		select {
		case mp := <-s.pktCh:
			s.rcv.HandlePacket(mp.pkt, mp.at)
		case dr := <-s.decodeResults:
			s.rcv.OnDecodeResult(dr.frameID, dr.ok, time.Now())
		case <-ticker.C:
		case <-s.done:
			return
		default:
			if batch > 0 {
				// Packets arrived during drain; continue immediately.
				if time.Since(lastStore) > 20*time.Millisecond {
					st := s.rcv.Stats()
					s.recvStats.Store(&st)
					lastStore = time.Now()
				}
				continue
			}
			time.Sleep(150 * time.Microsecond)
		}
		// Apply every pending decode result before ticking so an IDR decode
		// success is never queued behind a full packet batch.
		for i := 0; i < 16; i++ {
			select {
			case dr := <-s.decodeResults:
				s.rcv.OnDecodeResult(dr.frameID, dr.ok, time.Now())
			default:
				i = 16
			}
		}
		s.rcv.Tick(time.Now())
		if time.Since(lastStore) > 20*time.Millisecond {
			st := s.rcv.Stats()
			s.recvStats.Store(&st)
			lastStore = time.Now()
		}
	}
}

// App is the receiver application state.
type App struct {
	opts    ServerOptions
	dataDir string
	logMu   sync.Mutex
	id      *Identity
	peersMu sync.Mutex
	peers   []Peer

	win              *Window
	rend             *Renderer
	monitor          RECT
	clientW, clientH int
	dpi              int
	sid              int
	udpConn          *net.UDPConn
	tcpLn            net.Listener
	discConn         *net.UDPConn
	pin              string
	pinLockUntil     time.Time
	pinMu            sync.Mutex

	mu           sync.Mutex
	sess         *Session
	peerName     string
	peerIP       string
	pairingName  string
	deviceName   string
	localIP      string
	decodedQueue []*decoderapi.DecodedFrame
	lastRendered *decoderapi.DecodedFrame
	state        string
	waitingY     []byte
	waitingUV    []byte
	waitingW     int
	waitingH     int
	snapshots    []string
	decoderPath  string
	lastError    string

	decodeIn  chan decodeJob
	snapReqCh chan snapReq
	quit      atomic.Bool

	// Kernel lifecycle (GUI shell mode).
	stopCh       chan struct{}
	stopOnce     sync.Once
	bg           sync.WaitGroup
	displayReqCh chan displayReq
	kernel       *Kernel

	// rolling stats
	statMu         sync.Mutex
	lastStatTime   time.Time
	lastRxBytes    uint64
	lastDecodedCnt uint64
	lastPresentCnt uint64
	curDecodeFps   float64
	rateRxMbps     float64
	rateDecodeFps  float64
	rateRenderFps  float64
	curRenderFps   float64
	curRxMbps      float64

	framesPresented atomic.Uint64
}

func (a *App) logf(format string, args ...any) {
	msg := fmt.Sprintf("[%s] %s\n", time.Now().Format("15:04:05.000"), fmt.Sprintf(format, args...))
	a.logMu.Lock()
	defer a.logMu.Unlock()
	if a.opts.LogPath == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(a.opts.LogPath), 0o755)
	if f, err := os.OpenFile(a.opts.LogPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644); err == nil {
		f.WriteString(msg)
		f.Close()
	}
}

func (a *App) setError(msg string) {
	a.mu.Lock()
	a.lastError = msg
	a.mu.Unlock()
	a.logf("ERROR: %s", msg)
}

func (a *App) isTrusted(fp string) bool {
	if fp == "" {
		return false
	}
	a.peersMu.Lock()
	defer a.peersMu.Unlock()
	for _, p := range a.peers {
		if p.Fingerprint == fp {
			return true
		}
	}
	return false
}

func (a *App) addPeer(peer Peer) {
	a.peersMu.Lock()
	defer a.peersMu.Unlock()
	for i := range a.peers {
		if a.peers[i].Fingerprint == peer.Fingerprint {
			a.peers[i] = peer
			_ = SavePeers(a.dataDir, a.peers)
			return
		}
	}
	a.peers = append(a.peers, peer)
	_ = SavePeers(a.dataDir, a.peers)
}

func (a *App) supportedCodecs() []string {
	switch a.opts.DecoderPref {
	case "ffmpeg":
		return []string{"hevc"}
	case "mf":
		if mfCodecAvailable("hevc") {
			return []string{"hevc", "h264"}
		}
		return []string{"h264"}
	}
	// auto: hardware HEVC first (M3 encodes 4K60 HEVC with far more headroom
	// than H.264), then hardware H.264, then FFmpeg HEVC as a fallback.
	if mfCodecAvailable("hevc") {
		return []string{"hevc", "h264"}
	}
	return []string{"h264", "hevc"}
}

func (a *App) selectCodec(senderCodecs []string, want, codecPref, decoderPref string) (string, string) {
	has := func(list []string, c string) bool {
		for _, x := range list {
			if strings.EqualFold(x, c) {
				return true
			}
		}
		return false
	}
	// Hardware decode via Media Foundation when an MFT is available for the
	// codec; FFmpeg (d3d11va pipe) is only used when explicitly requested or
	// when no MF decoder exists for HEVC.
	mfH264 := decoderPref != "ffmpeg" && mfCodecAvailable("h264")
	mfHEVC := decoderPref != "ffmpeg" && mfCodecAvailable("hevc")
	ffHEVC := decoderPref != "mf"
	pickHEVC := func() (string, string) {
		if !has(senderCodecs, "hevc") {
			return "", ""
		}
		if mfHEVC {
			return "hevc", "mf"
		}
		if ffHEVC {
			return "hevc", "ffmpeg"
		}
		return "", ""
	}
	pickH264 := func() (string, string) {
		if mfH264 && has(senderCodecs, "h264") {
			return "h264", "mf"
		}
		return "", ""
	}
	if want != "" && want != "auto" {
		switch want {
		case "h264":
			if c, d := pickH264(); c != "" {
				return c, d
			}
		case "hevc":
			if c, d := pickHEVC(); c != "" {
				return c, d
			}
		}
	}
	switch codecPref {
	case "h264":
		if c, d := pickH264(); c != "" {
			return c, d
		}
	case "hevc":
		if c, d := pickHEVC(); c != "" {
			return c, d
		}
	}
	// auto: prefer hardware HEVC for the smoothest 4K60, then hardware H.264.
	if c, d := pickHEVC(); c != "" {
		return c, d
	}
	if c, d := pickH264(); c != "" {
		return c, d
	}
	return "", ""
}

func sendControl(conn net.Conn, msgType byte, v any) error {
	frame, err := protocol.EncodeControlJSON(msgType, v)
	if err != nil {
		return err
	}
	_, err = conn.Write(frame)
	return err
}

func hostname() string {
	h, err := os.Hostname()
	if err != nil || h == "" {
		return "windows-receiver"
	}
	return h
}

// buildWaitingPattern paints the idle screen (1920x1080 NV12).
func (a *App) buildWaitingPattern(ip string, pin string, pinRequired bool) {
	const w, h = 1920, 1080
	c := newNV12Canvas(w, h)
	c.FillRect(0, 0, w, h, 12, 12, 14)
	c.DrawText(160, 240, "LANCAST", 14, 255, 176, 77)
	c.DrawText(160, 400, "RECEIVER READY - WAITING FOR SENDER", 6, 235, 235, 235)
	c.DrawText(160, 500, "IP "+ip, 7, 200, 200, 200)
	c.DrawText(160, 610, "TCP 47800  UDP 47801", 6, 160, 160, 160)
	if pinRequired {
		c.DrawText(160, 740, "PAIRING PIN", 6, 160, 160, 160)
		c.DrawText(160, 810, pin, 16, 255, 176, 77)
	} else {
		c.DrawText(160, 740, "PAIRING DISABLED (AUTO ACCEPT)", 6, 160, 160, 160)
	}
	a.waitingY, a.waitingUV = c.Y, c.UV
	a.waitingW, a.waitingH = w, h
}

func (a *App) showWaiting() {
	if a.rend == nil || a.waitingY == nil {
		return
	}
	if err := a.rend.UploadNV12(a.waitingY, a.waitingUV, a.waitingW, a.waitingH); err != nil {
		a.logf("waiting upload error: %v", err)
		return
	}
	if err := a.rend.Render(""); err != nil {
		a.logf("waiting render error: %v", err)
	}
}

// localIPv4 returns the primary LAN IPv4 address.
func localIPv4() string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return "127.0.0.1"
	}
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, ad := range addrs {
			if ipn, ok := ad.(*net.IPNet); ok {
				if v4 := ipn.IP.To4(); v4 != nil && !v4.IsLoopback() {
					return v4.String()
				}
			}
		}
	}
	return "127.0.0.1"
}

// RunServer runs the Windows receiver until the window is closed or exit-after elapses.
// It is the CLI entry point; the GUI shell uses StartKernel instead.
func RunServer(opts ServerOptions) int {
	return runServer(opts, nil, nil, nil)
}

// runServer is the shared receiver loop. ready receives nil once the listeners
// and loops are up (or the startup error); stopCh requests shutdown; k is the
// GUI kernel handle (nil for the CLI).
func runServer(opts ServerOptions, ready chan<- error, stopCh <-chan struct{}, k *Kernel) int {
	runtime.LockOSThread()
	coInitialize(true)
	defer coUninitialize()
	if opts.TCPPort == 0 {
		opts.TCPPort = protocol.DefaultControlPort
	}
	if opts.UDPPort == 0 {
		opts.UDPPort = protocol.DefaultMediaPort
	}
	if opts.DiscoveryPort == 0 {
		opts.DiscoveryPort = protocol.DefaultDiscoveryPort
	}
	exe, _ := os.Executable()
	dataDir := opts.DataDir
	if dataDir == "" {
		dataDir = filepath.Dir(opts.StatsPath)
		if dataDir == "" || dataDir == "." {
			dataDir = filepath.Join(filepath.Dir(exe), "data")
		}
	}
	_ = os.MkdirAll(dataDir, 0o755)

	a := &App{
		opts:         opts,
		dataDir:      dataDir,
		decodeIn:     make(chan decodeJob, 4),
		snapReqCh:    make(chan snapReq, 4),
		displayReqCh: make(chan displayReq, 8),
		stopCh:       make(chan struct{}),
		kernel:       k,
		state:        "waiting",
	}
	if k != nil {
		k.app.Store(a)
	}
	fail := func(msg string) int {
		a.setError(msg)
		if ready != nil {
			ready <- fmt.Errorf("%s", msg)
		}
		return 1
	}
	a.logf("LanCast receiver starting: tcp=%d udp=%d discovery=%d decoder=%s codec=%s fullscreen=%v lazy=%v",
		opts.TCPPort, opts.UDPPort, opts.DiscoveryPort, opts.DecoderPref, opts.CodecPref, opts.Fullscreen, opts.LazyWindow)

	id, err := LoadOrCreateIdentity(dataDir)
	if err != nil {
		return fail("identity: " + err.Error())
	}
	a.id = id
	a.peers = LoadPeers(dataDir)
	a.deviceName = hostname()
	a.localIP = localIPv4()
	a.logf("device name=%s fingerprint=%s trustedPeers=%d", a.deviceName, id.Fingerprint, len(a.peers))

	if opts.Pin != "" {
		a.pin = opts.Pin
	} else {
		p, _ := crypto.RandomPIN()
		a.pin = p
	}
	pinRequired := opts.RequirePair && !opts.AutoAccept
	a.buildWaitingPattern(a.localIP, a.pin, pinRequired)

	// Primary monitor (needed for the display window and the discovery beacon).
	mons := EnumMonitors()
	if len(mons) == 0 {
		return fail("no monitors")
	}
	mon := mons[0]
	for _, m := range mons {
		if m.Primary {
			mon = m
			break
		}
	}
	a.monitor = mon.Rect
	a.sid = SessionID()

	// Network listeners first so the receiver is reachable while the window comes up.
	udpAddr := &net.UDPAddr{IP: net.IPv4zero, Port: opts.UDPPort}
	udpConn, err := net.ListenUDP("udp4", udpAddr)
	if err != nil {
		return fail("udp listen: " + err.Error())
	}
	a.udpConn = udpConn
	rcvBuf, sndBuf := setUDPBuffers(udpConn, 32<<20)
	a.logf("udp socket buffers: rcv=%d snd=%d", rcvBuf, sndBuf)
	ln, err := net.Listen("tcp4", fmt.Sprintf("0.0.0.0:%d", opts.TCPPort))
	if err != nil {
		return fail("tcp listen: " + err.Error())
	}
	a.tcpLn = ln
	if dc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4zero, Port: opts.DiscoveryPort}); err == nil {
		a.discConn = dc
	} else {
		a.logf("discovery listen failed: %v", err)
	}

	// Window + renderer. In lazy (GUI kernel) mode the display window is created
	// on the first streaming session and hidden when the session ends.
	if !opts.LazyWindow {
		if err := a.createDisplay(); err != nil {
			return fail(err.Error())
		}
		a.showWaiting()
	}

	// Pre-warm the decoder capability probe off the connection path: the first
	// MFT enumeration/activation can take seconds (Store extensions load
	// lazily), and handleConn consults mfCodecAvailable during negotiation.
	mfLog = a.logf
	go func() {
		t0 := time.Now()
		h264OK := mfCodecAvailable("h264")
		hevcOK := mfCodecAvailable("hevc")
		a.logf("decoder probe: mf h264=%v hevc=%v in %d ms", h264OK, hevcOK, time.Since(t0).Milliseconds())
	}()

	// Background loops.
	a.bg.Add(5)
	go func() { defer a.bg.Done(); a.tcpLoop() }()
	go func() { defer a.bg.Done(); a.udpLoop() }()
	go func() { defer a.bg.Done(); a.discoveryLoop() }()
	go func() { defer a.bg.Done(); a.decodeLoop() }()
	go func() { defer a.bg.Done(); a.statsLoop() }()
	if stopCh != nil {
		go func() {
			select {
			case <-stopCh:
				a.quit.Store(true)
			case <-a.stopCh:
			}
		}()
	}
	if opts.ExitAfter > 0 {
		go func() {
			time.Sleep(opts.ExitAfter)
			a.logf("exit-after elapsed, shutting down")
			a.quit.Store(true)
		}()
	}
	if ready != nil {
		ready <- nil
	}

	// UI / render loop on the locked kernel thread.
	for !a.quit.Load() {
		if !opts.LazyWindow && a.win != nil && a.win.Closed() {
			break
		}
		PumpMessages()
		if opts.LazyWindow {
			a.handleDisplayReqs()
		}
		a.uiTick()
		time.Sleep(400 * time.Microsecond)
	}
	a.shutdown()
	return 0
}

// createDisplay creates the video display window and its D3D11 renderer on
// the calling (kernel UI) thread.
func (a *App) createDisplay() error {
	rect := a.monitor
	if !a.opts.Fullscreen {
		rect = RECT{Left: 80, Top: 80, Right: 80 + 1280, Bottom: 80 + 720}
	}
	// In the GUI shell, fullscreen casts are topmost so the video comes to the
	// front even when another window owns the foreground. The CLI receiver keeps
	// its normal z-order so occluded automated runs stay fast and deterministic.
	topmost := a.opts.Fullscreen && a.opts.LazyWindow
	win, err := CreateWindow("LanCast Receiver", rect, a.opts.Fullscreen, topmost)
	if err != nil {
		return fmt.Errorf("window: %w", err)
	}
	win.HideOnClose = a.opts.LazyWindow
	a.win = win
	win.OnKeyDown = func(vk uint32) {
		if vk == vkEscape && !a.opts.Fullscreen {
			if a.opts.LazyWindow {
				win.Hide()
				a.endActiveSession()
			} else {
				win.closed = true
			}
		}
	}
	win.OnClose = func() {
		if a.opts.LazyWindow {
			a.endActiveSession()
		} else {
			a.quit.Store(true)
		}
	}
	win.Show()
	for i := 0; i < 10; i++ {
		PumpMessages()
		time.Sleep(20 * time.Millisecond)
	}
	a.clientW, a.clientH = GetClientRectSize(win.Hwnd)
	a.dpi = int(GetDpiForWindow(win.Hwnd))
	a.sid = SessionID()
	a.logf("window client=%dx%d dpi=%d session=%d monitor=(%d,%d %dx%d)",
		a.clientW, a.clientH, a.dpi, a.sid, a.monitor.Left, a.monitor.Top, a.monitor.W(), a.monitor.H())
	rend, err := NewRenderer(win.Hwnd, a.clientW, a.clientH, a.opts.Tearing)
	if err != nil {
		win.Destroy()
		a.win = nil
		return fmt.Errorf("renderer: %w", err)
	}
	a.rend = rend
	return nil
}

// ensureDisplay makes sure the display window exists and is visible (lazy mode).
func (a *App) ensureDisplay() error {
	if !a.opts.LazyWindow {
		return nil
	}
	req := displayReq{show: true, done: make(chan error, 1)}
	select {
	case a.displayReqCh <- req:
	case <-a.stopCh:
		return fmt.Errorf("receiver stopping")
	}
	select {
	case err := <-req.done:
		return err
	case <-a.stopCh:
		return fmt.Errorf("receiver stopping")
	}
}

func (a *App) requestHideDisplay() {
	if !a.opts.LazyWindow {
		return
	}
	select {
	case a.displayReqCh <- displayReq{show: false}:
	default:
	}
}

// handleDisplayReqs runs on the kernel UI thread and services lazy-mode
// display window requests from other goroutines.
func (a *App) handleDisplayReqs() {
	for {
		select {
		case req := <-a.displayReqCh:
			var err error
			if req.show {
				if a.win == nil {
					err = a.createDisplay()
					if err == nil {
						a.logf("display window created (lazy)")
						a.showWaiting()
					}
				} else {
					a.win.Show()
					a.showWaiting()
				}
			} else if a.win != nil {
				a.win.Hide()
			}
			if req.done != nil {
				req.done <- err
			}
		default:
			return
		}
	}
}

// endActiveSession closes the current streaming session's connection; its
// handler goroutine then runs endSession.
func (a *App) endActiveSession() {
	a.mu.Lock()
	s := a.sess
	a.mu.Unlock()
	if s != nil {
		s.close()
		s.conn.Close()
	}
}

func (a *App) shutdown() {
	a.logf("shutting down")
	a.stopOnce.Do(func() { close(a.stopCh) })
	if a.tcpLn != nil {
		a.tcpLn.Close()
	}
	if a.udpConn != nil {
		a.udpConn.Close()
	}
	if a.discConn != nil {
		a.discConn.Close()
	}
	a.mu.Lock()
	s := a.sess
	a.sess = nil
	a.state = "stopped"
	a.releaseDecodedQueueLocked()
	if a.lastRendered != nil && a.lastRendered.Release != nil {
		a.lastRendered.Release()
	}
	a.lastRendered = nil
	a.mu.Unlock()
	if s != nil {
		s.close()
		s.conn.Close()
	}
	// Wait for the loops (including decodeLoop, which closes its decoder on
	// stopCh) before releasing the D3D11 renderer they may reference.
	a.bg.Wait()
	if a.win != nil {
		a.win.Destroy()
		PumpMessages()
		a.win = nil
	}
	if a.rend != nil {
		a.rend.Close()
		a.rend = nil
	}
}

// maxDecodedQueue bounds the decoded-frame queue between the decode loop and
// the vsync-paced render loop. The render loop always presents the newest
// frame and releases older queued ones, so the queue only absorbs bursts
// (never adds steady-state latency); the cap guards against runaway memory.
const maxDecodedQueue = 3

// releaseDecodedQueueLocked frees queued decoded frames. Caller holds a.mu.
func (a *App) releaseDecodedQueueLocked() {
	for _, f := range a.decodedQueue {
		if f != nil && f.Release != nil {
			f.Release()
		}
	}
	a.decodedQueue = nil
}

// uiTick renders the newest decoded frame (latest-frame semantics: older queued
// frames are released unpresented, so latency stays at one vsync instead of
// growing when capture and display clocks drift apart).
func (a *App) uiTick() {
	a.mu.Lock()
	var f *decoderapi.DecodedFrame
	if n := len(a.decodedQueue); n > 0 {
		f = a.decodedQueue[n-1]
		for _, old := range a.decodedQueue[:n-1] {
			if old != nil && old.Release != nil {
				old.Release()
			}
		}
		a.decodedQueue = nil
	}
	a.mu.Unlock()
	if f != nil {
		if a.rend == nil {
			if f.Release != nil {
				f.Release()
			}
			return
		}
		var err error
		if f.IsGPU && f.SRVY != 0 {
			err = a.rend.RenderExternal(f.SRVY, f.SRVUV, f.Width, f.Height, f.TexW, f.TexH, "")
		} else {
			err = a.rend.Render("")
		}
		if err != nil {
			a.logf("render error: %v", err)
		}
		a.framesPresented.Add(1)
		now := time.Now().UnixMicro()
		a.mu.Lock()
		old := a.lastRendered
		a.lastRendered = f
		s := a.sess
		nowTime := time.Now()
		a.mu.Unlock()
		if old != nil && old.Release != nil {
			old.Release()
		}
		if s != nil {
			s.recordLocalRxToPresent(float64(nowTime.Sub(f.CompleteAt).Nanoseconds()) / 1e6)
			off := s.clockOffsetUs.Load()
			if off != 0 && f.PtsUs != 0 {
				capture := int64(f.PtsUs) + off
				latMs := float64(now-capture) / 1000.0
				if latMs > -50 && latMs < 2000 {
					s.recordPipeline(latMs)
				}
			}
		}
	}
	for {
		select {
		case req := <-a.snapReqCh:
			a.handleSnapshot(req)
		default:
			return
		}
	}
}

func (a *App) handleSnapshot(req snapReq) {
	a.mu.Lock()
	f := a.lastRendered
	a.mu.Unlock()
	path := filepath.Join(a.dataDir, fmt.Sprintf("snap_%d.bmp", time.Now().UnixMilli()))
	var err error
	if a.rend == nil {
		err = fmt.Errorf("display window is not active")
	} else if f != nil && f.IsGPU && f.SRVY != 0 {
		err = a.rend.RenderExternal(f.SRVY, f.SRVUV, f.Width, f.Height, f.TexW, f.TexH, path)
	} else {
		err = a.rend.Render(path)
	}
	msg := protocol.SnapshotDoneMsg{Path: path, Width: a.clientW, Height: a.clientH}
	if err != nil {
		msg.Error = err.Error()
		a.logf("snapshot failed: %v", err)
	} else {
		a.logf("snapshot written: %s", path)
		a.mu.Lock()
		a.snapshots = append(a.snapshots, path)
		a.mu.Unlock()
	}
	select {
	case req.reply <- msg:
	default:
	}
}

func (a *App) tcpLoop() {
	for {
		conn, err := a.tcpLn.Accept()
		if err != nil {
			return
		}
		go a.handleConn(conn)
	}
}

func (a *App) handleConn(conn net.Conn) {
	defer conn.Close()
	remote := ""
	if ra := conn.RemoteAddr(); ra != nil {
		remote = ra.String()
	}
	a.logf("tcp connection from %s", remote)
	_ = conn.SetDeadline(time.Now().Add(120 * time.Second))
	mt, payload, err := protocol.ReadControlFrame(conn)
	if err != nil || mt != protocol.MsgHello {
		a.logf("expected HELLO, got type=%d err=%v", mt, err)
		return
	}
	var hello protocol.Hello
	if err := json.Unmarshal(payload, &hello); err != nil {
		a.logf("bad HELLO json: %v", err)
		return
	}
	if hello.Version != protocol.Version {
		_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "version"})
		return
	}
	nonceA, err1 := base64.StdEncoding.DecodeString(hello.NonceA)
	pubA, err2 := base64.StdEncoding.DecodeString(hello.PubKey)
	if err1 != nil || err2 != nil || len(nonceA) != 32 || len(pubA) != 32 {
		_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "bad-keys"})
		return
	}
	if hello.SrcW <= 0 || hello.SrcH <= 0 {
		hello.SrcW, hello.SrcH = 3420, 2214
	}
	a.mu.Lock()
	busy := a.sess != nil
	a.mu.Unlock()
	if busy {
		_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "busy"})
		return
	}
	codec, decName := a.selectCodec(hello.Codecs, hello.WantCodec, a.opts.CodecPref, a.opts.DecoderPref)
	if codec == "" {
		_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "no-common-codec"})
		return
	}
	privB, err := crypto.GenerateX25519()
	if err != nil {
		return
	}
	nonceB, err := crypto.RandomNonce()
	if err != nil {
		return
	}
	shared, err := crypto.X25519Shared(privB, pubA)
	if err != nil {
		_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "ecdh"})
		return
	}
	keys, err := crypto.DeriveSession(shared, nonceA, nonceB, pubA, privB.PublicKey().Bytes())
	if err != nil {
		return
	}
	trusted := a.isTrusted(hello.Fingerprint)
	pinRequired := !trusted && !a.opts.AutoAccept && a.opts.RequirePair
	if pinRequired {
		a.setPairing(hello.DeviceName)
		defer a.clearPairing()
	}
	ack := protocol.HelloAck{
		Version:     protocol.Version,
		DeviceName:  hostname(),
		Fingerprint: a.id.Fingerprint,
		Platform:    "windows",
		Codecs:      a.supportedCodecs(),
		Decoders:    []string{"mf", "ffmpeg"},
		PinRequired: pinRequired,
		NonceB:      base64.StdEncoding.EncodeToString(nonceB),
		PubKey:      base64.StdEncoding.EncodeToString(privB.PublicKey().Bytes()),
	}
	if err := sendControl(conn, protocol.MsgHelloAck, ack); err != nil {
		return
	}
	a.logf("HELLO from %q fp=%s src=%dx%d codec=%s/%s trusted=%v pinRequired=%v",
		hello.DeviceName, shortFP(hello.Fingerprint), hello.SrcW, hello.SrcH, codec, decName, trusted, pinRequired)

	if pinRequired {
		a.pinMu.Lock()
		locked := time.Now().Before(a.pinLockUntil)
		a.pinMu.Unlock()
		if locked {
			_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "pin-locked"})
			return
		}
		failures := 0
		ok := false
		for !ok {
			mt, payload, err := protocol.ReadControlFrame(conn)
			if err != nil {
				a.logf("pairing read error: %v", err)
				return
			}
			if mt != protocol.MsgAuthPIN {
				continue
			}
			var ap protocol.AuthPIN
			if err := json.Unmarshal(payload, &ap); err != nil {
				continue
			}
			if keys.VerifyPinAuth(ap.MAC) {
				ok = true
				break
			}
			failures++
			a.logf("pairing PIN mismatch (%d/5) from %s", failures, hello.DeviceName)
			if failures >= 5 {
				a.pinMu.Lock()
				a.pinLockUntil = time.Now().Add(60 * time.Second)
				a.pinMu.Unlock()
				_ = sendControl(conn, protocol.MsgReject, protocol.Reject{Reason: "pin-failed"})
				return
			}
		}
		a.addPeer(Peer{Fingerprint: hello.Fingerprint, Name: hello.DeviceName, Platform: hello.Platform, PairedAt: time.Now().Unix()})
		a.logf("pairing accepted for %q fp=%s", hello.DeviceName, shortFP(hello.Fingerprint))
	}

	var eb [4]byte
	_, _ = rand.Read(eb[:])
	epoch := binary.BigEndian.Uint32(eb[:])
	if epoch == 0 {
		epoch = 1
	}
	accept := protocol.Accept{
		Codec: codec, Decoder: decName, Width: hello.SrcW, Height: hello.SrcH,
		Fps: 60, Bitrate: hello.Bitrate, Epoch: epoch, DeviceID: a.id.DeviceID,
	}
	if err := sendControl(conn, protocol.MsgAccept, accept); err != nil {
		return
	}
	sess, serr := a.startSession(conn, &hello, keys, codec, epoch)
	if serr != nil {
		a.logf("session start failed: %v", serr)
		return
	}
	defer a.endSession(sess)
	a.logf("session started: codec=%s decoder=%s epoch=%d %dx%d", codec, decName, epoch, hello.SrcW, hello.SrcH)
	lastStats := time.Now()
	lastPing := time.Now()

	// Buffered non-destructive stream reader: timeouts never discard bytes
	// already read from the TCP stream (unlike io.ReadFull with a deadline).
	var pending []byte
	tmp := make([]byte, 16384)
	for {
		_ = conn.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		n, rerr := conn.Read(tmp)
		if n > 0 {
			pending = append(pending, tmp[:n]...)
		}
		var frames []struct {
			mt byte
			p  []byte
		}
		for len(pending) > 0 {
			mt, payload, consumed, err := protocol.DecodeControlFrame(pending)
			if err != nil {
				if err.Error() == "protocol: truncated control frame" {
					break
				}
				// Short header (<5B): if <4 bytes wait for more; if >=4 bytes check n.
				if len(pending) < 4 {
					break
				}
				a.logf("control connection closed: %v", err)
				return
			}
			pending = pending[consumed:]
			frames = append(frames, struct {
				mt byte
				p  []byte
			}{mt, payload})
		}
		if len(frames) == 0 && rerr != nil {
			if ne, ok := rerr.(net.Error); ok && ne.Timeout() {
				if a.quit.Load() || !a.sessionActive(sess) {
					return
				}
			} else {
				a.logf("control connection closed: %v", rerr)
				return
			}
		}
		for _, fr := range frames {
			mt, payload := fr.mt, fr.p
			switch mt {
			case protocol.MsgPing:
				var p protocol.PingMsg
				if json.Unmarshal(payload, &p) == nil {
					t1 := uint64(time.Now().UnixMicro())
					t2 := uint64(time.Now().UnixMicro())
					sess.writeControl(protocol.MsgPong, protocol.PongMsg{T0Us: p.T0Us, T1Us: t1, T2Us: t2})
				}
			case protocol.MsgClockSync:
				var cs protocol.ClockSyncMsg
				if json.Unmarshal(payload, &cs) == nil {
					sess.clockOffsetUs.Store(cs.OffsetUs)
					sess.rttUs.Store(cs.RTTUs)
				}
			case protocol.MsgSnapshot:
				req := snapReq{reply: make(chan protocol.SnapshotDoneMsg, 1)}
				select {
				case a.snapReqCh <- req:
				case <-time.After(500 * time.Millisecond):
				}
				select {
				case done := <-req.reply:
					sess.writeControl(protocol.MsgSnapshotDone, done)
				case <-time.After(3 * time.Second):
					sess.writeControl(protocol.MsgSnapshotDone, protocol.SnapshotDoneMsg{Error: "timeout"})
				}
			case protocol.MsgIDRReq:
				// Sender explicitly asking for IDR? Not typical; keep as feedback.
			case protocol.MsgGoodbye, protocol.MsgStop:
				a.logf("session ended by sender (type=%d)", mt)
				return
			}
		}
		now := time.Now()
		if now.Sub(lastPing) >= time.Second {
			lastPing = now
			sess.writeControl(protocol.MsgPing, protocol.PingMsg{T0Us: uint64(now.UnixMicro())})
		}
		if now.Sub(lastStats) >= time.Second {
			lastStats = now
			st := a.buildStats(false)
			sess.writeControl(protocol.MsgStats, st)
		}
	}
}

func (a *App) sessionActive(s *Session) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.sess == s
}

func shortFP(fp string) string {
	if len(fp) > 12 {
		return fp[:12]
	}
	return fp
}

func (a *App) startSession(conn net.Conn, hello *protocol.Hello, keys *crypto.SessionKeys, codec string, epoch uint32) (*Session, error) {
	if err := a.ensureDisplay(); err != nil {
		return nil, err
	}
	remoteIP := net.IPv4(127, 0, 0, 1)
	if ra, ok := conn.RemoteAddr().(*net.TCPAddr); ok && ra.IP != nil {
		remoteIP = ra.IP
	}
	s := &Session{
		app: a, conn: conn, codec: codec, width: hello.SrcW, height: hello.SrcH,
		epoch: epoch, keys: keys,
		pktCh:         make(chan mediaPacket, 4096),
		decodeResults: make(chan decodeResult, 128),
		idrReqCh:      make(chan uint64, 8),
		done:          make(chan struct{}),
		peerUDP:       &net.UDPAddr{IP: remoteIP, Port: protocol.DefaultMediaPort},
		started:       time.Now(),
	}
	cfg := stream.ReceiverConfig{
		Key:              keys.K_S2R,
		Salt:             keys.SaltS2R,
		Epoch:            epoch,
		FrameDeadline:    protocol.DefaultFrameDeadlineMs * time.Millisecond,
		IDRFrameDeadline: protocol.DefaultIDRFrameDeadlineMs * time.Millisecond,
		IDRThrottle:      protocol.DefaultIDRThrottleMs * time.Millisecond,
		OnFrame: func(f *stream.Frame) {
			off := s.clockOffsetUs.Load()
			if off != 0 {
				capToComp := float64(f.CompleteAt.UnixMicro()-(int64(f.PTS)+off)) / 1000.0
				if capToComp > -50 && capToComp < 500 {
					s.recordCaptureToComplete(capToComp)
				}
			}
			a.enqueueDecode(s, f)
		},
		OnNack: func(seqs []uint64) { s.sendFeedback(protocol.PktNACK, 0, protocol.EncodeNACK(seqs)) },
		OnIDRReq: func(id uint64) {
			s.sendFeedback(protocol.PktIDRReq, uint32(id), protocol.EncodeU64(id))
			// TCP feedback is the redundant path; never block mediaLoop (and the
			// receiver mutex it holds) on a slow control connection.
			select {
			case s.idrReqCh <- id:
			default:
			}
		},
	}
	s.rcv = stream.NewReceiver(cfg)
	a.mu.Lock()
	a.sess = s
	a.peerName = hello.DeviceName
	a.peerIP = remoteIP.String()
	a.pairingName = ""
	a.framesPresented.Store(0)
	a.statMu.Lock()
	a.lastStatTime = time.Now()
	a.lastDecodedCnt = 0
	a.lastPresentCnt = 0
	a.lastRxBytes = 0
	a.statMu.Unlock()
	a.state = "streaming"
	a.lastError = ""
	a.mu.Unlock()
	go s.mediaLoop()
	go func() {
		for {
			select {
			case <-s.done:
				return
			case id := <-s.idrReqCh:
				s.writeControl(protocol.MsgIDRReq, protocol.IDRReqMsg{RequestID: id})
			}
		}
	}()
	return s, nil
}

func (a *App) setPairing(name string) {
	a.mu.Lock()
	a.pairingName = name
	a.mu.Unlock()
}

func (a *App) clearPairing() {
	a.mu.Lock()
	a.pairingName = ""
	a.mu.Unlock()
}

func (a *App) endSession(s *Session) {
	a.mu.Lock()
	if a.sess == s {
		a.sess = nil
		a.state = "waiting"
		a.peerName = ""
		a.peerIP = ""
	}
	a.releaseDecodedQueueLocked()
	if a.lastRendered != nil && a.lastRendered.Release != nil {
		a.lastRendered.Release()
	}
	a.lastRendered = nil
	a.mu.Unlock()
	s.close()
	// Give the media loop a moment, then show the waiting screen again (CLI)
	// or hide the display window (GUI kernel).
	time.Sleep(5 * time.Millisecond)
	if a.opts.LazyWindow {
		a.requestHideDisplay()
	} else {
		a.showWaiting()
	}
	a.logf("session closed")
}

func (a *App) enqueueDecode(s *Session, f *stream.Frame) {
	job := decodeJob{enqueuedAt: time.Now(), frame: f, sess: s}
	if f.IsIDR {
		// An IDR resets the reference chain: drop stale queued P-frames ahead of it.
		for {
			select {
			case old := <-a.decodeIn:
				_ = old
				continue
			default:
			}
			break
		}
	}
	select {
	case a.decodeIn <- job:
	default:
		// Decode queue full: drop oldest queued (unfed) frame to make room. This
		// is a pre-decoder drop, not a decoder error: the continuity check inside
		// decodeLoop (just before feeding MFT) detects the gap and requests a single
		// throttled IDR. Never report ok=false here or we thrash IDRs.
		select {
		case <-a.decodeIn:
		default:
		}
		select {
		case a.decodeIn <- job:
		default:
		}
	}
}

func (a *App) decodeLoop() {
	runtime.LockOSThread()
	coInitialize(false) // MTA
	defer coUninitialize()
	var dec decoderapi.Decoder
	var mf *MFDecoder
	var ff *FFmpegDecoder
	curCodec := ""
	curW, curH := 0, 0
	lastFedFrameID := uint32(0)
	haveFed := false
	closeDec := func() {
		if dec != nil {
			_ = dec.Close()
		}
		dec, mf, ff = nil, nil, nil
		curCodec, curW, curH = "", 0, 0
	}
	for {
		var job decodeJob
		select {
		case <-a.stopCh:
			closeDec()
			return
		case job = <-a.decodeIn:
		}
		s := job.sess

		select {
		case <-s.done:
			continue
		default:
		}
		if dec == nil || curCodec != s.codec || curW != s.width || curH != s.height {
			closeDec()
			var err error
			mfLog = a.logf
			useFFmpeg := a.opts.DecoderPref == "ffmpeg" || s.forceFFmpeg.Load()
			if useFFmpeg {
				ff, err = NewFFmpegDecoder(a.rend, a.opts.FFmpegPath, s.codec, s.width, s.height)
				dec = ff
			} else {
				mf, err = NewMFDecoder(a.rend, s.codec, s.width, s.height)
				dec = mf
			}
			if err != nil && !useFFmpeg && a.opts.DecoderPref != "mf" {
				a.logf("decoder init (%s) failed: %v; falling back to FFmpeg backend", s.codec, err)
				s.forceFFmpeg.Store(true)
				s.sendDecodeResult(job.frame.FrameID, false)
				continue
			}
			if err != nil {
				a.setError("decoder init: " + err.Error())
				s.sendDecodeResult(job.frame.FrameID, false)
				continue
			}
			curCodec, curW, curH = s.codec, s.width, s.height
			lastFedFrameID = 0
			haveFed = false
			if mf != nil {
				s.setDecoderPath(mf.Path())
			}
			if ff != nil {
				s.setDecoderPath(ff.Path())
			}
			a.logf("decoder ready: %s %dx%d", curCodec, curW, curH)
		}
		// Never feed a broken reference chain into the MFT: if the previous fed
		// frame is not frameID-1 and this frame is not an IDR, drop it and tell
		// the stream receiver to request an IDR.
		if !job.frame.IsIDR && haveFed && job.frame.FrameID != lastFedFrameID+1 {
			s.decodeGapDrops.Add(1)
			// Notify reassembly state machine directly (off mediaLoop goroutine);
			// its IDR throttle coalesces the burst into one IDR request.
			s.rcv.OnDecodeResult(job.frame.FrameID, false, time.Now())
			continue
		}
		s.fedToDecoder.Add(1)

		lastFedFrameID = job.frame.FrameID
		haveFed = true
		t0 := time.Now()
		decodedAt := time.Now()
		out, err := dec.Decode(job.frame.Data, job.frame.IsIDR, job.frame.FrameID, job.frame.PTS)
		dt := time.Since(t0).Seconds() * 1000
		s.recordDecode(dt)
		s.decodeCalls.Add(1)
		s.outFramesTotal.Add(uint64(len(out)))
		if err != nil {
			haveFed = false
			a.logf("decode error frame %d: %v", job.frame.FrameID, err)
			_ = dec.FlushAndReset()
			s.sendDecodeResult(job.frame.FrameID, false)
			continue
		}

		if len(out) > 0 {
			// MFT internal buffering depth: frames fed minus frames drained.
			s.mftBuffered.Add(1 - int64(len(out)))
			if s.mftBuffered.Load() < 0 {
				s.mftBuffered.Store(0)
			}
			// Queue every decoded frame in order for the render loop. The UI
			// pops one frame per Present (vsync paced); a small cap bounds latency
			// and only drops the oldest frame if the display falls far behind.
			for _, f := range out {
				if f.CompleteAt.IsZero() {
					f.CompleteAt = job.frame.CompleteAt
				}
				f.DecodedAt = decodedAt
			}
			last := out[len(out)-1]
			a.mu.Lock()
			a.decodedQueue = append(a.decodedQueue, out...)
			for len(a.decodedQueue) > maxDecodedQueue {
				old := a.decodedQueue[0]
				a.decodedQueue = a.decodedQueue[1:]
				if old != nil && old.Release != nil {
					old.Release()
				}
			}
			a.mu.Unlock()
			s.framesDecoded.Add(uint64(len(out)))
			s.texW.Store(int32(last.TexW))
			s.texH.Store(int32(last.TexH))
			if mf != nil {
				s.setDecoderPath(mf.Path())
			}
		} else {
			// One input fed, no output drained yet (decoder lookahead/buffering).
			s.mftBuffered.Add(1)
		}
		s.sendDecodeResult(job.frame.FrameID, true)
	}
}

func (a *App) udpLoop() {
	// Multiple concurrent readers on one net.UDPConn: Go's runtime uses IOCP
	// so all goroutines block efficiently without busy-polling.
	_ = a.udpConn.SetReadBuffer(32 << 20)
	for i := 0; i < 3; i++ {
		a.bg.Add(1)
		go func() { defer a.bg.Done(); a.udpReaderLoop() }()
	}
	<-a.stopCh
}

func (a *App) udpReaderLoop() {
	buf := make([]byte, protocol.PacketSize)
	for !a.quit.Load() {
		n, addr, err := a.udpConn.ReadFromUDP(buf)
		if err != nil {
			if a.quit.Load() {
				return
			}
			time.Sleep(time.Millisecond)
			continue
		}
		if n != protocol.PacketSize {
			continue
		}
		a.mu.Lock()
		s := a.sess
		a.mu.Unlock()
		if s == nil {
			continue
		}
		pkt := make([]byte, protocol.PacketSize)
		copy(pkt, buf)
		at := time.Now() // stamp at socket read, not when mediaLoop drains it
		s.setPeerUDP(addr)
		s.rxPkts.Add(1)
		s.rxBytes.Add(uint64(n))
		s.pktCh <- mediaPacket{pkt: pkt, at: at}
	}
}

func (a *App) discoveryLoop() {
	if a.discConn == nil {
		return
	}
	beacon := func() protocol.Beacon {
		return protocol.Beacon{
			DeviceID:    a.id.DeviceID,
			Name:        hostname(),
			Fingerprint: a.id.Fingerprint,
			Role:        "receiver",
			Platform:    "windows",
			TCPPort:     a.opts.TCPPort,
			UDPPort:     a.opts.UDPPort,
			Displays: []protocol.DisplayInfo{{
				ID: 1, Name: fmt.Sprintf("Monitor %dx%d", a.monitor.W(), a.monitor.H()),
				Width: a.monitor.W(), Height: a.monitor.H(),
			}},
			Version: "1.0",
		}
	}
	broadcast := func() {
		if pkt, err := protocol.EncodeDiscovery(protocol.DiscoveryBeacon, beacon()); err == nil {
			_, _ = a.discConn.WriteToUDP(pkt, &net.UDPAddr{IP: net.IPv4bcast, Port: a.opts.DiscoveryPort})
		}
	}
	broadcast()
	go func() {
		t := time.NewTicker(2 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-a.stopCh:
				return
			case <-t.C:
				broadcast()
			}
		}
	}()
	buf := make([]byte, 1500)
	for {
		n, addr, err := a.discConn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		typ, _, err := protocol.DecodeDiscovery(buf[:n])
		if err != nil || typ != protocol.DiscoveryProbe {
			continue
		}
		if pkt, err := protocol.EncodeDiscovery(protocol.DiscoveryBeacon, beacon()); err == nil {
			_, _ = a.discConn.WriteToUDP(pkt, addr)
		}
	}
}

func (a *App) statsLoop() {
	t := time.NewTicker(500 * time.Millisecond)
	defer t.Stop()
	a.lastStatTime = time.Now()
	for {
		select {
		case <-a.stopCh:
			return
		case <-t.C:
			a.writeStats()
		}
	}
}

func percentileSorted(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	i := int(float64(len(sorted)-1) * p)
	return sorted[i]
}

func (a *App) writeStats() {
	st := a.buildStats(true)
	if s := a.currentSession(); s != nil {
		s.mu.Lock()
		if len(s.localRxToPresent) > 10 {
			lp := append([]float64(nil), s.localRxToPresent...)
			sort.Float64s(lp)
			st.CompleteToPresentP50Ms = percentileSorted(lp, 0.5)
			st.CompleteToPresentP95Ms = percentileSorted(lp, 0.95)
		}
		if len(s.captureToComplete) > 10 {
			cc := append([]float64(nil), s.captureToComplete...)
			sort.Float64s(cc)
			st.CaptureToCompleteP50Ms = percentileSorted(cc, 0.5)
		}
		s.mu.Unlock()
	}
	_ = writeStatsJSON(a.opts.StatsPath, &st)
}

func (a *App) currentSession() *Session {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.sess
}

func (a *App) buildStats(updateRates bool) protocol.Stats {
	st := protocol.Stats{
		TimestampMs:  time.Now().UnixMilli(),
		SessionId:    a.sid,
		DpiForWindow: a.dpi,
		ClientW:      a.clientW,
		ClientH:      a.clientH,
		HudVisible:   false,
		State:        "waiting",
	}
	a.mu.Lock()
	s := a.sess
	state := a.state
	decPath := a.decoderPath
	lastErr := a.lastError
	st.Snapshots = append([]string(nil), a.snapshots...)
	a.mu.Unlock()
	st.LastError = lastErr
	if s != nil {
		st.State = state
		st.Codec = s.codec
		st.SrcW, st.SrcH = s.width, s.height
		tw, th := int(s.texW.Load()), int(s.texH.Load())
		if tw == 0 || th == 0 {
			tw, th = s.width, s.height
		}
		st.TexW, st.TexH = tw, th
		vp := aspectFitStats(s.width, s.height, a.clientW, a.clientH)
		st.DstX, st.DstY, st.DstW, st.DstH = vp[0], vp[1], vp[2], vp[3]
		if st.SrcW > 0 {
			st.Scale = float64(st.DstW) / float64(st.SrcW)
		}
		s.mu.Lock()
		dp := s.decoderPath
		decMs := append([]float64(nil), s.decodeMs...)
		pipes := append([]float64(nil), s.pipeline...)
		s.mu.Unlock()
		if dp != "" {
			decPath = dp
		}
		if rs := s.recvStats.Load(); rs != nil {
			st.LostPkts = rs.FramesDropped
			st.NackSentPkts = rs.NackSentPkts
			st.NackCount = rs.NackBatches
			st.FecRecovered = rs.FecRecovered
			st.FecParityPkts = rs.FecParityPkts
			st.IdrRequests = rs.IdrRequests
			st.IdrRecoveries = rs.IdrRecoveries
			st.DuplicateOrRetxPkts = rs.DuplicateOrRetxPkts
			st.AuthFailPkts = rs.AuthFailPkts
			st.FramesReceived = rs.FramesReceived
			st.FramesDropped = rs.FramesDropped
			st.WaitingForIDR = rs.WaitingForIDR
		}
		st.FramesDecoded = s.framesDecoded.Load()
		st.RenderQueueDepth = int(s.mftBuffered.Load())
		st.FramesPresented = a.framesPresented.Load()
		st.RxMbps = float64(s.rxBytes.Load()) * 8 / 1e6 / maxFloat(time.Since(s.started).Seconds(), 0.001)
		st.TxMbps = st.RxMbps
		st.ClockOffsetUs = s.clockOffsetUs.Load()
		st.UptimeS = time.Since(s.started).Seconds()
		if len(decMs) > 0 {
			avg := 0.0
			for _, v := range decMs {
				avg += v
			}
			st.DecodeMsAvg = avg / float64(len(decMs))
			sorted := append([]float64(nil), decMs...)
			sort.Float64s(sorted)
			st.DecodeMsP95 = percentileSorted(sorted, 0.95)
		}
		if len(pipes) > 0 {
			sorted := append([]float64(nil), pipes...)
			sort.Float64s(sorted)
			st.PipelineP50Ms = percentileSorted(sorted, 0.5)
			st.PipelineP95Ms = percentileSorted(sorted, 0.95)
		}
	} else {
		st.SrcW, st.SrcH = a.waitingW, a.waitingH
		st.TexW, st.TexH = a.waitingW, a.waitingH
		vp := aspectFitStats(a.waitingW, a.waitingH, a.clientW, a.clientH)
		st.DstX, st.DstY, st.DstW, st.DstH = vp[0], vp[1], vp[2], vp[3]
		st.PinRequired = a.opts.RequirePair && !a.opts.AutoAccept
	}
	// Rolling rates: updated ONLY by buildStats(true) (called once per 500ms by
	// statsLoop). TCP STATS push calls buildStats(false) so it never resets the
	// shared counter window and causes spurious 0-fps samples in stats.json.
	a.statMu.Lock()
	if updateRates {
		now := time.Now()
		dt := now.Sub(a.lastStatTime).Seconds()
		if dt > 0.05 {
			var rx uint64
			var decCnt uint64
			if s != nil {
				rx = s.rxBytes.Load()
				decCnt = s.framesDecoded.Load()
			}
			pres := a.framesPresented.Load()
			if a.lastRxBytes > 0 && rx >= a.lastRxBytes {
				a.rateRxMbps = float64(rx-a.lastRxBytes) * 8 / 1e6 / dt
			} else if s == nil {
				a.rateRxMbps = 0
			}
			if decCnt >= a.lastDecodedCnt {
				a.rateDecodeFps = float64(decCnt-a.lastDecodedCnt) / dt
			}
			if pres >= a.lastPresentCnt {
				a.rateRenderFps = float64(pres-a.lastPresentCnt) / dt
			}
			a.lastRxBytes = rx
			a.lastDecodedCnt = decCnt
			a.lastPresentCnt = pres
			a.lastStatTime = now
		}
	}
	st.RxMbps = a.rateRxMbps
	st.DecodeFps = a.rateDecodeFps
	st.Fps = st.DecodeFps
	st.RenderFps = a.rateRenderFps
	a.statMu.Unlock()
	if decPath != "" {
		st.DecoderPath = decPath
		if s != nil {
			st.DecoderPath = s.decoderPath
		}
	}
	if st.Fps == 0 && s != nil {
		st.Fps = st.DecodeFps
	}
	return st
}

func maxFloat(a, b float64) float64 {
	if a > b {
		return a
	}
	return b
}

func aspectFitStats(srcW, srcH, dstW, dstH int) [4]int {
	if srcW <= 0 || srcH <= 0 {
		return [4]int{0, 0, dstW, dstH}
	}
	// Local copy of scale.AspectFit to avoid an import cycle in stats code.
	s := float64(dstW) / float64(srcW)
	sh := float64(dstH) / float64(srcH)
	if sh < s {
		s = sh
	}
	vw := int(float64(srcW)*s + 0.5)
	vh := int(float64(srcH)*s + 0.5)
	if vw > dstW {
		vw = dstW
	}
	if vh > dstH {
		vh = dstH
	}
	return [4]int{(dstW - vw) / 2, (dstH - vh) / 2, vw, vh}
}

// setUDPBuffers requests large socket buffers and returns the effective sizes.
func setUDPBuffers(conn *net.UDPConn, size int) (rcv, snd int) {
	_ = conn.SetReadBuffer(size)
	_ = conn.SetWriteBuffer(size)
	if rc, err := conn.SyscallConn(); err == nil {
		_ = rc.Control(func(fd uintptr) {
			if v, err := syscall.GetsockoptInt(syscall.Handle(fd), 0xffff, 0x1002); err == nil {
				rcv = v
			}
			if v, err := syscall.GetsockoptInt(syscall.Handle(fd), 0xffff, 0x1001); err == nil {
				snd = v
			}
		})
	}
	return
}
