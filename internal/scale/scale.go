// Package scale contains pure geometry and color helpers shared by tests and
// the receiver renderers: Aspect-Fit / Aspect-Fill viewports, letterbox
// rectangles, NV12 chroma clamp bounds and BT.709 limited->full conversion
// constants.
package scale

import "math"

// Rect is an integer pixel rectangle.
type Rect struct {
	X, Y, W, H int
}

// Viewport describes how a source frame maps into a destination surface.
type Viewport struct {
	Dst      Rect    // full destination (backbuffer) rectangle
	Active   Rect    // scaled video rectangle (Aspect-Fit) or cropped full dst (Aspect-Fill)
	ScaleX   float64 // active.W / srcW
	ScaleY   float64 // active.H / srcH
	LetterboxLeft, LetterboxRight, LetterboxTop, LetterboxBottom int
	Fill     bool // true when Aspect-Fill cropped instead of letterboxed
}

// AspectFit computes the centered, aspect-preserving rectangle inside dst.
// scale = min(dstW/srcW, dstH/srcH); vw = round(srcW*scale), vh = round(srcH*scale);
// vx = (dstW-vw)/2, vy = (dstH-vh)/2. Never stretches and never crops.
func AspectFit(srcW, srcH, dstW, dstH int) Viewport {
	vp := Viewport{Dst: Rect{0, 0, dstW, dstH}}
	if srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 {
		return vp
	}
	s := math.Min(float64(dstW)/float64(srcW), float64(dstH)/float64(srcH))
	vw := int(math.Round(float64(srcW) * s))
	vh := int(math.Round(float64(srcH) * s))
	if vw > dstW {
		vw = dstW
	}
	if vh > dstH {
		vh = dstH
	}
	if vw < 1 {
		vw = 1
	}
	if vh < 1 {
		vh = 1
	}
	vx := (dstW - vw) / 2
	vy := (dstH - vh) / 2
	vp.Active = Rect{vx, vy, vw, vh}
	vp.ScaleX = float64(vw) / float64(srcW)
	vp.ScaleY = float64(vh) / float64(srcH)
	vp.LetterboxLeft = vx
	vp.LetterboxRight = dstW - vx - vw
	vp.LetterboxTop = vy
	vp.LetterboxBottom = dstH - vy - vh
	return vp
}

// AspectFill computes a centered cover rectangle: the source is scaled so it
// fills dst completely and the overflow is cropped equally on both sides.
// It is an explicit opt-in only; the default for desktop streaming is AspectFit.
func AspectFill(srcW, srcH, dstW, dstH int) Viewport {
	vp := Viewport{Dst: Rect{0, 0, dstW, dstH}, Fill: true}
	if srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 {
		return vp
	}
	s := math.Max(float64(dstW)/float64(srcW), float64(dstH)/float64(srcH))
	vw := int(math.Round(float64(srcW) * s))
	vh := int(math.Round(float64(srcH) * s))
	vp.Active = Rect{(dstW - vw) / 2, (dstH - vh) / 2, vw, vh}
	vp.ScaleX = float64(vw) / float64(srcW)
	vp.ScaleY = float64(vh) / float64(srcH)
	return vp
}

// AspectError returns the relative aspect-ratio distortion of the active
// rectangle: |(aw/ah)/(sw/sh) - 1|. Must stay < 0.005 (0.5%).
func (v Viewport) AspectError(srcW, srcH int) float64 {
	if srcW <= 0 || srcH <= 0 || v.Active.W <= 0 || v.Active.H <= 0 {
		return 1
	}
	got := float64(v.Active.W) / float64(v.Active.H)
	want := float64(srcW) / float64(srcH)
	return math.Abs(got/want - 1)
}

// ChromaClamp returns the maximum valid UV coordinates for sampling an NV12
// UV plane that may contain decoder padding beyond the visible srcW x srcH.
// texW/texH are the full texture dimensions (even). The returned values are
// in normalized [0,1] texture coordinates (texel centers).
func ChromaClamp(srcW, srcH, texW, texH int) (maxU, maxV float64) {
	cw := texW / 2
	ch := texH / 2
	sw := srcW / 2
	sh := srcH / 2
	if cw <= 0 || ch <= 0 {
		return 0, 0
	}
	if sw > cw {
		sw = cw
	}
	if sh > ch {
		sh = ch
	}
	if sw < 1 {
		sw = 1
	}
	if sh < 1 {
		sh = 1
	}
	return (float64(sw) - 0.5) / float64(cw), (float64(sh) - 0.5) / float64(ch)
}

// LumaClamp returns the maximum valid U/V coordinates for the R8 luma plane
// when the texture is padded beyond srcW x srcH.
func LumaClamp(srcW, srcH, texW, texH int) (maxU, maxV float64) {
	sw, sh := srcW, srcH
	if sw > texW {
		sw = texW
	}
	if sh > texH {
		sh = texH
	}
	if sw < 1 {
		sw = 1
	}
	if sh < 1 {
		sh = 1
	}
	return (float64(sw) - 0.5) / float64(texW), (float64(sh) - 0.5) / float64(texH)
}

// BT.709 limited-range (TV, 8-bit) YUV -> full-range R'G'B' coefficients,
// identical to the HLSL/Metal shaders and to research 04 §5:
//
//	Yn = (y - 16/255) * 255/219
//	U  = (u - 128/255) * 255/224
//	V  = (v - 128/255) * 255/224
//	R  = Yn + 1.57480 * V
//	G  = Yn - 0.187324 * U - 0.468124 * V
//	B  = Yn + 1.85560 * U
const (
	BT709Kr = 0.2126
	BT709Kb = 0.0722
	BT709Kg = 1 - BT709Kr - BT709Kb // 0.7152
	// Derived coefficients used by the shaders.
	BT709RV = 2 * (1 - BT709Kr)                  // 1.5748
	BT709GU = -2 * BT709Kb * (1 - BT709Kb) / BT709Kg // -0.187324
	BT709GV = -2 * BT709Kr * (1 - BT709Kr) / BT709Kg // -0.468124
	BT709BU = 2 * (1 - BT709Kb)                  // 1.8556
)

// YUVToRGB converts one limited-range BT.709 YUV sample (8-bit values) into
// full-range RGB in [0,1]. Used by unit tests and CPU-side reference checks.
func YUVToRGB(y, u, v uint8) (r, g, b float64) {
	yn := (float64(y)/255.0 - 16.0/255.0) * (255.0 / 219.0)
	un := (float64(u)/255.0 - 128.0/255.0) * (255.0 / 224.0)
	vn := (float64(v)/255.0 - 128.0/255.0) * (255.0 / 224.0)
	r = clamp01(yn + 1.57480*vn)
	g = clamp01(yn - 0.187324*un - 0.468124*vn)
	b = clamp01(yn + 1.85560*un)
	return
}

func clamp01(x float64) float64 {
	if x < 0 {
		return 0
	}
	if x > 1 {
		return 1
	}
	return x
}
