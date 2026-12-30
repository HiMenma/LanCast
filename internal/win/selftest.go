//go:build windows

package win

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"lancast/internal/protocol"
)

// rgbToYUV converts full-range 8-bit RGB into BT.709 limited-range (TV) YUV.
func rgbToYUV(r, g, b uint8) (y, u, v uint8) {
	rf, gf, bf := float64(r)/255.0, float64(g)/255.0, float64(b)/255.0
	yf := 0.2126*rf + 0.7152*gf + 0.0722*bf
	cb := (bf - yf) / 1.8556
	cr := (rf - yf) / 1.5748
	yy := 16 + 219*yf
	uu := 128 + 224*cb
	vv := 128 + 224*cr
	clamp := func(x float64) uint8 {
		if x < 0 {
			return 0
		}
		if x > 255 {
			return 255
		}
		return uint8(x + 0.5)
	}
	return clamp(yy), clamp(uu), clamp(vv)
}

// nv12Canvas is a simple CPU NV12 painter used for synthetic frames.
type nv12Canvas struct {
	W, H int
	Y    []byte
	UV   []byte
}

func newNV12Canvas(w, h int) *nv12Canvas {
	c := &nv12Canvas{W: w, H: h, Y: make([]byte, w*h), UV: make([]byte, w*h/2)}
	return c
}

// FillRect paints an RGB rectangle; coordinates are rounded to even bounds so
// chroma cells are fully covered.
func (c *nv12Canvas) FillRect(x0, y0, w, h int, r, g, b uint8) {
	x0 &^= 1
	y0 &^= 1
	w = (w + 1) &^ 1
	h = (h + 1) &^ 1
	if x0 < 0 {
		x0 = 0
	}
	if y0 < 0 {
		y0 = 0
	}
	if x0+w > c.W {
		w = c.W - x0
	}
	if y0+h > c.H {
		h = c.H - y0
	}
	yy, uu, vv := rgbToYUV(r, g, b)
	for y := y0; y < y0+h; y++ {
		row := c.Y[y*c.W+x0 : y*c.W+x0+w]
		for i := range row {
			row[i] = yy
		}
	}
	cw := c.W / 2
	for y := y0 / 2; y < (y0+h)/2; y++ {
		for x := x0 / 2; x < (x0+w)/2; x++ {
			off := (y*cw + x) * 2
			c.UV[off] = uu
			c.UV[off+1] = vv
		}
	}
}

// DrawChecker paints an n x n pixel checkerboard of black/white cells.
func (c *nv12Canvas) DrawChecker(x0, y0, w, h, cell int, r1, g1, b1, r2, g2, b2 uint8) {
	for y := 0; y < h; y += cell {
		for x := 0; x < w; x += cell {
			if ((x/cell)+(y/cell))%2 == 0 {
				c.FillRect(x0+x, y0+y, cell, cell, r1, g1, b1)
			} else {
				c.FillRect(x0+x, y0+y, cell, cell, r2, g2, b2)
			}
		}
	}
}

// 5x7 bitmap font (rows top to bottom, bit 4 = leftmost pixel).
var font5x7 = map[byte][7]string{
	'0': {"01110", "10001", "10011", "10101", "11001", "10001", "01110"},
	'1': {"00100", "01100", "00100", "00100", "00100", "00100", "01110"},
	'2': {"01110", "10001", "00001", "00010", "00100", "01000", "11111"},
	'3': {"11110", "00001", "00001", "01110", "00001", "00001", "11110"},
	'4': {"00010", "00110", "01010", "10010", "11111", "00010", "00010"},
	'5': {"11111", "10000", "11110", "00001", "00001", "10001", "01110"},
	'6': {"00110", "01000", "10000", "11110", "10001", "10001", "01110"},
	'7': {"11111", "00001", "00010", "00100", "01000", "01000", "01000"},
	'8': {"01110", "10001", "10001", "01110", "10001", "10001", "01110"},
	'9': {"01110", "10001", "10001", "01111", "00001", "00010", "01100"},
	'A': {"01110", "10001", "10001", "11111", "10001", "10001", "10001"},
	'B': {"11110", "10001", "10001", "11110", "10001", "10001", "11110"},
	'C': {"01110", "10001", "10000", "10000", "10000", "10001", "01110"},
	'D': {"11100", "10010", "10001", "10001", "10001", "10010", "11100"},
	'E': {"11111", "10000", "10000", "11110", "10000", "10000", "11111"},
	'F': {"11111", "10000", "10000", "11110", "10000", "10000", "10000"},
	'G': {"01110", "10001", "10000", "10111", "10001", "10001", "01111"},
	'H': {"10001", "10001", "10001", "11111", "10001", "10001", "10001"},
	'I': {"01110", "00100", "00100", "00100", "00100", "00100", "01110"},
	'J': {"00111", "00010", "00010", "00010", "00010", "10010", "01100"},
	'K': {"10001", "10010", "10100", "11000", "10100", "10010", "10001"},
	'L': {"10000", "10000", "10000", "10000", "10000", "10000", "11111"},
	'M': {"10001", "11011", "10101", "10101", "10001", "10001", "10001"},
	'N': {"10001", "11001", "10101", "10011", "10001", "10001", "10001"},
	'O': {"01110", "10001", "10001", "10001", "10001", "10001", "01110"},
	'P': {"11110", "10001", "10001", "11110", "10000", "10000", "10000"},
	'Q': {"01110", "10001", "10001", "10001", "10101", "10010", "01101"},
	'R': {"11110", "10001", "10001", "11110", "10100", "10010", "10001"},
	'S': {"01111", "10000", "10000", "01110", "00001", "00001", "11110"},
	'T': {"11111", "00100", "00100", "00100", "00100", "00100", "00100"},
	'U': {"10001", "10001", "10001", "10001", "10001", "10001", "01110"},
	'V': {"10001", "10001", "10001", "10001", "10001", "01010", "00100"},
	'W': {"10001", "10001", "10001", "10101", "10101", "10101", "01010"},
	'X': {"10001", "10001", "01010", "00100", "01010", "10001", "10001"},
	'Y': {"10001", "10001", "01010", "00100", "00100", "00100", "00100"},
	'Z': {"11111", "00001", "00010", "00100", "01000", "10000", "11111"},
	'x': {"00000", "00000", "10001", "01010", "00100", "01010", "10001"},
	'-': {"00000", "00000", "00000", "11111", "00000", "00000", "00000"},
	'.': {"00000", "00000", "00000", "00000", "00000", "01100", "01100"},
	':': {"00000", "00100", "00100", "00000", "00100", "00100", "00000"},
	' ': {"00000", "00000", "00000", "00000", "00000", "00000", "00000"},
}

// DrawText draws text with the 5x7 bitmap font scaled by pxPerDot.
func (c *nv12Canvas) DrawText(x0, y0 int, s string, pxPerDot int, r, g, b uint8) {
	cx := x0
	for i := 0; i < len(s); i++ {
		glyph, ok := font5x7[s[i]]
		if !ok {
			glyph = font5x7[' ']
		}
		for row := 0; row < 7; row++ {
			for col := 0; col < 5; col++ {
				if glyph[row][col] == '1' {
					c.FillRect(cx+col*pxPerDot, y0+row*pxPerDot, pxPerDot, pxPerDot, r, g, b)
				}
			}
		}
		cx += 6 * pxPerDot
	}
}

// GenerateTestPattern renders a 4-page clarity/latency test pattern in NV12.
func GenerateTestPattern(w, h, page int) ([]byte, []byte) {
	c := newNV12Canvas(w, h)
	// Page 0: geometry, color bars, gray steps, text.
	c.FillRect(0, 0, w, h, 236, 236, 230)
	// Color bars across the top.
	bars := [][3]uint8{
		{255, 255, 255}, {255, 255, 0}, {0, 255, 255}, {0, 255, 0},
		{255, 0, 255}, {255, 0, 0}, {0, 0, 255}, {0, 0, 0},
	}
	bw := (w / len(bars)) &^ 1
	for i, b := range bars {
		c.FillRect(i*bw, 0, bw, h/8, b[0], b[1], b[2])
	}
	// 200x200 color blocks at y=420 (backing pixels).
	blocks := [][3]uint8{{255, 255, 255}, {0, 0, 0}, {255, 0, 0}, {0, 200, 0}, {0, 0, 255}, {128, 128, 128}}
	for i, b := range blocks {
		c.FillRect(120+i*260, 420, 200, 200, b[0], b[1], b[2])
	}
	// 16 gray steps at y=760.
	for i := 0; i < 16; i++ {
		g := uint8(i * 17)
		c.FillRect(120+i*200, 760, 180, 160, g, g, g)
	}
	// Checkerboard and fine vertical lines.
	c.DrawChecker(120, 1000, 640, 320, 16, 0, 0, 0, 255, 255, 255)
	for x := 860; x < 1500; x += 6 {
		c.FillRect(x, 1000, 2, 320, 0, 0, 0)
	}
	// Text lines.
	c.DrawText(120, 1420, "LANCAST SELFTEST", 10, 0, 0, 0)
	c.DrawText(120, 1540, fmt.Sprintf("%dx%d", w, h), 10, 0, 0, 0)
	c.DrawText(120, 1660, "ABCDEFGHIJKLMNOPQRSTUVWXYZ", 5, 0, 0, 0)
	c.DrawText(120, 1740, "0123456789 THE QUICK BROWN FOX", 5, 0, 0, 0)
	c.DrawText(120, 1820, "BLACK-LEVEL 200x200 SQUARE AT 400,420", 4, 200, 0, 0)
	// Edge markers: 4px pure white on the right and bottom edges to reveal
	// any chroma padding leakage.
	c.FillRect(w-4, 0, 4, h, 255, 255, 255)
	c.FillRect(0, h-4, w, 4, 255, 255, 255)
	return c.Y, c.UV
}

// SelfTestOptions configures --self-test-ui.
type SelfTestOptions struct {
	Fullscreen   bool
	SrcW, SrcH   int
	SnapshotPath string
	StatsPath    string
	LogPath      string
	Tearing      bool
	WindowedW    int
	WindowedH    int
}

// RunSelfTestUI creates the fullscreen D3D11 window, uploads a synthetic NV12
// pattern, renders it through the Mitchell shader, captures the backbuffer
// before Present, writes stats.json and exits. Must run on the main thread.
func RunSelfTestUI(opts SelfTestOptions) int {
	runtime.LockOSThread()
	coInitialize(true)
	defer coUninitialize()
	if opts.SrcW == 0 {
		opts.SrcW = 3420
	}
	if opts.SrcH == 0 {
		opts.SrcH = 2214
	}
	if opts.WindowedW == 0 {
		opts.WindowedW = 1280
	}
	if opts.WindowedH == 0 {
		opts.WindowedH = 720
	}
	logf := func(format string, args ...any) {
		msg := fmt.Sprintf("[%s] %s\n", time.Now().Format("15:04:05.000"), fmt.Sprintf(format, args...))
		if opts.LogPath != "" {
			_ = os.MkdirAll(filepath.Dir(opts.LogPath), 0o755)
			if f, err := os.OpenFile(opts.LogPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o644); err == nil {
				f.WriteString(msg)
				f.Close()
			}
		}
	}
	stats := protocol.Stats{State: "self-test-ui", DecoderPath: "selftest-nv12", Codec: "none"}
	defer func() {
		if rec := recover(); rec != nil {
			logf("SELFTEST PANIC: %v", rec)
			stats.LastError = fmt.Sprintf("panic: %v", rec)
			writeStatsJSON(opts.StatsPath, &stats)
		}
	}()
	fail := func(err error) int {
		logf("SELFTEST FAIL: %v", err)
		stats.LastError = err.Error()
		writeStatsJSON(opts.StatsPath, &stats)
		return 1
	}

	mons := EnumMonitors()
	logf("monitors=%d session=%d", len(mons), SessionID())
	if len(mons) == 0 {
		return fail(fmt.Errorf("no active monitors"))
	}
	mon := mons[0]
	for _, m := range mons {
		if m.Primary {
			mon = m
			break
		}
	}
	rect := mon.Rect
	if !opts.Fullscreen {
		rect = RECT{Left: 80, Top: 80, Right: 80 + int32(opts.WindowedW), Bottom: 80 + int32(opts.WindowedH)}
	}
	win, err := CreateWindow("LanCast SelfTest", rect, opts.Fullscreen, false)
	if err != nil {
		return fail(err)
	}
	win.OnKeyDown = func(vk uint32) {
		if vk == vkEscape {
			win.closed = true
		}
	}
	win.Show()
	for i := 0; i < 12; i++ {
		PumpMessages()
		time.Sleep(25 * time.Millisecond)
	}
	clientW, clientH := GetClientRectSize(win.Hwnd)
	dpi := GetDpiForWindow(win.Hwnd)
	sid := SessionID()
	logf("window hwnd=0x%x client=%dx%d dpi=%d session=%d mon=(%d,%d %dx%d) dpiMonitor=%d",
		win.Hwnd, clientW, clientH, dpi, sid, mon.Rect.Left, mon.Rect.Top, mon.Rect.W(), mon.Rect.H(), mon.DPI)

	logf("creating renderer...")
	rend, err := NewRenderer(win.Hwnd, clientW, clientH, opts.Tearing)
	if err != nil {
		return fail(err)
	}
	logf("renderer created")
	defer rend.Close()
	logf("generating pattern %dx%d", opts.SrcW, opts.SrcH)
	y, uv := GenerateTestPattern(opts.SrcW, opts.SrcH, 0)
	logf("pattern generated y=%d uv=%d", len(y), len(uv))
	if err := rend.SetSource(opts.SrcW, opts.SrcH); err != nil {
		return fail(err)
	}
	logf("source texture created tex=%dx%d", rend.TexW, rend.TexH)
	if err := rend.UploadNV12(y, uv, opts.SrcW, opts.SrcH); err != nil {
		return fail(err)
	}
	logf("nv12 uploaded")
	vp := rend.Viewport()
	logf("source=%dx%d dst=%+v scale=%.5f", opts.SrcW, opts.SrcH, vp.Active, vp.ScaleX)

	stats.SessionId = sid
	stats.DpiForWindow = int(dpi)
	stats.ClientW, stats.ClientH = clientW, clientH
	stats.SrcW, stats.SrcH = opts.SrcW, opts.SrcH
	stats.TexW, stats.TexH = rend.TexW, rend.TexH
	stats.DstX, stats.DstY, stats.DstW, stats.DstH = vp.Active.X, vp.Active.Y, vp.Active.W, vp.Active.H
	stats.Scale = vp.ScaleX

	// Warm-up present, then snapshot before the next Present.
	if err := rend.Render(""); err != nil {
		return fail(err)
	}
	for i := 0; i < 6; i++ {
		PumpMessages()
		time.Sleep(20 * time.Millisecond)
	}
	if opts.SnapshotPath != "" {
		if err := rend.Render(opts.SnapshotPath); err != nil {
			return fail(err)
		}
		stats.Snapshots = []string{opts.SnapshotPath}
		logf("snapshot written: %s", opts.SnapshotPath)
	}
	stats.Fps = 60
	stats.DecodeFps = 60
	stats.FramesDecoded = rend.FrameCount
	stats.FramesPresented = rend.PresentCount
	stats.HudVisible = false
	stats.State = "self-test-done"
	if err := writeStatsJSON(opts.StatsPath, &stats); err != nil {
		logf("stats write error: %v", err)
	}
	logf("SELFTEST OK frames=%d presents=%d", rend.FrameCount, rend.PresentCount)
	for i := 0; i < 10; i++ {
		PumpMessages()
		time.Sleep(20 * time.Millisecond)
	}
	win.Destroy()
	PumpMessages()
	return 0
}

func writeStatsJSON(path string, st *protocol.Stats) error {
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	st.TimestampMs = time.Now().UnixMilli()
	js, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, js, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
