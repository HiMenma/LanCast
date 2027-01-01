//go:build windows

package win

import (
	"fmt"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"lancast/internal/decoderapi"
)

// Media Foundation GUIDs and constants.
var (
	iidIMFTransform            = guidFromStr("bf94c121-5b05-4e6f-8000-ba598961414d")
	iidICodecAPI               = guidFromStr("901db4c7-31ce-41a2-85dc-8fa0bf41b8da")
	iidIMFDXGIBuffer           = guidFromStr("e7174cfa-1c9e-48b1-8866-626226bfc258")
	iidIMF2DBuffer             = guidFromStr("7dc9d5f9-9ed9-44ec-9bbf-0600bb589fbb")
	clsidMSH264DecoderMFT      = guidFromStr("62ce7e72-4c71-4d20-b15d-452831a87d9d")
	clsidMSH265DecoderMFT      = guidFromStr("420a51a3-d605-430c-b4fc-45274fa6c562")
	guidMFMediaTypeVideo       = guidFromStr("73646976-0000-0010-8000-00aa00389b71")
	guidMFVideoFormatH264      = guidFromStr("34363248-0000-0010-8000-00aa00389b71")
	guidMFVideoFormatHEVC      = guidFromStr("43564548-0000-0010-8000-00aa00389b71")
	guidMFVideoFormatNV12      = guidFromStr("3231564e-0000-0010-8000-00aa00389b71")
	guidMFMTMajorType          = guidFromStr("48eba18e-f8c9-4687-bf11-0a74c9f96a8f")
	guidMFMTSubtype            = guidFromStr("f7e34c9a-42e8-4714-b74b-cb29d72c35e5")
	guidMFMTFrameSize          = guidFromStr("1652c33d-d6b2-4012-b834-72030849a37d")
	guidMFMTFrameRate          = guidFromStr("c459a2e8-3d2c-4e44-b132-fee5156c7bb0")
	guidMFMTInterlaceMode      = guidFromStr("e2724bb8-e676-4806-b4b2-a8d6efb44ccd")
	guidMFMTPixelAspect        = guidFromStr("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6")
	guidMFMTColorPrimaries     = guidFromStr("dbfbe4d7-0740-4ee0-8192-850ab0e21935") // MF_MT_VIDEO_PRIMARIES
	guidMFMTTransferFunction   = guidFromStr("5fb0fce9-be5c-4935-a811-ec838f8eed93") // MF_MT_TRANSFER_FUNCTION
	guidMFMTYUVMatrix          = guidFromStr("3e23d450-2c75-4d25-a00e-b91670d12327") // MF_MT_YUV_MATRIX
	guidMFMTNominalRange       = guidFromStr("c21b8ee5-b956-4071-8daf-325edf5cab11") // MF_MT_VIDEO_NOMINAL_RANGE
	guidMFTransformAsyncUnlock = guidFromStr("e5666d6b-3422-4eb6-a421-da7db1f8e207")
	guidCodecAPILowLatency     = guidFromStr("9c27891a-ed7a-40e1-88e8-b22727a024ee")
	guidMFTVideoDecoderCat     = guidFromStr("d6c02d4b-6833-45b4-971a-05a4b04bab91") // MFT_CATEGORY_VIDEO_DECODER
	guidMFTFriendlyNameAttr    = guidFromStr("314ffbae-5b41-4c95-9c19-4e7d586face3") // MFT_FRIENDLY_NAME_Attribute
)

const (
	mfVersion                        = 0x20070
	mfEMessageSetD3DManager          = 2
	mfMsgBeginStreaming              = 0x10000000
	mfMsgStartOfStream               = 0x10000003
	mfMsgEndOfStream                 = 0x10000002
	mfMsgCommandFlush                = 0
	mftOutputStreamProvidesSamples   = 0x100
	mftOutputStreamCanProvideSamples = 0x200
	hrMFTransformNeedMoreInput       = 0xc00d6d72
	hrMFTransformStreamChange        = 0xc00d6d61
	hrMFNotAccepting                 = 0xc00d36b5
	hrMFInvalidMediaType             = 0xc00d36b4
	hrMFTransformTypeNotSet          = 0xc00d6d60
	mftEnumFlagSyncMFT               = 0x1
	mftEnumFlagAsyncMFT              = 0x2
	mftEnumFlagHardware              = 0x4
	mftEnumFlagSortAndFilter         = 0x40
	mftEnumFlagAll                   = 0x3f
)

// mftRegisterTypeInfo mirrors MFT_REGISTER_TYPE_INFO.
type mftRegisterTypeInfo struct {
	MajorType GUID
	SubType   GUID
}

var (
	mfOnce sync.Once
	mfErr  error

	// mfLog receives decoder diagnostics from NewMFDecoder; the App wires it to
	// its file logger before creating decoders.
	mfLog = func(format string, args ...any) {}
)

// mfCodecAvailable reports whether a Media Foundation decoder MFT can be
// created for codec ("h264" or "hevc") on this machine. The result is cached
// because negotiation runs once per connection.
func mfCodecAvailable(codec string) bool {
	mfAvailMu.Lock()
	if v, ok := mfAvailCache[codec]; ok {
		mfAvailMu.Unlock()
		return v
	}
	mfAvailMu.Unlock()
	ok := probeMFDecoder(codec)
	mfAvailMu.Lock()
	mfAvailCache[codec] = ok
	mfAvailMu.Unlock()
	return ok
}

var (
	mfAvailMu    sync.Mutex
	mfAvailCache = map[string]bool{}
)

// probeMFDecoder creates and immediately releases a decoder MFT for codec
// without touching a D3D device. It mirrors the lookup order of NewMFDecoder:
// legacy CLSID for H.264, then MFTEnumEx for MediaCodec-registered decoders
// (e.g. the Store HEVC Video Extensions).
func probeMFDecoder(codec string) bool {
	if err := mfStartup(); err != nil {
		return false
	}
	if codec == "h264" {
		if mft, hr := coCreateInstance(&clsidMSH264DecoderMFT, &iidIMFTransform); hr >= 0 && mft != 0 {
			comRelease(mft)
			return true
		}
	}
	subtype := &guidMFVideoFormatHEVC
	if codec == "h264" {
		subtype = &guidMFVideoFormatH264
	}
	if mft, err := enumDecoderMFT(subtype); err == nil && mft != 0 {
		comRelease(mft)
		return true
	}
	return false
}

func mfStartup() error {
	mfOnce.Do(func() {
		p, err := procFromDLL(mfplat, "MFStartup")
		if err != nil {
			mfErr = err
			return
		}
		r, _, _ := syscall.SyscallN(p, mfVersion, 0)
		if int32(r) < 0 {
			mfErr = fmt.Errorf("MFStartup hr=0x%08x", uint32(int32(r)))
		}
	})
	return mfErr
}

type mftOutData struct {
	StreamID uint32
	_        uint32
	Sample   uintptr
	Status   uint32
	_        uint32
	Events   uintptr
}

type mftOutputStreamInfo struct {
	Flags     uint32
	Size      uint32
	Alignment uint32
}

type mftInputStreamInfo struct {
	HnsMaxLatency uint64
	Flags         uint32
	Size          uint32
	MaxLookahead  uint32
	Alignment     uint32
}

type mfPoolSlot struct {
	tex   uintptr
	srvY  uintptr
	srvUV uintptr
	inUse bool
}

// MFDecoder is the pure-Go Media Foundation MFT decoder backend (H.264 on
// win-ai; HEVC if an HEVC MFT is registered on other machines).
type MFDecoder struct {
	dev  uintptr
	ctx  uintptr
	rend *Renderer

	mft             uintptr
	mgr             uintptr
	outType         uintptr
	providesSamples bool
	outSampleSize   int

	codec  string
	width  int
	height int
	texW   int
	texH   int

	pool     []mfPoolSlot
	poolNext int

	path                   string
	framesDecoded          uint64
	notAcceptingCount      uint64
	lastNotAccepting       uint64
	lastIterOutCount       int
	lastNeedMoreInputCount uint64
	piMsTotal              float64
	drainMsLast            float64
	debugCount             int
	pendingOut             []*decoderapi.DecodedFrame
	ptsToFrame             map[uint64]uint32
}

// activateDecoderMFT activates one IMFActivate into an IMFTransform. The async
// unlock (and low-latency hint) are set on the activation attributes before
// ActivateObject, which is what async MFTs actually require.
func activateDecoderMFT(act uintptr) (uintptr, error) {
	comSetUINT32(act, &guidMFTransformAsyncUnlock, 1)
	comSetUINT32(act, &guidCodecAPILowLatency, 1)
	var mft uintptr
	hr := comCallHR(act, 33, guidPtr(&iidIMFTransform), uintptr(unsafe.Pointer(&mft))) // ActivateObject
	if hr < 0 || mft == 0 {
		return 0, fmt.Errorf("IMFActivate::ActivateObject hr=0x%08x", uint32(hr))
	}
	return mft, nil
}

// mftFriendlyName reads MFT_FRIENDLY_NAME_Attribute from an activation object
// (IMFAttributes::GetAllocatedString, slot 13) for diagnostics.
func mftFriendlyName(act uintptr) string {
	var pwsz uintptr
	var n uint32
	hr := comCallHR(act, 13, guidPtr(&guidMFTFriendlyNameAttr), uintptr(unsafe.Pointer(&pwsz)), uintptr(unsafe.Pointer(&n)))
	if hr < 0 || pwsz == 0 {
		return ""
	}
	defer coTaskMemFree(pwsz)
	if n > 512 {
		n = 512
	}
	buf := make([]uint16, n+1)
	readMem(pwsz, unsafe.Pointer(&buf[0]), int(n)*2)
	return syscall.UTF16ToString(buf)
}

// enumDecoderMFT enumerates video decoder MFTs for the given input subtype via
// MFTEnumEx and activates the first working MFT. This is required for codecs
// that register a MediaCodec activatable class instead of a legacy COM CLSID
// (e.g. the Microsoft Store HEVC Video Extensions).
func enumDecoderMFT(subtype *GUID) (uintptr, error) {
	proc, err := procFromDLL(mfplat, "MFTEnumEx")
	if err != nil {
		return 0, err
	}
	cat := guidMFTVideoDecoderCat
	inInfo := mftRegisterTypeInfo{MajorType: guidMFMediaTypeVideo, SubType: *subtype}
	flagsList := []uint32{
		mftEnumFlagSyncMFT | mftEnumFlagAsyncMFT | mftEnumFlagHardware | mftEnumFlagSortAndFilter,
		mftEnumFlagAll | mftEnumFlagSortAndFilter,
		mftEnumFlagAll,
	}
	var details []string
	for _, flags := range flagsList {
		var arr uintptr
		var count uint32
		r, _, _ := syscall.SyscallN(proc,
			uintptr(unsafe.Pointer(&cat)), uintptr(flags),
			uintptr(unsafe.Pointer(&inInfo)), 0,
			uintptr(unsafe.Pointer(&arr)), uintptr(unsafe.Pointer(&count)))
		hr := int32(r)
		if hr < 0 {
			details = append(details, fmt.Sprintf("flags=0x%x hr=0x%08x", flags, uint32(hr)))
			continue
		}
		if arr == 0 || count == 0 {
			details = append(details, fmt.Sprintf("flags=0x%x count=0", flags))
			continue
		}
		var outMFT uintptr
		for i := uint32(0); i < count; i++ {
			var act uintptr
			readMem(arr+uintptr(i)*8, unsafe.Pointer(&act), 8)
			if act == 0 {
				continue
			}
			name := mftFriendlyName(act)
			if outMFT == 0 {
				m, aerr := activateDecoderMFT(act)
				if aerr == nil && m != 0 {
					outMFT = m
				} else {
					details = append(details, fmt.Sprintf("flags=0x%x[%d] %q: %v", flags, i, name, aerr))
				}
			}
			comRelease(act)
		}
		coTaskMemFree(arr)
		if outMFT != 0 {
			return outMFT, nil
		}
	}
	return 0, fmt.Errorf("no usable MFT (%s)", strings.Join(details, "; "))
}

// NewMFDecoder creates and configures an MFT decoder on the renderer's D3D11
// device. codec is "h264" or "hevc".
func NewMFDecoder(rend *Renderer, codec string, width, height int) (*MFDecoder, error) {
	if err := mfStartup(); err != nil {
		return nil, err
	}
	if rend == nil || rend.Dev == 0 {
		return nil, fmt.Errorf("mf: renderer not initialized")
	}
	d := &MFDecoder{
		dev: rend.Dev, ctx: rend.Ctx, rend: rend,
		codec: codec, width: width, height: height,
		texW: (width + 1) &^ 1, texH: (height + 1) &^ 1,
		path: "mf-" + codec,
	}
	clsid := &clsidMSH264DecoderMFT
	subtype := &guidMFVideoFormatH264
	if codec == "hevc" {
		clsid = &clsidMSH265DecoderMFT
		subtype = &guidMFVideoFormatHEVC
	}
	mft, hr := coCreateInstance(clsid, &iidIMFTransform)
	if hr < 0 || mft == 0 {
		// Legacy CLSID failed (e.g. Store HEVC extension only registers a
		// MediaCodec activatable class): fall back to MFTEnumEx enumeration.
		enumMFT, enumErr := enumDecoderMFT(subtype)
		if enumErr != nil || enumMFT == 0 {
			return nil, fmt.Errorf("mf: no %s decoder MFT (CoCreateInstance hr=0x%08x; MFTEnumEx: %v)", codec, uint32(hr), enumErr)
		}
		mft = enumMFT
	}
	d.mft = mft

	// Unlock async MFT so synchronous ProcessInput/ProcessOutput works.
	var attrs uintptr
	if hr := comCallHR(mft, 8, uintptr(unsafe.Pointer(&attrs))); hr >= 0 && attrs != 0 {
		comSetUINT32(attrs, &guidMFTransformAsyncUnlock, 1)
		comSetUINT32(attrs, &guidCodecAPILowLatency, 1)
		comRelease(attrs)
	}

	// Input media type: Annex B H.264/HEVC at the negotiated size.
	proc, err := procFromDLL(mfplat, "MFCreateMediaType")
	if err != nil {
		d.Close()
		return nil, err
	}
	var inType uintptr
	if r, _, _ := syscall.SyscallN(proc, uintptr(unsafe.Pointer(&inType))); int32(r) < 0 {
		d.Close()
		return nil, fmt.Errorf("MFCreateMediaType failed")
	}
	comSetGUID(inType, &guidMFMTMajorType, &guidMFMediaTypeVideo)
	comSetGUID(inType, &guidMFMTSubtype, subtype)
	comSetUINT64(inType, &guidMFMTFrameSize, uint64(uint32(width))<<32|uint64(uint32(height)))
	comSetUINT64(inType, &guidMFMTFrameRate, uint64(60)<<32|1)
	comSetUINT64(inType, &guidMFMTPixelAspect, uint64(1)<<32|1)
	comSetUINT32(inType, &guidMFMTInterlaceMode, 2) // progressive
	hr = comCallHR(mft, 15, 0, inType, 0)           // SetInputType
	comRelease(inType)
	if hr < 0 {
		d.Close()
		return nil, fmt.Errorf("mf: SetInputType hr=0x%08x", uint32(hr))
	}

	// DXGI device manager bound to the renderer's D3D11 device.
	procMgr, err := procFromDLL(mfplat, "MFCreateDXGIDeviceManager")
	if err != nil {
		d.Close()
		return nil, err
	}
	var resetToken uint32
	var mgr uintptr
	if r, _, _ := syscall.SyscallN(procMgr, uintptr(unsafe.Pointer(&resetToken)), uintptr(unsafe.Pointer(&mgr))); int32(r) < 0 || mgr == 0 {
		d.Close()
		return nil, fmt.Errorf("MFCreateDXGIDeviceManager failed")
	}
	d.mgr = mgr
	if hr := comCallHR(mgr, 7, d.dev, uintptr(resetToken)); hr < 0 {
		// Some environments require ResetDevice before use; keep going on failure.
	}
	if hr := comCallHR(mft, 23, mfEMessageSetD3DManager, mgr); hr < 0 {
		d.Close()
		return nil, fmt.Errorf("mf: SET_D3D_MANAGER hr=0x%08x", uint32(hr))
	}

	// Output media type: NV12.
	var outType uintptr
	syscall.SyscallN(proc, uintptr(unsafe.Pointer(&outType)))
	comSetGUID(outType, &guidMFMTMajorType, &guidMFMediaTypeVideo)
	comSetGUID(outType, &guidMFMTSubtype, &guidMFVideoFormatNV12)
	comSetUINT64(outType, &guidMFMTFrameSize, uint64(uint32(width))<<32|uint64(uint32(height)))
	comSetUINT64(outType, &guidMFMTFrameRate, uint64(60)<<32|1)
	comSetUINT64(outType, &guidMFMTPixelAspect, uint64(1)<<32|1)
	comSetUINT32(outType, &guidMFMTInterlaceMode, 2)
	hr = comCallHR(mft, 16, 0, outType, 0) // SetOutputType
	if hr < 0 {
		comRelease(outType)
		outType = 0
		// Enumerate the MFT's own output types and pick NV12.
		for idx := uint32(0); idx < 32; idx++ {
			var avail uintptr
			hr2 := comCallHR(mft, 14, 0, uintptr(idx), uintptr(unsafe.Pointer(&avail)))
			if hr2 < 0 || avail == 0 {
				break
			}
			sub, _ := comGetGUID(avail, &guidMFMTSubtype)
			if sub == guidMFVideoFormatNV12 {
				hr = comCallHR(mft, 16, 0, avail, 0)
				if hr >= 0 {
					outType = avail
					break
				}
			}
			comRelease(avail)
		}
		if outType == 0 {
			d.Close()
			return nil, fmt.Errorf("mf: no NV12 output type (hr=0x%08x)", uint32(hr))
		}
	}
	d.outType = outType
	if fs, hr := comGetUINT64(outType, &guidMFMTFrameSize); hr >= 0 && fs != 0 {
		ow := int(fs >> 32)
		oh := int(fs & 0xffffffff)
		if ow > 0 && oh > 0 {
			d.width, d.height = ow, oh
			d.texW, d.texH = (ow+1)&^1, (oh+1)&^1
		}
	}

	var osi mftOutputStreamInfo
	hr = comCallHR(mft, 7, 0, uintptr(unsafe.Pointer(&osi)))
	if hr < 0 {
		d.Close()
		return nil, fmt.Errorf("mf: GetOutputStreamInfo hr=0x%08x", uint32(hr))
	}
	d.providesSamples = osi.Flags&mftOutputStreamProvidesSamples != 0
	d.outSampleSize = int(osi.Size)
	if d.outSampleSize <= 0 {
		d.outSampleSize = d.texW * d.texH * 3 / 2
	}
	var isi mftInputStreamInfo
	comCallHR(mft, 6, 0, uintptr(unsafe.Pointer(&isi)))

	// Low latency mode via ICodecAPI: CODECAPI_AVLowLatencyMode keeps the MFT
	// from buffering a multi-frame lookahead (the H.264 decoder otherwise holds
	// ~5 frames, adding ~80 ms and jitter). Try the documented VT_BOOL variant
	// first, then VT_UI4, and read the value back for the log.
	if capi, qhr := comQI(mft, &iidICodecAPI); qhr >= 0 && capi != 0 {
		var boolVar [24]byte
		boolVar[0] = 11 // VT_BOOL
		boolVar[8] = 0xFF
		boolVar[9] = 0xFF // VARIANT_TRUE (-1)
		h1 := comCallHR(capi, 9, guidPtr(&guidCodecAPILowLatency), uintptr(unsafe.Pointer(&boolVar[0])))
		var uintVar [24]byte
		uintVar[0] = 19 // VT_UI4
		uintVar[8] = 1  // ulVal = 1
		h2 := comCallHR(capi, 9, guidPtr(&guidCodecAPILowLatency), uintptr(unsafe.Pointer(&uintVar[0])))
		var got [24]byte
		h3 := comCallHR(capi, 8, guidPtr(&guidCodecAPILowLatency), uintptr(unsafe.Pointer(&got[0])))
		mfLog("mf decoder %s: lowlatency vtBool=0x%08x vtUI4=0x%08x get=0x%08x vt=%d val=%d maxLookahead=%d",
			codec, uint32(h1), uint32(h2), uint32(h3), uint16(got[0])|uint16(got[1])<<8, got[8], isi.MaxLookahead)
		comRelease(capi)
	} else {
		mfLog("mf decoder %s: ICodecAPI unavailable hr=0x%08x maxLookahead=%d", codec, uint32(qhr), isi.MaxLookahead)
	}

	comCallHR(mft, 23, mfMsgBeginStreaming, 0)
	comCallHR(mft, 23, mfMsgStartOfStream, 0)

	// Pool of NV12 textures for GPU outputs.
	for i := 0; i < 4; i++ {
		tex, srvY, srvUV, err := d.createPoolTexture()
		if err != nil {
			d.Close()
			return nil, err
		}
		d.pool = append(d.pool, mfPoolSlot{tex: tex, srvY: srvY, srvUV: srvUV})
	}
	return d, nil
}

func (d *MFDecoder) createPoolTexture() (tex, srvY, srvUV uintptr, err error) {
	desc := D3D11Texture2DDesc{
		Width: uint32(d.texW), Height: uint32(d.texH), MipLevels: 1, ArraySize: 1,
		Format: dxgiFormatNV12, SampleCount: 1, Usage: d3d11UsageDefault, BindFlags: d3d11BindShaderResource,
	}
	hr := comCallHR(d.dev, 5, uintptr(unsafe.Pointer(&desc)), 0, uintptr(unsafe.Pointer(&tex)))
	if hr < 0 {
		return 0, 0, 0, hresultErr("CreateTexture2D(pool NV12)", hr)
	}
	yDesc := D3D11ShaderResourceViewDesc{Format: dxgiFormatR8UNORM, ViewDimension: d3d11SrvDimensionTexture2D, MipLevels: 1}
	hr = comCallHR(d.dev, 7, tex, uintptr(unsafe.Pointer(&yDesc)), uintptr(unsafe.Pointer(&srvY)))
	if hr < 0 {
		comRelease(tex)
		return 0, 0, 0, hresultErr("CreateSRV(pool Y)", hr)
	}
	uvDesc := D3D11ShaderResourceViewDesc{Format: dxgiFormatR8G8UNORM, ViewDimension: d3d11SrvDimensionTexture2D, MipLevels: 1}
	hr = comCallHR(d.dev, 7, tex, uintptr(unsafe.Pointer(&uvDesc)), uintptr(unsafe.Pointer(&srvUV)))
	if hr < 0 {
		comRelease(srvY)
		comRelease(tex)
		return 0, 0, 0, hresultErr("CreateSRV(pool UV)", hr)
	}
	return tex, srvY, srvUV, nil
}

// Path returns the active decode path description.
func (d *MFDecoder) Path() string { return d.path }

// Width/Height return the decoded (visible) dimensions.
func (d *MFDecoder) Width() int  { return d.width }
func (d *MFDecoder) Height() int { return d.height }

func (d *MFDecoder) acquireSlot() *mfPoolSlot {
	for i := range d.pool {
		if !d.pool[i].inUse {
			d.pool[i].inUse = true
			return &d.pool[i]
		}
	}
	slot := &d.pool[d.poolNext%len(d.pool)]
	d.poolNext++
	slot.inUse = true
	return slot
}

// Decode feeds one Annex B access unit and drains all decoded output frames.
func (d *MFDecoder) Decode(annexB []byte, isIDR bool, frameID uint32, ptsUs uint64) ([]*decoderapi.DecodedFrame, error) {
	start := time.Now()
	if len(annexB) == 0 {
		return nil, nil
	}
	// Build an input sample backed by MF-owned memory.
	procMem, err := procFromDLL(mfplat, "MFCreateMemoryBuffer")
	if err != nil {
		return nil, err
	}
	procSample, err := procFromDLL(mfplat, "MFCreateSample")
	if err != nil {
		return nil, err
	}
	var buf uintptr
	if r, _, _ := syscall.SyscallN(procMem, uintptr(len(annexB)), uintptr(unsafe.Pointer(&buf))); int32(r) < 0 || buf == 0 {
		return nil, fmt.Errorf("mf: MFCreateMemoryBuffer failed")
	}
	var ptr uintptr
	var maxLen, curLen uint32
	if hr := comCallHR(buf, 3, uintptr(unsafe.Pointer(&ptr)), uintptr(unsafe.Pointer(&maxLen)), uintptr(unsafe.Pointer(&curLen))); hr < 0 {
		comRelease(buf)
		return nil, hresultErr("IMFMediaBuffer::Lock", hr)
	}
	if int(maxLen) < len(annexB) {
		comCall(buf, 4)
		comRelease(buf)
		return nil, fmt.Errorf("mf: buffer too small %d < %d", maxLen, len(annexB))
	}
	copyNative(ptr, annexB)
	comCall(buf, 4)
	comCallHR(buf, 6, uintptr(len(annexB))) // SetCurrentLength
	var sample uintptr
	if r, _, _ := syscall.SyscallN(procSample, uintptr(unsafe.Pointer(&sample))); int32(r) < 0 || sample == 0 {
		comRelease(buf)
		return nil, fmt.Errorf("mf: MFCreateSample failed")
	}
	comCallHR(sample, 42, buf) // AddBuffer
	comRelease(buf)
	comCallHR(sample, 36, uintptr(uint64(ptsUs)*10)) // SetSampleTime (100ns)
	comCallHR(sample, 38, 166667)                    // SetSampleDuration (100ns, 60 fps nominal)

	// Remember which input frame owns this PTS so output samples (which carry
	// the time of the frame they actually belong to, not the latest input) can
	// be attributed correctly when the MFT drains a burst.
	if d.ptsToFrame == nil {
		d.ptsToFrame = make(map[uint64]uint32, 16)
	}
	if len(d.ptsToFrame) > 64 {
		d.ptsToFrame = make(map[uint64]uint32, 16)
	}
	d.ptsToFrame[ptsUs] = frameID

	// ProcessInput; if the MFT is not accepting, drain outputs and retry once.
	hr := comCallHR(d.mft, 24, 0, sample, 0)
	if uint32(hr) == hrMFNotAccepting {
		d.notAcceptingCount++
		drainOut, _ := d.drainOutput(nil, frameID, ptsUs, start)
		d.pendingOut = append(d.pendingOut, drainOut...)
		hr = comCallHR(d.mft, 24, 0, sample, 0)
	}
	comRelease(sample)
	if hr < 0 {
		return nil, fmt.Errorf("mf: ProcessInput hr=0x%08x", uint32(hr))
	}
	frames, err := d.drainOutput(nil, frameID, ptsUs, start)
	if len(d.pendingOut) > 0 {
		frames = append(d.pendingOut, frames...)
		d.pendingOut = nil
	}
	d.lastNotAccepting = d.notAcceptingCount
	d.lastIterOutCount = len(frames)
	return frames, err
}

func (d *MFDecoder) drainOutput(dst []*decoderapi.DecodedFrame, frameID uint32, ptsUs uint64, start time.Time) ([]*decoderapi.DecodedFrame, error) {
	procMem, _ := procFromDLL(mfplat, "MFCreateMemoryBuffer")
	procSample, _ := procFromDLL(mfplat, "MFCreateSample")
	for iter := 0; iter < 16; iter++ {
		var out mftOutData
		var ownSample uintptr
		if !d.providesSamples {
			var buf, s uintptr
			if r, _, _ := syscall.SyscallN(procMem, uintptr(d.outSampleSize), uintptr(unsafe.Pointer(&buf))); int32(r) < 0 || buf == 0 {
				return dst, fmt.Errorf("mf: alloc output buffer failed")
			}
			if r, _, _ := syscall.SyscallN(procSample, uintptr(unsafe.Pointer(&s))); int32(r) < 0 || s == 0 {
				comRelease(buf)
				return dst, fmt.Errorf("mf: alloc output sample failed")
			}
			comCallHR(s, 42, buf)
			comRelease(buf)
			out.Sample = s
			ownSample = s
		}
		var status uint32
		hr := comCallHR(d.mft, 25, 0, 1, uintptr(unsafe.Pointer(&out)), uintptr(unsafe.Pointer(&status)))
		if hr == 0 {
			if out.Sample != 0 {
				outFrameID := frameID
				outPts := ptsUs
				var hns int64
				if hrT := comCallHR(out.Sample, 35, uintptr(unsafe.Pointer(&hns))); hrT >= 0 && hns > 0 {
					if v := uint64(hns) / 10; v > 0 {
						outPts = v
						if fid, ok := d.ptsToFrame[v]; ok {
							outFrameID = fid
							delete(d.ptsToFrame, v)
						}
					}
				}
				f, err := d.sampleToFrame(out.Sample, outFrameID, outPts, time.Since(start).Seconds()*1000)
				if err != nil {
					if ownSample != 0 {
						comRelease(ownSample)
					}
					if out.Events != 0 {
						comRelease(out.Events)
					}
					return dst, err
				}
				if f != nil {
					dst = append(dst, f)
				}
				if ownSample == 0 {
					comRelease(out.Sample)
				}
			}
			if ownSample != 0 {
				comRelease(ownSample)
			}
			if out.Events != 0 {
				comRelease(out.Events)
			}
			continue
		}
		if ownSample != 0 {
			comRelease(ownSample)
		}
		if out.Events != 0 {
			comRelease(out.Events)
		}
		switch uint32(hr) {
		case hrMFTransformNeedMoreInput:
			d.lastNeedMoreInputCount++
			return dst, nil
		case hrMFTransformStreamChange:
			if err := d.renegotiateOutput(); err != nil {
				return dst, err
			}
			continue
		default:
			return dst, fmt.Errorf("mf: ProcessOutput hr=0x%08x", uint32(hr))
		}
	}
	return dst, nil
}

func (d *MFDecoder) renegotiateOutput() error {
	var avail uintptr
	for idx := uint32(0); idx < 16; idx++ {
		hr := comCallHR(d.mft, 14, 0, uintptr(idx), uintptr(unsafe.Pointer(&avail)))
		if hr < 0 || avail == 0 {
			break
		}
		sub, _ := comGetGUID(avail, &guidMFMTSubtype)
		if sub == guidMFVideoFormatNV12 {
			if hr2 := comCallHR(d.mft, 16, 0, avail, 0); hr2 >= 0 {
				comRelease(avail)
				return nil
			}
		}
		comRelease(avail)
	}
	return fmt.Errorf("mf: stream change without NV12 output type")
}

func (d *MFDecoder) sampleToFrame(sample uintptr, frameID uint32, ptsUs uint64, decodeMs float64) (*decoderapi.DecodedFrame, error) {
	var buf uintptr
	hr := comCallHR(sample, 41, uintptr(unsafe.Pointer(&buf))) // ConvertToContiguousBuffer
	if hr < 0 || buf == 0 {
		hr = comCallHR(sample, 40, 0, uintptr(unsafe.Pointer(&buf))) // GetBufferByIndex(0)
		if hr < 0 || buf == 0 {
			return nil, fmt.Errorf("mf: sample has no buffer (hr=0x%08x)", uint32(hr))
		}
	}
	defer comRelease(buf)
	d.framesDecoded++

	// GPU (DXVA) path: IMFDXGIBuffer -> ID3D11Texture2D + subresource.
	if dxgiBuf, hr := comQI(buf, &iidIMFDXGIBuffer); hr >= 0 && dxgiBuf != 0 {
		defer comRelease(dxgiBuf)
		var srcTex uintptr
		hr = comCallHR(dxgiBuf, 3, guidPtr(&iidID3D11Texture2D), uintptr(unsafe.Pointer(&srcTex)))
		if hr < 0 || srcTex == 0 {
			return nil, hresultErr("IMFDXGIBuffer::GetResource", hr)
		}
		defer comRelease(srcTex)
		var subIdx uint32
		comCallHR(dxgiBuf, 4, uintptr(unsafe.Pointer(&subIdx)))
		slot := d.acquireSlot()
		// CopySubresourceRegion on the shared immediate context (serialized with UI render).
		d.rend.ctxMu.Lock()
		comCall(d.ctx, 46, slot.tex, 0, 0, 0, 0, srcTex, uintptr(subIdx), 0)
		d.rend.ctxMu.Unlock()
		d.path = "mf-" + d.codec + "-dxva"
		slotRef := slot
		return &decoderapi.DecodedFrame{
			TexNV12: slot.tex, SRVY: slot.srvY, SRVUV: slot.srvUV,
			Width: d.width, Height: d.height, TexW: d.texW, TexH: d.texH,
			FrameID: frameID, PtsUs: ptsUs, IsGPU: true, DecodeMs: decodeMs,
			Release: func() { slotRef.inUse = false },
		}, nil
	}

	// CPU path: copy NV12 planes into the renderer's CPU textures.
	var scan0 uintptr
	pitch := d.width
	var locked bool
	if b2d, hr := comQI(buf, &iidIMF2DBuffer); hr >= 0 && b2d != 0 {
		var p int32
		if hr2 := comCallHR(b2d, 3, uintptr(unsafe.Pointer(&scan0)), uintptr(unsafe.Pointer(&p))); hr2 >= 0 && scan0 != 0 {
			pitch = int(p)
			locked = true
		}
		comRelease(b2d)
	}
	if !locked {
		var ptr uintptr
		var maxLen, curLen uint32
		if hr := comCallHR(buf, 3, uintptr(unsafe.Pointer(&ptr)), uintptr(unsafe.Pointer(&maxLen)), uintptr(unsafe.Pointer(&curLen))); hr < 0 {
			return nil, hresultErr("IMFMediaBuffer::Lock", hr)
		}
		scan0 = ptr
		pitch = d.width
	}
	if pitch < d.width {
		pitch = d.width
	}
	// NV12 2D buffer layout: Y plane at scan0, UV plane at scan0 + pitch*height.
	yLen := pitch * d.height
	uvLen := pitch * (d.height / 2)
	ySlice := make([]byte, yLen)
	uvSlice := make([]byte, uvLen)
	readMem(scan0, unsafe.Pointer(&ySlice[0]), yLen)
	readMem(scan0+uintptr(yLen), unsafe.Pointer(&uvSlice[0]), uvLen)
	err := d.rend.UploadNV12Strided(ySlice, pitch, uvSlice, pitch, d.width, d.height)
	if locked {
		// Unlock2D requires the IMF2DBuffer interface; re-QI briefly.
		if b2d, hr := comQI(buf, &iidIMF2DBuffer); hr >= 0 && b2d != 0 {
			comCall(b2d, 4)
			comRelease(b2d)
		}
	} else {
		comCall(buf, 4)
	}
	if err != nil {
		return nil, err
	}
	d.path = "mf-" + d.codec + "-cpu"
	return &decoderapi.DecodedFrame{
		Width: d.width, Height: d.height, TexW: d.width, TexH: d.height,
		FrameID: frameID, PtsUs: ptsUs, IsGPU: false, DecodeMs: decodeMs,
	}, nil
}

// FlushAndReset flushes the MFT pipeline after a broken reference chain.
func (d *MFDecoder) FlushAndReset() error {
	if d.mft == 0 {
		return nil
	}
	// Discard frames that were already drained from the MFT but not yet
	// returned to the caller (e.g. left in pendingOut after an error).
	for _, f := range d.pendingOut {
		if f != nil && f.Release != nil {
			f.Release()
		}
	}
	d.pendingOut = nil
	d.ptsToFrame = nil
	comCallHR(d.mft, 23, mfMsgCommandFlush, 0)
	comCallHR(d.mft, 23, mfMsgStartOfStream, 0)
	return nil
}

// Close releases all COM objects.
func (d *MFDecoder) Close() error {
	for i := range d.pool {
		comRelease(d.pool[i].srvUV)
		comRelease(d.pool[i].srvY)
		comRelease(d.pool[i].tex)
	}
	d.pool = nil
	if d.mft != 0 {
		comCallHR(d.mft, 23, mfMsgEndOfStream, 0)
	}
	comRelease(d.outType)
	comRelease(d.mgr)
	comRelease(d.mft)
	d.mft, d.mgr, d.outType = 0, 0, 0
	return nil
}

// copyNative writes b into native address dst.
func copyNative(dst uintptr, b []byte) {
	if len(b) == 0 {
		return
	}
	procRtlMoveMemory.Call(dst, uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)))
}
