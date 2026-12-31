//go:build windows

package main

import (
	"bytes"
	_ "embed"
	"log"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/egoist/mygo"
	_ "github.com/egoist/mygo/plugins/automation"
	"github.com/egoist/mygo/plugins/updater"
	"github.com/egoist/mygo/ui"

	"lancast/internal/win"
	"lancast/locales"
)

//go:embed assets/tray.png
var trayIconPNG []byte

//go:embed assets/tray-dev.png
var trayDevIconPNG []byte

func main() {
	// GUI and CLI coexist in one executable: with arguments the app behaves
	// exactly like receiver.exe (e2e flags such as --self-test-ui, --exit-after,
	// --auto-accept ...), without arguments it starts the MyGo GUI shell.
	if len(os.Args) > 1 {
		os.Exit(win.RunCLI(os.Args[1:]))
	}
	if !mygo.App.RequestSingleInstanceLock() {
		return // the running instance is brought to the front instead
	}
	// Signed auto-updates through MyGo's updater (configured in mygo.config.ts).
	mygo.Use(updater.Plugin)
	s := newShell()
	mygo.App.OnSecondInstance(func(args []string, workingDir string) {
		s.showMainWindow()
	})
	mygo.App.OnBeforeQuit(func(e *mygo.QuitEvent) {
		s.quitting.Store(true)
	})
	mygo.App.OnWillQuit(func(e *mygo.QuitEvent) {
		s.stopKernel()
	})
	mygo.App.WhenReady(func() {
		s.ready()
	})
	if err := mygo.App.Run(); err != nil {
		log.Fatal(err)
	}
}

// statusView is the comparable snapshot the native UI and tray render.
type statusView struct {
	State      string // starting|waiting|pairing|streaming|stopped|error
	PeerName   string
	Error      string
	Decoder    string
	Pin        string
	DeviceName string
	LocalIP    string
	Fps        float64
	Mbps       float64
	Running    bool
	TCPPort    int
	UDPPort    int
}

// shell owns the MyGo window, tray, native UI signals and the receiver kernel.
type shell struct {
	mu        sync.Mutex
	kernel    *win.Kernel
	starting  bool
	startErr  string
	applied   settings
	lastDev   string
	lastIP    string
	win       *mygo.Window
	tray      *mygo.Tray
	ctx       *ui.Context
	quitting  atomic.Bool
	statusItem *mygo.MenuItem
	toggleItem *mygo.MenuItem
	showItem   *mygo.MenuItem
	quitItem   *mygo.MenuItem

	// Form signals (edited in the window).
	tcpPort      *ui.Signal[float64]
	udpPort      *ui.Signal[float64]
	pin          *ui.Signal[string]
	fullscreen   *ui.Signal[bool]
	startAtLogin *ui.Signal[bool]
	formError    *ui.Signal[string]

	// Live status shown in the window.
	status *ui.Signal[statusView]
}

func newShell() *shell {
	st := loadSettings()
	dev := win.DeviceName()
	ip := win.LocalIP()
	return &shell{
		applied:      st,
		lastDev:      dev,
		lastIP:       ip,
		tcpPort:      ui.NewSignal(float64(st.TCPPort)),
		udpPort:      ui.NewSignal(float64(st.UDPPort)),
		pin:          ui.NewSignal(st.Pin),
		fullscreen:   ui.NewSignal(st.Fullscreen),
		startAtLogin: ui.NewSignal(false),
		formError:    ui.NewSignal(""),
		status: ui.NewSignal(statusView{
			State:      "starting",
			Pin:        st.Pin,
			DeviceName: dev,
			LocalIP:    ip,
			Running:    true,
			TCPPort:    st.TCPPort,
			UDPPort:    st.UDPPort,
		}),
	}
}

func (s *shell) ready() {
	// Keep the CLI receiver next to the app in sync with the bundled resource
	// (auto-updates replace the resource but do not re-run the installer hooks).
	syncBundledCLI()

	s.startAtLogin.Set(mygo.App.OpenAtLogin())

	s.win = mygo.NewWindow(mygo.WindowOptions{
		Title:     "LanCast",
		Width:     540,
		Height:    820,
		MinWidth:  480,
		MinHeight: 640,
		StateKey:  "main",
		Hidden:    mygo.App.WasOpenedAtLogin(),
		Content:   ui.View(s.view),
	})
	s.win.OnClose(func(e *mygo.CloseEvent) {
		if s.quitting.Load() {
			return
		}
		// Closing the main window keeps LanCast running in the tray.
		e.PreventDefault()
		s.win.Hide()
	})

	s.createTray()
	s.startPoller()
	s.startKernel()
}

func (s *shell) createTray() {
	icon := trayIconPNG
	if mygo.IsDev() {
		icon = trayDevIconPNG
	}
	s.statusItem = &mygo.MenuItem{ID: "status", Label: locales.TrayStatusStopped(), Disabled: true}
	s.toggleItem = &mygo.MenuItem{ID: "toggle", Label: locales.StopReceiving(), Click: func(*mygo.MenuItem, *mygo.Window) {
		s.toggleKernel()
	}}
	s.showItem = &mygo.MenuItem{ID: "show", Label: locales.ShowWindow(), Click: func(*mygo.MenuItem, *mygo.Window) {
		s.showMainWindow()
	}}
	s.quitItem = &mygo.MenuItem{ID: "quit", Label: locales.QuitApp(), Click: func(*mygo.MenuItem, *mygo.Window) {
		s.quitting.Store(true)
		mygo.App.Quit()
	}}
	tray, err := mygo.NewTray(mygo.TrayOptions{
		ID:      "lancast",
		Icon:    icon,
		ToolTip: locales.TrayTooltipStopped(),
		Menu: mygo.NewMenu([]*mygo.MenuItem{
			s.statusItem,
			mygo.Separator(),
			s.toggleItem,
			s.showItem,
			mygo.Separator(),
			s.quitItem,
		}),
	})
	if err != nil {
		log.Printf("tray: %v", err)
		return
	}
	s.tray = tray
}

func (s *shell) showMainWindow() {
	if s.win == nil {
		return
	}
	if s.win.IsMinimized() {
		s.win.Restore()
	}
	s.win.Show()
	s.win.Focus()
}

func (s *shell) startPoller() {
	go func() {
		t := time.NewTicker(300 * time.Millisecond)
		defer t.Stop()
		for range t.C {
			if s.quitting.Load() {
				return
			}
			v := s.computeStatus()
			mygo.RunOnMain(func() {
				if s.quitting.Load() {
					return
				}
				s.applyStatus(v)
			})
		}
	}()
}

func round1(v float64) float64 { return math.Round(v*10) / 10 }

func (s *shell) computeStatus() statusView {
	s.mu.Lock()
	k := s.kernel
	starting := s.starting
	startErr := s.startErr
	applied := s.applied
	dev := s.lastDev
	ip := s.lastIP
	s.mu.Unlock()

	if k != nil {
		st := k.Status()
		v := statusView{
			State:      st.State,
			PeerName:   st.PeerName,
			Error:      st.LastError,
			Decoder:    st.DecoderPath,
			Pin:        st.Pin,
			DeviceName: st.DeviceName,
			LocalIP:    st.LocalIP,
			Fps:        round1(st.DecodeFps),
			Mbps:       round1(st.RxMbps),
			Running:    st.Running,
			TCPPort:    st.TCPPort,
			UDPPort:    st.UDPPort,
		}
		if st.DeviceName != "" || st.LocalIP != "" {
			s.mu.Lock()
			s.lastDev = st.DeviceName
			s.lastIP = st.LocalIP
			s.mu.Unlock()
		}
		return v
	}

	v := statusView{
		State:      "stopped",
		Pin:        applied.Pin,
		DeviceName: dev,
		LocalIP:    ip,
		TCPPort:    applied.TCPPort,
		UDPPort:    applied.UDPPort,
	}
	switch {
	case starting:
		v.State = "starting"
		v.Running = true
	case startErr != "":
		v.State = "error"
		v.Error = startErr
	}
	return v
}

func (s *shell) applyStatus(v statusView) {
	s.status.Set(v)
	if s.tray == nil {
		return
	}
	receiving := v.Running && v.State != "error"
	if receiving {
		s.statusItem.SetLabel(locales.TrayStatusReceiving())
		s.toggleItem.SetLabel(locales.StopReceiving())
		if v.State == "streaming" {
			s.tray.SetToolTip(locales.TrayTooltipStreaming(v.PeerName))
		} else {
			s.tray.SetToolTip(locales.TrayTooltipWaiting())
		}
		return
	}
	s.statusItem.SetLabel(locales.TrayStatusStopped())
	s.toggleItem.SetLabel(locales.StartReceiving())
	s.tray.SetToolTip(locales.TrayTooltipStopped())
}

func (s *shell) startKernel() {
	s.mu.Lock()
	if s.kernel != nil || s.starting {
		s.mu.Unlock()
		return
	}
	applied := s.applied
	s.starting = true
	s.startErr = ""
	s.mu.Unlock()

	dataDir, err := mygo.App.Path(mygo.PathUserData)
	if err != nil {
		dataDir = filepath.Join(os.Getenv("APPDATA"), "LanCast")
	}
	dataDir = filepath.Join(dataDir, "receiver")
	opts := win.ServerOptions{
		TCPPort:       applied.TCPPort,
		UDPPort:       applied.UDPPort,
		DiscoveryPort: defaultDiscoveryPort,
		Fullscreen:    applied.Fullscreen,
		DecoderPref:   "auto",
		FFmpegPath:    "ffmpeg",
		CodecPref:     "auto",
		Pin:           applied.Pin,
		RequirePair:   true,
		AutoAccept:    false,
		DataDir:       dataDir,
		StatsPath:     filepath.Join(dataDir, "stats.json"),
		LogPath:       filepath.Join(dataDir, "receiver.log"),
	}
	go func() {
		k, err := win.StartKernel(opts)
		mygo.RunOnMain(func() {
			s.mu.Lock()
			s.starting = false
			if err != nil {
				s.startErr = err.Error()
				s.mu.Unlock()
				s.applyStatus(s.computeStatus())
				return
			}
			if s.quitting.Load() {
				s.mu.Unlock()
				k.Stop()
				return
			}
			s.kernel = k
			s.startErr = ""
			s.mu.Unlock()
			s.applyStatus(s.computeStatus())
		})
	}()
	s.applyStatus(s.computeStatus())
}

func (s *shell) stopKernel() {
	s.mu.Lock()
	k := s.kernel
	s.kernel = nil
	s.starting = false
	s.mu.Unlock()
	if k != nil {
		k.Stop()
	}
	if !s.quitting.Load() {
		s.applyStatus(s.computeStatus())
	}
}

func (s *shell) toggleKernel() {
	s.mu.Lock()
	k := s.kernel
	starting := s.starting
	s.mu.Unlock()
	if starting {
		return
	}
	if k != nil && k.Status().Running {
		s.stopKernel()
		return
	}
	s.stopKernel()
	s.startKernel()
}

// applySettings validates the form, persists it through MyGo preferences and
// restarts the receiver kernel when it was running.
func (s *shell) applySettings() {
	tcp := int(math.Round(s.tcpPort.Peek()))
	udp := int(math.Round(s.udpPort.Peek()))
	pin := strings.TrimSpace(s.pin.Peek())
	if !validPin(pin) {
		s.formError.Set(locales.InvalidPIN())
		return
	}
	if !validPort(tcp) || !validPort(udp) || tcp == udp {
		s.formError.Set(locales.InvalidPorts())
		return
	}
	s.formError.Set("")
	st := settings{TCPPort: tcp, UDPPort: udp, Pin: pin, Fullscreen: s.fullscreen.Peek()}
	if err := saveSettings(st); err != nil {
		s.formError.Set(locales.SaveFailed(err.Error()))
		return
	}
	s.mu.Lock()
	s.applied = st
	running := s.kernel != nil || s.starting
	s.mu.Unlock()
	if s.ctx != nil {
		s.ctx.Toast(locales.AppliedToast())
	}
	if running {
		s.stopKernel()
		s.startKernel()
	} else {
		s.applyStatus(s.computeStatus())
	}
}

func (s *shell) onStartAtLogin(v, prev bool) {
	if v == prev {
		return
	}
	if err := mygo.App.SetOpenAtLogin(v); err != nil {
		if s.ctx != nil {
			s.ctx.Toast(locales.LoginFailed(err.Error()))
		}
		s.startAtLogin.Set(prev)
	}
}

// syncBundledCLI keeps <exe dir>\receiver.exe identical to the CLI receiver
// bundled in the app resources (cli\receiver.exe). The installer hook copies
// it once; this keeps it current after MyGo auto-updates, which replace the
// resource files without re-running the NSIS macro.
func syncBundledCLI() {
	res, err := mygo.App.Path(mygo.PathResources)
	if err != nil {
		return
	}
	exe, err := mygo.App.Path(mygo.PathExe)
	if err != nil {
		return
	}
	src := filepath.Join(res, "cli", "receiver.exe")
	if _, err := os.Stat(src); err != nil {
		alt := filepath.Join(res, "windows-amd64", "cli", "receiver.exe")
		if _, err2 := os.Stat(alt); err2 != nil {
			return
		}
		src = alt
	}
	dst := filepath.Join(filepath.Dir(exe), "receiver.exe")
	srcData, err := os.ReadFile(src)
	if err != nil {
		return
	}
	if dstData, err := os.ReadFile(dst); err == nil && bytes.Equal(srcData, dstData) {
		return
	}
	tmp := dst + ".tmp"
	if err := os.WriteFile(tmp, srcData, 0o755); err != nil {
		return
	}
	if err := os.Rename(tmp, dst); err != nil {
		_ = os.Remove(tmp)
	}
}
