//go:build windows

package win

import (
	"fmt"
	"io"
	"os/exec"
	"sync"
	"syscall"

	"lancast/internal/decoderapi"
)

// FFmpegDecoder pipes Annex B frames through an ffmpeg.exe child process using
// the D3D11VA hardware decoder and NV12 rawvideo output. It is the HEVC
// fallback backend on machines without an HEVC Media Foundation MFT. Because
// the raw HEVC pipe demuxer has frame lookahead and the GPU->CPU copy is heavy,
// this backend has much higher latency than MF (see docs/BENCHMARK.md) and is
// never chosen by auto when MF can decode the negotiated codec.
type FFmpegDecoder struct {
	rend      *Renderer
	cmd       *exec.Cmd
	stdin     io.WriteCloser
	w, h      int
	frameSize int

	mu       sync.Mutex
	cond     *sync.Cond
	latest   []byte
	hasFrame bool
	closed   bool
	stderr   []byte
	path     string
}

// NewFFmpegDecoder starts ffmpeg.exe for the given codec.
func NewFFmpegDecoder(rend *Renderer, ffmpegPath, codec string, w, h int) (*FFmpegDecoder, error) {
	if ffmpegPath == "" {
		ffmpegPath = "ffmpeg"
	}
	args := []string{
		"-hide_banner", "-loglevel", "error",
		"-threads", "1", "-probesize", "32", "-analyzeduration", "0",
		"-hwaccel", "d3d11va", "-hwaccel_output_format", "nv12",
		"-f", codec, "-i", "pipe:0",
		"-an", "-sn", "-dn", "-f", "rawvideo", "pipe:1",
	}
	cmd := exec.Command(ffmpegPath, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x08000000}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("ffmpeg start: %w", err)
	}
	d := &FFmpegDecoder{rend: rend, cmd: cmd, stdin: stdin, w: w, h: h, frameSize: w * h * 3 / 2, path: "ffmpeg-" + codec + "-d3d11va"}
	d.cond = sync.NewCond(&d.mu)
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := stderr.Read(buf)
			if n > 0 {
				d.mu.Lock()
				if len(d.stderr) < 8192 {
					d.stderr = append(d.stderr, buf[:n]...)
				}
				d.mu.Unlock()
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		for {
			buf := make([]byte, d.frameSize)
			if _, err := io.ReadFull(stdout, buf); err != nil {
				d.mu.Lock()
				d.closed = true
				d.cond.Broadcast()
				d.mu.Unlock()
				return
			}
			d.mu.Lock()
			d.latest = buf
			d.hasFrame = true
			d.cond.Broadcast()
			d.mu.Unlock()
		}
	}()
	return d, nil
}

// Path returns the backend description.
func (d *FFmpegDecoder) Path() string { return d.path }

// Decode writes one Annex B frame and returns the newest decoded frame, if any.
func (d *FFmpegDecoder) Decode(annexB []byte, isIDR bool, frameID uint32, ptsUs uint64) ([]*decoderapi.DecodedFrame, error) {
	if len(annexB) == 0 {
		return nil, nil
	}
	if _, err := d.stdin.Write(annexB); err != nil {
		return nil, fmt.Errorf("ffmpeg stdin: %w", err)
	}
	d.mu.Lock()
	if !d.hasFrame || d.latest == nil {
		d.mu.Unlock()
		return nil, nil
	}
	buf := d.latest
	d.latest = nil
	d.hasFrame = false
	d.mu.Unlock()
	y := buf[:d.w*d.h]
	uv := buf[d.w*d.h:]
	if err := d.rend.UploadNV12(y, uv, d.w, d.h); err != nil {
		return nil, err
	}
	return []*decoderapi.DecodedFrame{{
		Width: d.w, Height: d.h, TexW: d.w, TexH: d.h,
		FrameID: frameID, PtsUs: ptsUs, IsGPU: false,
	}}, nil
}

// FlushAndReset restarts the ffmpeg child process.
func (d *FFmpegDecoder) FlushAndReset() error {
	d.mu.Lock()
	d.hasFrame = false
	d.latest = nil
	d.mu.Unlock()
	return nil
}

// Close terminates the child process.
func (d *FFmpegDecoder) Close() error {
	_ = d.stdin.Close()
	if d.cmd != nil && d.cmd.Process != nil {
		_ = d.cmd.Process.Kill()
		_ = d.cmd.Wait()
	}
	return nil
}
