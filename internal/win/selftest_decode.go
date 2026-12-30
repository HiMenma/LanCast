//go:build windows

package win

import (
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"time"

	"lancast/internal/decoderapi"
	"lancast/internal/protocol"
)

// SplitAnnexB splits an Annex B byte stream into access units.
func SplitAnnexB(data []byte, hevc bool) [][]byte {
	type nal struct{ sc, off, end int }
	var nals []nal
	n := len(data)
	p := 0
	var starts, scs []int
	for p+3 < n {
		if data[p] == 0 && data[p+1] == 0 && data[p+2] == 1 {
			starts = append(starts, p+3)
			scs = append(scs, p)
			p += 3
		} else if data[p] == 0 && data[p+1] == 0 && data[p+2] == 0 && data[p+3] == 1 {
			starts = append(starts, p+4)
			scs = append(scs, p)
			p += 4
		} else {
			p++
		}
	}
	for k := range starts {
		end := n
		if k+1 < len(starts) {
			end = scs[k+1]
		}
		nals = append(nals, nal{scs[k], starts[k], end})
	}
	vclFirst := func(b []byte) (bool, bool) {
		if hevc {
			if len(b) < 3 {
				return false, false
			}
			t := (b[0] >> 1) & 0x3f
			return t <= 31, (b[2] & 0x80) != 0
		}
		if len(b) < 2 {
			return false, false
		}
		t := b[0] & 0x1f
		return t == 1 || t == 5, (b[1] & 0x80) != 0
	}
	var out [][]byte
	var cur, prefix []byte
	hasVCL := false
	for _, nl := range nals {
		b := data[nl.off:nl.end]
		raw := data[nl.sc:nl.end]
		vcl, first := vclFirst(b)
		if vcl && first && hasVCL {
			out = append(out, append([]byte(nil), cur...))
			cur = append([]byte(nil), prefix...)
			prefix = nil
			hasVCL = false
		}
		if !vcl {
			if !hasVCL {
				prefix = append(prefix, raw...)
			} else {
				cur = append(cur, raw...)
			}
			continue
		}
		if len(prefix) > 0 && !hasVCL {
			cur = append(cur, prefix...)
			prefix = nil
		}
		cur = append(cur, raw...)
		hasVCL = true
	}
	if hasVCL {
		out = append(out, cur)
	}
	return out
}

// DecodeSelfTestOptions configures --self-test-decode.
type DecodeSelfTestOptions struct {
	File         string
	Codec        string
	Decoder      string
	FFmpegPath   string
	SrcW, SrcH   int
	SnapshotPath string
	StatsPath    string
	LogPath      string
}

func percentile(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	i := int(float64(len(sorted)-1) * p)
	return sorted[i]
}

// RunSelfTestDecode benchmarks a decoder backend against a recorded Annex B
// stream, renders the decoded frames and writes a snapshot + stats.
func RunSelfTestDecode(opts DecodeSelfTestOptions) int {
	runtime.LockOSThread()
	coInitialize(true)
	defer coUninitialize()
	if opts.SrcW == 0 {
		opts.SrcW = 3420
	}
	if opts.SrcH == 0 {
		opts.SrcH = 2214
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
	stats := protocol.Stats{State: "self-test-decode", Codec: opts.Codec}
	fail := func(err error) int {
		logf("DECODE SELFTEST FAIL: %v", err)
		stats.LastError = err.Error()
		writeStatsJSON(opts.StatsPath, &stats)
		return 1
	}
	defer func() {
		if rec := recover(); rec != nil {
			logf("DECODE SELFTEST PANIC: %v", rec)
			stats.LastError = fmt.Sprintf("panic: %v", rec)
			writeStatsJSON(opts.StatsPath, &stats)
		}
	}()

	raw, err := os.ReadFile(opts.File)
	if err != nil {
		return fail(err)
	}
	frames := SplitAnnexB(raw, opts.Codec == "hevc")
	if len(frames) < 2 {
		return fail(fmt.Errorf("too few frames in %s", opts.File))
	}
	logf("stream %s: %d access units, codec=%s decoder=%s", opts.File, len(frames), opts.Codec, opts.Decoder)

	rect := RECT{Left: 80, Top: 80, Right: 80 + 1280, Bottom: 80 + 720}
	win, err := CreateWindow("LanCast Decode SelfTest", rect, false, false)
	if err != nil {
		return fail(err)
	}
	win.Show()
	for i := 0; i < 8; i++ {
		PumpMessages()
		time.Sleep(20 * time.Millisecond)
	}
	cw, ch := GetClientRectSize(win.Hwnd)
	rend, err := NewRenderer(win.Hwnd, cw, ch, false)
	if err != nil {
		return fail(err)
	}
	defer rend.Close()

	var dec decoderapi.Decoder
	var mf *MFDecoder
	var ff *FFmpegDecoder
	switch opts.Decoder {
	case "ffmpeg":
		ff, err = NewFFmpegDecoder(rend, opts.FFmpegPath, opts.Codec, opts.SrcW, opts.SrcH)
		if err != nil {
			return fail(err)
		}
		dec = ff
	default:
		mf, err = NewMFDecoder(rend, opts.Codec, opts.SrcW, opts.SrcH)
		if err != nil {
			return fail(err)
		}
		dec = mf
	}
	defer dec.Close()

	renderFrame := func(f *decoderapi.DecodedFrame, snap string) error {
		if f != nil && f.IsGPU && f.SRVY != 0 {
			return rend.RenderExternal(f.SRVY, f.SRVUV, f.Width, f.Height, f.TexW, f.TexH, snap)
		}
		return rend.Render(snap)
	}

	// Phase 1: burst throughput (frames as fast as possible).
	var decodeMs []float64
	burstOut := 0
	var lastFrame *decoderapi.DecodedFrame
	t0 := time.Now()
	for i := 0; i < 180; i++ {
		fr := frames[i%len(frames)]
		st := time.Now()
		out, err := dec.Decode(fr, i%len(frames) == 0, uint32(i+1), uint64(i)*16667)
		dt := time.Since(st).Seconds() * 1000
		decodeMs = append(decodeMs, dt)
		if err != nil {
			return fail(fmt.Errorf("burst frame %d: %w", i, err))
		}
		burstOut += len(out)
		if len(out) > 0 {
			if lastFrame != nil && lastFrame.Release != nil {
				lastFrame.Release()
			}
			lastFrame = out[len(out)-1]
		}
	}
	burstDur := time.Since(t0).Seconds()
	logf("burst: 180 in -> %d out in %.3fs (%.1f fps)", burstOut, burstDur, float64(burstOut)/burstDur)

	// Phase 2: paced 60 fps for 300 frames (5 s), render each produced frame.
	var pacedLat []float64
	pacedOut := 0
	pacedStart := time.Now()
	next := pacedStart
	for i := 0; i < 300; i++ {
		if d := time.Until(next); d > 0 {
			time.Sleep(d)
		}
		next = next.Add(time.Second / 60)
		fr := frames[i%len(frames)]
		out, err := dec.Decode(fr, i%len(frames) == 0, uint32(1000+i), uint64(i)*16667)
		if err != nil {
			return fail(fmt.Errorf("paced frame %d: %w", i, err))
		}
		now := time.Now()
		if len(out) > 0 {
			pacedOut += len(out)
			pacedLat = append(pacedLat, float64(now.Sub(next).Microseconds())/1000+16.67)
			if lastFrame != nil && lastFrame.Release != nil {
				lastFrame.Release()
			}
			lastFrame = out[len(out)-1]
			_ = renderFrame(lastFrame, "")
		}
		PumpMessages()
	}
	pacedDur := time.Since(pacedStart).Seconds()
	logf("paced: 300 in -> %d out in %.3fs (%.1f fps)", pacedOut, pacedDur, float64(pacedOut)/pacedDur)

	if lastFrame != nil && opts.SnapshotPath != "" {
		if err := renderFrame(lastFrame, opts.SnapshotPath); err != nil {
			logf("snapshot error: %v", err)
		} else {
			stats.Snapshots = []string{opts.SnapshotPath}
		}
	}
	if lastFrame != nil && lastFrame.Release != nil {
		lastFrame.Release()
	}

	sort.Float64s(decodeMs)
	avg := 0.0
	for _, v := range decodeMs {
		avg += v
	}
	if len(decodeMs) > 0 {
		avg /= float64(len(decodeMs))
	}
	path := opts.Decoder
	if mf != nil {
		path = mf.Path()
	}
	if ff != nil {
		path = ff.Path()
	}
	stats.DecoderPath = path
	stats.SrcW, stats.SrcH = opts.SrcW, opts.SrcH
	stats.DecodeFps = float64(pacedOut) / pacedDur
	stats.Fps = float64(pacedOut) / pacedDur
	stats.DecodeMsAvg = avg
	stats.DecodeMsP95 = percentile(decodeMs, 0.95)
	stats.FramesDecoded = uint64(burstOut + pacedOut)
	stats.FramesPresented = rend.PresentCount
	stats.ClientW, stats.ClientH = cw, ch
	stats.State = "self-test-decode-done"
	stats.TimestampMs = time.Now().UnixMilli()
	_ = writeStatsJSON(opts.StatsPath, &stats)
	logf("DECODE SELFTEST OK path=%s burstOut=%d pacedOut=%d pacedFps=%.1f decodeMsAvg=%.2f p95=%.2f",
		path, burstOut, pacedOut, stats.DecodeFps, avg, stats.DecodeMsP95)
	for i := 0; i < 6; i++ {
		PumpMessages()
		time.Sleep(20 * time.Millisecond)
	}
	win.Destroy()
	PumpMessages()
	return 0
}

// keep binary import used (for future stats helpers)
var _ = binary.LittleEndian
