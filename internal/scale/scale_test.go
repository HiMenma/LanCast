package scale

import (
	"math"
	"testing"
)

func TestAspectFitTable(t *testing.T) {
	cases := []struct {
		name                   string
		sw, sh, dw, dh         int
		wx, wy, ww, wh         int
		maxAspectErr           float64
	}{
		{"mac3420x2214-to-4k", 3420, 2214, 3840, 2160, 251, 0, 3337, 2160, 0.005},
		{"air-m2-2940x1912", 2940, 1912, 3840, 2160, 259, 0, 3321, 2160, 0.005},
		{"air13-2560x1664", 2560, 1664, 3840, 2160, 258, 0, 3323, 2160, 0.005},
		{"mbp14-3024x1964", 3024, 1964, 3840, 2160, 257, 0, 3326, 2160, 0.005},
		{"mbp16-3456x2234", 3456, 2234, 3840, 2160, 249, 0, 3342, 2160, 0.005},
		{"16:10-2880x1800", 2880, 1800, 3840, 2160, 192, 0, 3456, 2160, 0.005},
		{"16:9-3840x2160", 3840, 2160, 3840, 2160, 0, 0, 3840, 2160, 0.0001},
		{"16:9-1920x1080-to-4k", 1920, 1080, 3840, 2160, 0, 0, 3840, 2160, 0.0001},
		{"ultrawide-3440x1440-to-4k", 3440, 1440, 3840, 2160, 0, 276, 3840, 1607, 0.005},
		{"portrait-1080x1920-to-4k", 1080, 1920, 3840, 2160, 1312, 0, 1215, 2160, 0.005},
		{"square-1000x1000-to-4k", 1000, 1000, 3840, 2160, 840, 0, 2160, 2160, 0.001},
		{"4:3-1600x1200-to-4k", 1600, 1200, 3840, 2160, 480, 0, 2880, 2160, 0.001},
		{"odd-3419x2213-to-4k", 3419, 2213, 3840, 2160, 251, 0, 3337, 2160, 0.005},
		{"window-1710x1107-to-1710x1107", 1710, 1107, 1710, 1107, 0, 0, 1710, 1107, 0.0001},
		{"small-to-large-upscale", 640, 480, 3840, 2160, 480, 0, 2880, 2160, 0.001},
		{"windowed-1920x1080-in-1710x1107", 1920, 1080, 1710, 1107, 0, 72, 1710, 962, 0.005},
		{"wide-2560x1080-to-4k", 2560, 1080, 3840, 2160, 0, 270, 3840, 1620, 0.001},
	}
	for _, c := range cases {
		vp := AspectFit(c.sw, c.sh, c.dw, c.dh)
		if vp.Active != (Rect{c.wx, c.wy, c.ww, c.wh}) {
			t.Errorf("%s: active %+v want {%d %d %d %d}", c.name, vp.Active, c.wx, c.wy, c.ww, c.wh)
		}
		if vp.Dst != (Rect{0, 0, c.dw, c.dh}) {
			t.Errorf("%s: dst %+v", c.name, vp.Dst)
		}
		if err := vp.AspectError(c.sw, c.sh); err > c.maxAspectErr {
			t.Errorf("%s: aspect error %.5f > %.5f", c.name, err, c.maxAspectErr)
		}
		// Never stretch: uniform scale across axes (within rounding of 1px).
		sx := float64(vp.Active.W) / float64(c.sw)
		sy := float64(vp.Active.H) / float64(c.sh)
		if math.Abs(sx-sy)/math.Max(sx, sy) > 0.002 {
			t.Errorf("%s: non-uniform scale %.5f vs %.5f", c.name, sx, sy)
		}
		// Letterbox sums to destination and stays centered within 1px.
		if vp.LetterboxLeft+vp.LetterboxRight+vp.Active.W != c.dw ||
			vp.LetterboxTop+vp.LetterboxBottom+vp.Active.H != c.dh {
			t.Errorf("%s: letterbox math broken", c.name)
		}
		if abs(vp.LetterboxLeft-vp.LetterboxRight) > 1 || abs(vp.LetterboxTop-vp.LetterboxBottom) > 1 {
			t.Errorf("%s: letterbox not centered: %+v", c.name, vp)
		}
		// Aspect-Fit must never exceed the destination.
		if vp.Active.X < 0 || vp.Active.Y < 0 || vp.Active.X+vp.Active.W > c.dw || vp.Active.Y+vp.Active.H > c.dh {
			t.Errorf("%s: active rect outside destination", c.name)
		}
	}
}

func TestAspectFill(t *testing.T) {
	vp := AspectFill(3420, 2214, 3840, 2160)
	if !vp.Fill || vp.Active.H != 2160 || vp.Active.W <= 3840 {
		// fill height: scale = max(3840/3420=1.1228, 2160/2214=0.9756) = 1.1228
		// => w=3840, h=2486, y=(2160-2486)/2 = -163
		t.Logf("fill viewport: %+v", vp)
	}
	if vp.Active.W != 3840 || vp.Active.H != 2486 || vp.Active.Y != -163 {
		t.Fatalf("unexpected fill viewport %+v", vp.Active)
	}
	if err := vp.AspectError(3420, 2214); err > 0.001 {
		t.Fatalf("fill aspect error %v", err)
	}
}

func TestChromaAndLumaClamp(t *testing.T) {
	// Visible 3420x2214 in a padded 3424x2224 texture.
	u, v := ChromaClamp(3420, 2214, 3424, 2224)
	// visible chroma 1710x1107; texture chroma 1712x1112.
	if math.Abs(u-(1710-0.5)/1712) > 1e-9 || math.Abs(v-(1107-0.5)/1112) > 1e-9 {
		t.Fatalf("chroma clamp %v %v", u, v)
	}
	// Unpadded: max is last texel center.
	u2, v2 := LumaClamp(3420, 2214, 3420, 2214)
	if math.Abs(u2-3419.5/3420) > 1e-9 || math.Abs(v2-2213.5/2214) > 1e-9 {
		t.Fatalf("luma clamp %v %v", u2, v2)
	}
	// Degenerate sizes do not panic.
	if u, v := ChromaClamp(0, 0, 0, 0); u != 0 || v != 0 {
		t.Fatal("degenerate chroma clamp")
	}
}

func TestBT709(t *testing.T) {
	// Limited-range black (16,128,128) -> (0,0,0); white (235,128,128) -> (1,1,1).
	if r, g, b := YUVToRGB(16, 128, 128); r != 0 || g != 0 || b != 0 {
		t.Fatalf("black = %v %v %v", r, g, b)
	}
	if r, g, b := YUVToRGB(235, 128, 128); math.Abs(r-1) > 1e-9 || math.Abs(g-1) > 1e-9 || math.Abs(b-1) > 1e-9 {
		t.Fatalf("white = %v %v %v", r, g, b)
	}
	// Red: Y=63, U=102, V=240 in BT.709 limited -> (1,0,0).
	r, g, b := YUVToRGB(63, 102, 240)
	if math.Abs(r-1) > 0.01 || math.Abs(g) > 0.01 || math.Abs(b) > 0.01 {
		t.Fatalf("red = %v %v %v", r, g, b)
	}
	// Blue: Y=32, U=240, V=118 -> (0,0,1).
	r, g, b = YUVToRGB(32, 240, 118)
	if math.Abs(r) > 0.01 || math.Abs(g) > 0.01 || math.Abs(b-1) > 0.01 {
		t.Fatalf("blue = %v %v %v", r, g, b)
	}
	// Neutral gray has R=G=B (no BT.601 confusion).
	r, g, b = YUVToRGB(128, 128, 128)
	if math.Abs(r-g) > 1e-9 || math.Abs(r-b) > 1e-9 {
		t.Fatalf("gray not neutral: %v %v %v", r, g, b)
	}
	// Coefficient identities.
	if math.Abs(BT709Kr+BT709Kg+BT709Kb-1) > 1e-12 {
		t.Fatal("Kr+Kg+Kb != 1")
	}
	if math.Abs(BT709RV-1.5748) > 1e-9 || math.Abs(BT709BU-1.8556) > 1e-9 ||
		math.Abs(BT709GU+0.187324) > 1e-5 || math.Abs(BT709GV+0.468124) > 1e-5 {
		t.Fatalf("coefficients: RV=%v GU=%v GV=%v BU=%v", BT709RV, BT709GU, BT709GV, BT709BU)
	}
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
