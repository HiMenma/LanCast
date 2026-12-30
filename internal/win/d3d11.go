//go:build windows

package win

import (
	"encoding/binary"
	"fmt"
	"os"
	"sync"
	"syscall"
	"unsafe"

	"lancast/internal/scale"
)

// D3D11 / DXGI structures (x64 offsets match docs/research/win-com-vtable-ref.md).
type D3D11Texture2DDesc struct {
	Width, Height        uint32
	MipLevels, ArraySize uint32
	Format               uint32
	SampleCount          uint32
	SampleQuality        uint32
	Usage                uint32
	BindFlags            uint32
	CPUAccessFlags       uint32
	MiscFlags            uint32
}

type D3D11BufferDesc struct {
	ByteWidth, Usage, BindFlags, CPUAccessFlags, MiscFlags, StructureByteStride uint32
}

type D3D11Viewport struct {
	TopLeftX, TopLeftY, Width, Height, MinDepth, MaxDepth float32
}

type D3D11SamplerDesc struct {
	Filter, AddressU, AddressV, AddressW uint32
	MipLODBias                           float32
	MaxAnisotropy                        uint32
	ComparisonFunc                       uint32
	BorderColor                          [4]float32
	MinLOD, MaxLOD                       float32
}

type D3D11ShaderResourceViewDesc struct {
	Format          uint32
	ViewDimension   uint32
	MostDetailedMip uint32
	MipLevels       uint32
	_               [4]uint32
}

type DXGI_SWAP_CHAIN_DESC1 struct {
	Width, Height uint32
	Format        uint32
	Stereo        uint32
	SampleCount   uint32
	SampleQuality uint32
	BufferUsage   uint32
	BufferCount   uint32
	Scaling       uint32
	SwapEffect    uint32
	AlphaMode     uint32
	Flags         uint32
}

type D3D11MappedSubresource struct {
	Data       uintptr
	RowPitch   uint32
	DepthPitch uint32
}

// GUIDs.
var (
	iidID3D10Multithread        = guidFromStr("9b7e4e00-342c-4106-a19f-4f2704f689f0")
	iidIDXGIDevice              = guidFromStr("54ec77fa-1377-44e6-8c32-88fd5f44c84c")
	iidIDXGIFactory2            = guidFromStr("50c83a1c-e072-4c48-87b0-3630fa36a6d0")
	iidIDXGISwapChain2          = guidFromStr("a8be2ac4-199f-4946-b331-79599fb98de7")
	iidID3D11Texture2D          = guidFromStr("6f15aaf2-d208-4e89-9ab4-489535d34f9c")
	iidID3D11RenderTargetView   = guidFromStr("dfdba067-0b8d-4865-875b-d7b4516cc164")
	iidID3D11ShaderResourceView = guidFromStr("b0e06fe0-8192-4e1a-b1ca-36d7414710b2")
)

const (
	dxgiFormatR8UNORM             = 61
	dxgiFormatR8G8UNORM           = 49
	dxgiFormatNV12                = 103
	dxgiFormatBGRA8UNORM          = 87
	dxgiSwapEffectFlipDiscard     = 4
	dxgiSwapChainFlagWaitable     = 0x40
	dxgiSwapChainFlagAllowTearing = 0x800
	dxgiPresentAllowTearing       = 0x200
	dxgiUsageRenderTarget         = 0x20
	dxgiMwaNoAltEnter             = 2
	d3d11BindShaderResource       = 0x8
	d3d11BindRenderTarget         = 0x20
	d3d11BindConstantBuffer       = 0x4
	d3d11UsageDefault             = 0
	d3d11UsageStaging             = 3
	d3d11CpuAccessRead            = 0x20000
	d3d11MapRead                  = 1
	d3d11MapWriteDiscard          = 4
	d3d11MapWrite                 = 2
	d3d11CpuAccessWrite           = 0x10000
	d3d11SrvDimensionTexture2D    = 4
	d3d11FilterMinMagMipLinear    = 21
	d3d11TextureAddressClamp      = 3
	d3d11ComparisonNever          = 1
)

// Renderer owns the D3D11 device, flip-model swap chain and Mitchell shader.
type Renderer struct {
	ctxMu        sync.Mutex
	Dev          uintptr // ID3D11Device
	Ctx          uintptr // ID3D11DeviceContext
	Swap         uintptr // IDXGISwapChain1
	Swap2        uintptr // IDXGISwapChain2
	WaitHandle   uintptr
	BackTex      uintptr
	RTV          uintptr
	VS           uintptr
	PS           uintptr
	Sampler      uintptr
	CB           uintptr
	Tex          uintptr // NV12 texture (DEFAULT, shader resource, GPU decoder path)
	SRVY         uintptr // NV12 plane 0 (R8_UNORM) SRV
	SRVUV        uintptr // NV12 plane 1 (R8G8_UNORM) SRV
	CPUY         uintptr // R8_UNORM texture for CPU uploads
	CPUUV        uintptr // R8G8_UNORM texture for CPU uploads
	SRVCPUY      uintptr
	SRVCPUUV     uintptr
	ActiveSRVY   uintptr
	ActiveSRVUV  uintptr
	UsingNV12    bool
	Staging      uintptr
	StagingW     int
	StagingH     int
	Width        int
	Height       int
	SrcW         int
	SrcH         int
	TexW         int
	TexH         int
	Tearing      bool
	FrameCount   uint64
	PresentCount uint64
}

// NewRenderer creates the D3D11 device and swap chain for hwnd.
func NewRenderer(hwnd uintptr, width, height int, tearing bool) (*Renderer, error) {
	r := &Renderer{Width: width, Height: height, Tearing: tearing}
	var dev, ctx uintptr
	var fl uint32
	procCreateDevice, err := procFromDLL(d3d11, "D3D11CreateDevice")
	if err != nil {
		return nil, err
	}
	r1, _, _ := syscall.SyscallN(procCreateDevice,
		0, 1 /*HARDWARE*/, 0, 0x20 /*BGRA_SUPPORT*/, 0, 0, 7, /*SDK_VERSION*/
		uintptr(unsafe.Pointer(&dev)), uintptr(unsafe.Pointer(&fl)), uintptr(unsafe.Pointer(&ctx)))
	if hrFailed(r1) {
		return nil, fmt.Errorf("D3D11CreateDevice hr=0x%08x", uint32(int32(r1)))
	}
	r.Dev, r.Ctx = dev, ctx

	// Multithread protection for decoder/render threads.
	if mt, hr := comQI(dev, &iidID3D10Multithread); hr >= 0 && mt != 0 {
		comCall(mt, 5, 1)
		comRelease(mt)
	}

	// Get IDXGIFactory2 through IDXGIDevice -> GetAdapter -> GetParent.
	dxgiDev, hr := comQI(dev, &iidIDXGIDevice)
	if hr < 0 {
		r.Close()
		return nil, hresultErr("QI IDXGIDevice", hr)
	}
	var adapter uintptr
	hr = comCallHR(dxgiDev, 7, uintptr(unsafe.Pointer(&adapter)))
	comRelease(dxgiDev)
	if hr < 0 {
		r.Close()
		return nil, hresultErr("IDXGIDevice::GetAdapter", hr)
	}
	var factory uintptr
	hr = comCallHR(adapter, 6, guidPtr(&iidIDXGIFactory2), uintptr(unsafe.Pointer(&factory)))
	comRelease(adapter)
	if hr < 0 {
		r.Close()
		return nil, hresultErr("GetParent(IDXGIFactory2)", hr)
	}
	comCall(factory, 8, hwnd, dxgiMwaNoAltEnter)

	desc := DXGI_SWAP_CHAIN_DESC1{
		Width:       uint32(width),
		Height:      uint32(height),
		Format:      dxgiFormatBGRA8UNORM,
		SampleCount: 1,
		BufferUsage: dxgiUsageRenderTarget,
		BufferCount: 2,
		SwapEffect:  dxgiSwapEffectFlipDiscard,
		Flags:       dxgiSwapChainFlagWaitable,
	}
	if tearing {
		desc.Flags |= dxgiSwapChainFlagAllowTearing
	}
	var swap1 uintptr
	hr = comCallHR(factory, 15, dev, hwnd, uintptr(unsafe.Pointer(&desc)), 0, 0, uintptr(unsafe.Pointer(&swap1)))
	comRelease(factory)
	if hr < 0 {
		r.Close()
		return nil, hresultErr("CreateSwapChainForHwnd", hr)
	}
	r.Swap = swap1
	swap2, hr := comQI(swap1, &iidIDXGISwapChain2)
	if hr < 0 {
		r.Close()
		return nil, hresultErr("QI IDXGISwapChain2", hr)
	}
	r.Swap2 = swap2
	comCallHR(swap2, 31, 1)  // SetMaximumFrameLatency(1)
	wh := comCall(swap2, 33) // GetFrameLatencyWaitableObject
	r.WaitHandle = wh
	if wh == 0 {
		r.Close()
		return nil, fmt.Errorf("GetFrameLatencyWaitableObject returned NULL")
	}

	// Backbuffer texture + RTV.
	var backTex uintptr
	hr = comCallHR(swap1, 9, 0, guidPtr(&iidID3D11Texture2D), uintptr(unsafe.Pointer(&backTex)))
	if hr < 0 {
		r.Close()
		return nil, hresultErr("SwapChain::GetBuffer", hr)
	}
	r.BackTex = backTex
	var rtv uintptr
	hr = comCallHR(dev, 9, backTex, 0, uintptr(unsafe.Pointer(&rtv)))
	if hr < 0 {
		r.Close()
		return nil, hresultErr("CreateRenderTargetView", hr)
	}
	r.RTV = rtv

	vs, err := compileShader(dev, vsSource, "VSMain", "vs_5_0", true)
	if err != nil {
		r.Close()
		return nil, err
	}
	r.VS = vs
	ps, err := compileShader(dev, psSource, "PSMain", "ps_5_0", false)
	if err != nil {
		r.Close()
		return nil, err
	}
	r.PS = ps

	sd := D3D11SamplerDesc{
		Filter:         d3d11FilterMinMagMipLinear,
		AddressU:       d3d11TextureAddressClamp,
		AddressV:       d3d11TextureAddressClamp,
		AddressW:       d3d11TextureAddressClamp,
		ComparisonFunc: d3d11ComparisonNever,
		MaxLOD:         3.402823466e+38,
	}
	var sampler uintptr
	hr = comCallHR(dev, 23, uintptr(unsafe.Pointer(&sd)), uintptr(unsafe.Pointer(&sampler)))
	if hr < 0 {
		r.Close()
		return nil, hresultErr("CreateSamplerState", hr)
	}
	r.Sampler = sampler

	bd := D3D11BufferDesc{ByteWidth: 32, Usage: d3d11UsageDefault, BindFlags: d3d11BindConstantBuffer}
	var cb uintptr
	hr = comCallHR(dev, 3, uintptr(unsafe.Pointer(&bd)), 0, uintptr(unsafe.Pointer(&cb)))
	if hr < 0 {
		r.Close()
		return nil, hresultErr("CreateBuffer(constants)", hr)
	}
	r.CB = cb
	return r, nil
}

// SetSource (re)creates the NV12 texture and SRVs for the given visible size.
func (r *Renderer) SetSource(srcW, srcH int) error {
	if srcW <= 0 || srcH <= 0 {
		return fmt.Errorf("invalid source size %dx%d", srcW, srcH)
	}
	texW := (srcW + 1) &^ 1
	texH := (srcH + 1) &^ 1
	if r.Tex != 0 && texW == r.TexW && texH == r.TexH {
		r.SrcW, r.SrcH = srcW, srcH
		return nil
	}
	if r.SRVY != 0 {
		comRelease(r.SRVY)
		r.SRVY = 0
	}
	if r.SRVUV != 0 {
		comRelease(r.SRVUV)
		r.SRVUV = 0
	}
	if r.Tex != 0 {
		comRelease(r.Tex)
		r.Tex = 0
	}
	if r.SRVCPUUV != 0 {
		comRelease(r.SRVCPUUV)
		r.SRVCPUUV = 0
	}
	if r.SRVCPUY != 0 {
		comRelease(r.SRVCPUY)
		r.SRVCPUY = 0
	}
	if r.CPUUV != 0 {
		comRelease(r.CPUUV)
		r.CPUUV = 0
	}
	if r.CPUY != 0 {
		comRelease(r.CPUY)
		r.CPUY = 0
	}
	desc := D3D11Texture2DDesc{
		Width:       uint32(texW),
		Height:      uint32(texH),
		MipLevels:   1,
		ArraySize:   1,
		Format:      dxgiFormatNV12,
		SampleCount: 1,
		Usage:       d3d11UsageDefault,
		BindFlags:   d3d11BindShaderResource,
	}
	var tex uintptr
	hr := comCallHR(r.Dev, 5, uintptr(unsafe.Pointer(&desc)), 0, uintptr(unsafe.Pointer(&tex)))
	if hr < 0 {
		return hresultErr("CreateTexture2D(NV12)", hr)
	}
	r.Tex = tex
	yDesc := D3D11ShaderResourceViewDesc{Format: dxgiFormatR8UNORM, ViewDimension: d3d11SrvDimensionTexture2D, MipLevels: 1}
	var srvY uintptr
	hr = comCallHR(r.Dev, 7, tex, uintptr(unsafe.Pointer(&yDesc)), uintptr(unsafe.Pointer(&srvY)))
	if hr < 0 {
		return hresultErr("CreateSRV(Y)", hr)
	}
	uvDesc := D3D11ShaderResourceViewDesc{Format: dxgiFormatR8G8UNORM, ViewDimension: d3d11SrvDimensionTexture2D, MipLevels: 1}
	var srvUV uintptr
	hr = comCallHR(r.Dev, 7, tex, uintptr(unsafe.Pointer(&uvDesc)), uintptr(unsafe.Pointer(&srvUV)))
	if hr < 0 {
		comRelease(srvY)
		return hresultErr("CreateSRV(UV)", hr)
	}
	// Separate R8 / R8G8 textures for CPU NV12 uploads. Updating regular
	// formats is universally supported (unlike UpdateSubresource/Map on NV12
	// plane 1, which fails on the RX 6750 GRE driver).
	yDesc2 := D3D11Texture2DDesc{Width: uint32(texW), Height: uint32(texH), MipLevels: 1, ArraySize: 1, Format: dxgiFormatR8UNORM, SampleCount: 1, Usage: d3d11UsageDefault, BindFlags: d3d11BindShaderResource}
	var cpuY uintptr
	hr = comCallHR(r.Dev, 5, uintptr(unsafe.Pointer(&yDesc2)), 0, uintptr(unsafe.Pointer(&cpuY)))
	if hr < 0 {
		comRelease(srvY)
		comRelease(srvUV)
		comRelease(tex)
		return hresultErr("CreateTexture2D(CPU Y)", hr)
	}
	uvDesc2 := D3D11Texture2DDesc{Width: uint32(texW / 2), Height: uint32(texH / 2), MipLevels: 1, ArraySize: 1, Format: dxgiFormatR8G8UNORM, SampleCount: 1, Usage: d3d11UsageDefault, BindFlags: d3d11BindShaderResource}
	var cpuUV uintptr
	hr = comCallHR(r.Dev, 5, uintptr(unsafe.Pointer(&uvDesc2)), 0, uintptr(unsafe.Pointer(&cpuUV)))
	if hr < 0 {
		comRelease(cpuY)
		comRelease(srvY)
		comRelease(srvUV)
		comRelease(tex)
		return hresultErr("CreateTexture2D(CPU UV)", hr)
	}
	var srvCPUY, srvCPUUV uintptr
	hr = comCallHR(r.Dev, 7, cpuY, 0, uintptr(unsafe.Pointer(&srvCPUY)))
	if hr < 0 {
		comRelease(cpuY)
		comRelease(cpuUV)
		return hresultErr("CreateSRV(CPU Y)", hr)
	}
	hr = comCallHR(r.Dev, 7, cpuUV, 0, uintptr(unsafe.Pointer(&srvCPUUV)))
	if hr < 0 {
		comRelease(srvCPUY)
		comRelease(cpuY)
		comRelease(cpuUV)
		return hresultErr("CreateSRV(CPU UV)", hr)
	}
	r.CPUY, r.CPUUV, r.SRVCPUY, r.SRVCPUUV = cpuY, cpuUV, srvCPUY, srvCPUUV
	r.ActiveSRVY, r.ActiveSRVUV = srvCPUY, srvCPUUV
	r.UsingNV12 = false
	r.Tex, r.SRVY, r.SRVUV = tex, srvY, srvUV
	r.TexW, r.TexH = texW, texH
	r.SrcW, r.SrcH = srcW, srcH
	return nil
}

// UploadNV12 uploads tightly packed NV12 planes (Y: srcW x srcH, UV:
// srcW x srcH/2 bytes) into the CPU Y/UV textures and selects them for render.
func (r *Renderer) UploadNV12(y, uv []byte, srcW, srcH int) error {
	r.ctxMu.Lock()
	defer r.ctxMu.Unlock()
	if r.Tex == 0 || r.TexW != srcW || r.TexH != srcH || r.CPUY == 0 {
		if err := r.SetSource(srcW, srcH); err != nil {
			return err
		}
	}
	if len(y) < srcW*srcH || len(uv) < srcW*(srcH/2) {
		return fmt.Errorf("UploadNV12: short planes y=%d uv=%d need %d/%d", len(y), len(uv), srcW*srcH, srcW*(srcH/2))
	}
	hr := comCallHR(r.Ctx, 48, r.CPUY, 0, 0, uintptr(unsafe.Pointer(&y[0])), uintptr(srcW), 0)
	if hr < 0 {
		return hresultErr("UpdateSubresource(CPU Y)", hr)
	}
	hr = comCallHR(r.Ctx, 48, r.CPUUV, 0, 0, uintptr(unsafe.Pointer(&uv[0])), uintptr(srcW), 0)
	if hr < 0 {
		return hresultErr("UpdateSubresource(CPU UV)", hr)
	}
	r.ActiveSRVY, r.ActiveSRVUV = r.SRVCPUY, r.SRVCPUUV
	r.UsingNV12 = false
	keepAlive(y, uv)
	return nil
}

// UseNV12Texture selects the NV12 texture (plane SRVs) for rendering. The
// caller must have copied decoded GPU frames into r.Tex via CopySubresource.
func (r *Renderer) UseNV12Texture() {
	r.ActiveSRVY, r.ActiveSRVUV = r.SRVY, r.SRVUV
	r.UsingNV12 = true
}

// UploadNV12Strided uploads NV12 planes with arbitrary source row pitches.
func (r *Renderer) UploadNV12Strided(y []byte, yPitch int, uv []byte, uvPitch int, srcW, srcH int) error {
	if r.Tex == 0 || r.TexW != srcW || r.TexH != srcH {
		if err := r.SetSource(srcW, srcH); err != nil {
			return err
		}
	}
	if yPitch == srcW && uvPitch == srcW {
		return r.UploadNV12(y, uv, srcW, srcH)
	}
	yc := make([]byte, srcW*srcH)
	for row := 0; row < srcH; row++ {
		copy(yc[row*srcW:(row+1)*srcW], y[row*yPitch:row*yPitch+srcW])
	}
	uvc := make([]byte, srcW*(srcH/2))
	for row := 0; row < srcH/2; row++ {
		copy(uvc[row*srcW:(row+1)*srcW], uv[row*uvPitch:row*uvPitch+srcW])
	}
	return r.UploadNV12(yc, uvc, srcW, srcH)
}

// Viewport returns the Aspect-Fit viewport for the current source and window.
func (r *Renderer) Viewport() scale.Viewport {
	return scale.AspectFit(r.SrcW, r.SrcH, r.Width, r.Height)
}

// Render draws the currently selected textures into the backbuffer. If
// snapshotPath is non-empty the backbuffer is copied to a staging texture and
// written as a top-down 32-bit BMP before Present.
func (r *Renderer) Render(snapshotPath string) error {
	return r.renderCore(r.ActiveSRVY, r.ActiveSRVUV, r.SrcW, r.SrcH, r.TexW, r.TexH, snapshotPath)
}

// RenderExternal renders using caller-supplied plane SRVs (e.g. a decoder's
// NV12 texture pool slot) with the given visible and texture dimensions.
func (r *Renderer) RenderExternal(srvY, srvUV uintptr, srcW, srcH, texW, texH int, snapshotPath string) error {
	return r.renderCore(srvY, srvUV, srcW, srcH, texW, texH, snapshotPath)
}

func (r *Renderer) renderCore(srvY, srvUV uintptr, srcW, srcH, texW, texH int, snapshotPath string) error {
	r.ctxMu.Lock()
	defer r.ctxMu.Unlock()
	if srvY == 0 || srvUV == 0 || srcW <= 0 || srcH <= 0 {
		return fmt.Errorf("renderer: no source texture")
	}
	// Wait for the flip-model frame latency object (1 in flight).
	if r.WaitHandle != 0 {
		WaitForObject(r.WaitHandle, 100)
	}
	vp := scale.AspectFit(srcW, srcH, r.Width, r.Height)
	// Render target + pure black clear.
	comCall(r.Ctx, 33, 1, uintptr(unsafe.Pointer(&r.RTV)), 0)
	clearColor := [4]float32{0, 0, 0, 1}
	comCall(r.Ctx, 50, r.RTV, uintptr(unsafe.Pointer(&clearColor)))
	// Viewport limited to the Aspect-Fit rectangle: outside stays pure black.
	viewport := D3D11Viewport{
		TopLeftX: float32(vp.Active.X),
		TopLeftY: float32(vp.Active.Y),
		Width:    float32(vp.Active.W),
		Height:   float32(vp.Active.H),
		MinDepth: 0,
		MaxDepth: 1,
	}
	comCall(r.Ctx, 44, 1, uintptr(unsafe.Pointer(&viewport)))
	comCall(r.Ctx, 11, r.VS, 0, 0)
	comCall(r.Ctx, 9, r.PS, 0, 0)
	comCall(r.Ctx, 24, 4) // TRIANGLELIST

	// Update constant buffer.
	maxU, maxV := scale.ChromaClamp(srcW, srcH, texW, texH)
	params := [8]float32{
		float32(srcW), float32(srcH), float32(texW), float32(texH),
		float32(maxU), float32(maxV), 0.5 / float32(srcW), 0,
	}
	// Upload constants via UpdateSubresource (DEFAULT constant buffer).
	hr := comCallHR(r.Ctx, 48, r.CB, 0, 0, uintptr(unsafe.Pointer(&params[0])), 0, 0)
	if hr < 0 {
		return hresultErr("UpdateSubresource(CB)", hr)
	}
	comCall(r.Ctx, 16, 0, 1, uintptr(unsafe.Pointer(&r.CB))) // PSSetConstantBuffers
	srvs := [2]uintptr{srvY, srvUV}
	comCall(r.Ctx, 8, 0, 2, uintptr(unsafe.Pointer(&srvs[0])))    // PSSetShaderResources
	comCall(r.Ctx, 10, 0, 1, uintptr(unsafe.Pointer(&r.Sampler))) // PSSetSamplers
	comCall(r.Ctx, 13, 3, 0)                                      // Draw(3, 0)
	r.FrameCount++

	var snapErr error
	if snapshotPath != "" {
		snapErr = r.captureBackbuffer(snapshotPath)
	}
	var flags uintptr
	sync := uintptr(1)
	if r.Tearing {
		sync = 0
		flags = dxgiPresentAllowTearing
	}
	hr = comCallHR(r.Swap, 8, sync, flags)
	if hr < 0 {
		return hresultErr("Present", hr)
	}
	r.PresentCount++
	return snapErr
}

// captureBackbuffer copies the backbuffer to a staging texture and writes BMP.
func (r *Renderer) captureBackbuffer(path string) error {
	if r.Staging == 0 || r.StagingW != r.Width || r.StagingH != r.Height {
		if r.Staging != 0 {
			comRelease(r.Staging)
			r.Staging = 0
		}
		desc := D3D11Texture2DDesc{
			Width:          uint32(r.Width),
			Height:         uint32(r.Height),
			MipLevels:      1,
			ArraySize:      1,
			Format:         dxgiFormatBGRA8UNORM,
			SampleCount:    1,
			Usage:          d3d11UsageStaging,
			CPUAccessFlags: d3d11CpuAccessRead,
		}
		var st uintptr
		hr := comCallHR(r.Dev, 5, uintptr(unsafe.Pointer(&desc)), 0, uintptr(unsafe.Pointer(&st)))
		if hr < 0 {
			return hresultErr("CreateTexture2D(staging)", hr)
		}
		r.Staging = st
		r.StagingW, r.StagingH = r.Width, r.Height
	}
	comCall(r.Ctx, 47, r.Staging, r.BackTex) // CopyResource
	var mapped D3D11MappedSubresource
	hr := comCallHR(r.Ctx, 14, r.Staging, 0, d3d11MapRead, 0, uintptr(unsafe.Pointer(&mapped)))
	if hr < 0 {
		return hresultErr("Map(staging)", hr)
	}
	defer comCall(r.Ctx, 15, r.Staging, 0)
	rowBytes := r.Width * 4
	out := make([]byte, 54+rowBytes*r.Height)
	copy(out[0:2], "BM")
	binary.LittleEndian.PutUint32(out[2:6], uint32(len(out)))
	binary.LittleEndian.PutUint32(out[10:14], 54)
	binary.LittleEndian.PutUint32(out[14:18], 40)
	binary.LittleEndian.PutUint32(out[18:22], uint32(r.Width))
	binary.LittleEndian.PutUint32(out[22:26], uint32(int32(-r.Height))) // top-down
	binary.LittleEndian.PutUint16(out[26:28], 1)
	binary.LittleEndian.PutUint16(out[28:30], 32)
	binary.LittleEndian.PutUint32(out[30:34], 0) // BI_RGB
	binary.LittleEndian.PutUint32(out[34:38], uint32(rowBytes*r.Height))
	for row := 0; row < r.Height; row++ {
		readMem(mapped.Data+uintptr(row)*uintptr(mapped.RowPitch), unsafe.Pointer(&out[54+row*rowBytes]), rowBytes)
	}
	return os.WriteFile(path, out, 0o644)
}

// Close releases all COM objects.
func (r *Renderer) Close() {
	objs := []*uintptr{&r.Staging, &r.SRVCPUUV, &r.SRVCPUY, &r.CPUUV, &r.CPUY, &r.SRVY, &r.SRVUV, &r.Tex, &r.CB, &r.Sampler, &r.PS, &r.VS, &r.RTV, &r.BackTex, &r.Swap2, &r.Swap, &r.Ctx, &r.Dev}
	for _, p := range objs {
		if *p != 0 {
			comRelease(*p)
			*p = 0
		}
	}
	if r.WaitHandle != 0 {
		CloseHandle(r.WaitHandle)
		r.WaitHandle = 0
	}
}
