//go:build windows

package win

import (
	"fmt"
	"syscall"
	"unsafe"
)

// Shader sources. VS draws a single full-screen triangle from SV_VertexID.
// PS performs 4x4 Mitchell-Netravali (B=C=1/3) luma resampling, linear UV
// sampling with left-sited chroma offset and clamping to visible bounds, and
// BT.709 limited-range -> full-range RGB conversion. Output is non-linear
// R'G'B' directly into the non-sRGB B8G8R8A8_UNORM backbuffer.
const vsSource = `
struct VSOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

VSOut VSMain(uint vid : SV_VertexID) {
    VSOut o;
    float2 t = float2((vid << 1) & 2, vid & 2);
    o.pos = float4(t.x * 2.0 - 1.0, 1.0 - t.y * 2.0, 0.0, 1.0);
    o.uv = t;
    return o;
}
`

const psSource = `
cbuffer Params : register(b0) {
    float4 srcSize;   // xy = visible source W,H ; zw = texture W,H
    float4 clampInfo; // x = maxU, y = maxV, z = chromaOffsetX, w = 0
};

Texture2D<float>  YTex  : register(t0);
Texture2D<float2> UVTex : register(t1);
SamplerState      samp  : register(s0);

struct VSOut {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD0;
};

float mitchell(float x) {
    x = abs(x);
    const float B = 1.0 / 3.0;
    const float C = 1.0 / 3.0;
    if (x < 1.0) {
        return ((12.0 - 9.0 * B - 6.0 * C) * x * x * x
              + (-18.0 + 12.0 * B + 6.0 * C) * x * x
              + (6.0 - 2.0 * B)) / 6.0;
    }
    if (x < 2.0) {
        return ((-B - 6.0 * C) * x * x * x
              + (6.0 * B + 30.0 * C) * x * x
              + (-12.0 * B - 48.0 * C) * x
              + (8.0 * B + 24.0 * C)) / 6.0;
    }
    return 0.0;
}

float4 PSMain(VSOut i) : SV_Target {
    float2 srcWH = srcSize.xy;
    float2 texWH = srcSize.zw;
    float2 p = i.uv * srcWH - 0.5;
    float2 base = floor(p);
    float2 f = p - base;

    float wx[4];
    float wy[4];
    [unroll] for (int k = 0; k < 4; k++) {
        wx[k] = mitchell(float(k - 1) - f.x);
        wy[k] = mitchell(float(k - 1) - f.y);
    }

    float y = 0.0;
    [unroll] for (int j = 0; j < 4; j++) {
        float ty = clamp(base.y + float(j - 1), 0.0, srcWH.y - 1.0);
        float v = (ty + 0.5) / texWH.y;
        [unroll] for (int k2 = 0; k2 < 4; k2++) {
            float tx = clamp(base.x + float(k2 - 1), 0.0, srcWH.x - 1.0);
            float u = (tx + 0.5) / texWH.x;
            y += wx[k2] * wy[j] * YTex.SampleLevel(samp, float2(u, v), 0.0);
        }
    }

    float2 uvS = float2(min(i.uv.x + clampInfo.z, clampInfo.x), min(i.uv.y, clampInfo.y));
    float2 uvSample = UVTex.SampleLevel(samp, uvS, 0.0);

    float Yn = (y - 16.0 / 255.0) * (255.0 / 219.0);
    float U  = (uvSample.x - 128.0 / 255.0) * (255.0 / 224.0);
    float V  = (uvSample.y - 128.0 / 255.0) * (255.0 / 224.0);
    float3 rgb = float3(
        Yn + 1.57480 * V,
        Yn - 0.187324 * U - 0.468124 * V,
        Yn + 1.85560 * U);
    return float4(saturate(rgb), 1.0);
}
`

// compileShader compiles HLSL source with D3DCompile and creates a vertex or
// pixel shader on the device. isVertex selects ID3D11Device::CreateVertexShader.
func compileShader(dev uintptr, src, entry, target string, isVertex bool) (uintptr, error) {
	d3dcompile, err := procFromDLL(d3dcompiler, "D3DCompile")
	if err != nil {
		return 0, err
	}
	srcBytes := append([]byte(src), 0)
	entryB, _ := syscall.BytePtrFromString(entry)
	targetB, _ := syscall.BytePtrFromString(target)
	var codeBlob, errBlob uintptr
	hr, _, _ := syscall.SyscallN(d3dcompile,
		uintptr(unsafe.Pointer(&srcBytes[0])), uintptr(len(src)), 0, 0, 0,
		uintptr(unsafe.Pointer(entryB)), uintptr(unsafe.Pointer(targetB)),
		0, 0, uintptr(unsafe.Pointer(&codeBlob)), uintptr(unsafe.Pointer(&errBlob)),
	)
	keepAlive(srcBytes, entryB, targetB)
	if hrFailed(hr) {
		msg := ""
		if errBlob != 0 {
			ptr := comCall(errBlob, 3)  // ID3D10Blob::GetBufferPointer
			size := comCall(errBlob, 4) // GetBufferSize
			if ptr != 0 && size > 0 {
				n := int(size)
				if n > 2048 {
					n = 2048
				}
				b := make([]byte, n)
				readMem(ptr, unsafe.Pointer(&b[0]), n)
				msg = string(b)
			}
			comRelease(errBlob)
		}
		if codeBlob != 0 {
			comRelease(codeBlob)
		}
		return 0, fmt.Errorf("D3DCompile %s/%s failed hr=0x%08x: %s", entry, target, uint32(hr), msg)
	}
	ptr := comCall(codeBlob, 3)
	size := comCall(codeBlob, 4)
	var shader uintptr
	var shr int32
	if isVertex {
		shr = comCallHR(dev, 12, ptr, size, 0, uintptr(unsafe.Pointer(&shader)))
	} else {
		shr = comCallHR(dev, 15, ptr, size, 0, uintptr(unsafe.Pointer(&shader)))
	}
	comRelease(codeBlob)
	if shr < 0 {
		return 0, hresultErr("CreateShader", shr)
	}
	return shader, nil
}
