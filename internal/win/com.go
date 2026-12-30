//go:build windows

// Package win implements the Windows receiver platform layer using only the Go
// standard library: raw COM calls through syscall.SyscallN, Win32 windowing,
// D3D11 rendering, Media Foundation MFT decoding and the FFmpeg pipe decoder.
package win

import (
	"fmt"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

// GUID re-exports syscall.GUID for convenience.
type GUID = syscall.GUID

// guidFromStr parses "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx".
func guidFromStr(s string) GUID {
	h := func(t string) uint64 {
		v, _ := strconv.ParseUint(t, 16, 64)
		return v
	}
	p := strings.Split(s, "-")
	if len(p) != 5 {
		panic("bad guid: " + s)
	}
	return GUID{
		Data1: uint32(h(p[0])),
		Data2: uint16(h(p[1])),
		Data3: uint16(h(p[2])),
		Data4: [8]byte{
			byte(h(p[3][0:2])), byte(h(p[3][2:4])),
			byte(h(p[4][0:2])), byte(h(p[4][2:4])), byte(h(p[4][4:6])), byte(h(p[4][6:8])),
			byte(h(p[4][8:10])), byte(h(p[4][10:12])),
		},
	}
}

func guidPtr(g *GUID) uintptr { return uintptr(unsafe.Pointer(g)) }

// HRESULT helpers.
func hrFailed(r uintptr) bool { return int32(r) < 0 }
func hrOf(r uintptr) int32    { return int32(r) }

var (
	ole32       = syscall.NewLazyDLL("ole32.dll")
	kernel32    = syscall.NewLazyDLL("kernel32.dll")
	user32      = syscall.NewLazyDLL("user32.dll")
	gdi32       = syscall.NewLazyDLL("gdi32.dll")
	d3d11       = syscall.NewLazyDLL("d3d11.dll")
	dxgi        = syscall.NewLazyDLL("dxgi.dll")
	mfplat      = syscall.NewLazyDLL("mfplat.dll")
	d3dcompiler = syscall.NewLazyDLL("d3dcompiler_47.dll")

	procCoInitializeEx       = ole32.NewProc("CoInitializeEx")
	procCoUninitialize       = ole32.NewProc("CoUninitialize")
	procCoCreateInstance     = ole32.NewProc("CoCreateInstance")
	procCoTaskMemFree        = ole32.NewProc("CoTaskMemFree")
	procCoTaskMemAlloc       = ole32.NewProc("CoTaskMemAlloc")
	procGetModuleHandleW     = kernel32.NewProc("GetModuleHandleW")
	procGetCurrentProcessId  = kernel32.NewProc("GetCurrentProcessId")
	procProcessIdToSessionId = kernel32.NewProc("ProcessIdToSessionId")
	procWaitForSingleObject  = kernel32.NewProc("WaitForSingleObject")
	procCloseHandle          = kernel32.NewProc("CloseHandle")
	procLoadLibraryW         = kernel32.NewProc("LoadLibraryW")
	procFreeLibrary          = kernel32.NewProc("FreeLibrary")
	procGetProcAddress       = kernel32.NewProc("GetProcAddress")
)

const (
	coinitApartmentThreaded = 0x2
	coinitMultithreaded     = 0x0
	clsctxAll               = 0x17
	clsctxInprocServer      = 0x1
)

// coInitialize initializes COM on the current (already locked) OS thread.
func coInitialize(sta bool) int32 {
	flag := uintptr(coinitMultithreaded)
	if sta {
		flag = coinitApartmentThreaded
	}
	r, _, _ := procCoInitializeEx.Call(0, flag)
	// S_OK, S_FALSE (already initialized) and RPC_E_CHANGED_MODE are all usable.
	return int32(r)
}

func coUninitialize() { procCoUninitialize.Call() }

func coCreateInstance(clsid *GUID, iid *GUID) (uintptr, int32) {
	var out uintptr
	r, _, _ := procCoCreateInstance.Call(guidPtr(clsid), 0, clsctxAll, guidPtr(iid), uintptr(unsafe.Pointer(&out)))
	return out, int32(r)
}

func coTaskMemFree(p uintptr) {
	if p != 0 {
		procCoTaskMemFree.Call(p)
	}
}

var procRtlMoveMemory = syscall.NewLazyDLL("kernel32.dll").NewProc("RtlMoveMemory")

// readMem copies n bytes from native address src into Go memory at dstPtr.
// Passing dstPtr (a uintptr of a Go variable) via SyscallN avoids uintptr->Pointer
// conversions so go vet (unsafeptr) stays clean on pure-Go COM code.
func readMem(src uintptr, dstPtr unsafe.Pointer, n int) {
	procRtlMoveMemory.Call(uintptr(dstPtr), src, uintptr(n))
}

// comCall invokes vtable slot on a COM object pointer.
// The first argument passed to SyscallN is the object pointer itself.
//
//go:uintptrescapes
func comCall(obj uintptr, slot int, args ...uintptr) uintptr {
	var vtbl, fn uintptr
	readMem(obj, unsafe.Pointer(&vtbl), 8)
	readMem(vtbl+uintptr(slot)*8, unsafe.Pointer(&fn), 8)
	r1, _, _ := syscall.SyscallN(fn, append([]uintptr{obj}, args...)...)
	return r1
}

// comCallHR is comCall returning an HRESULT.
//
//go:uintptrescapes
func comCallHR(obj uintptr, slot int, args ...uintptr) int32 {
	return int32(comCall(obj, slot, args...))
}

func comAddRef(obj uintptr) uint32 {
	if obj == 0 {
		return 0
	}
	return uint32(comCall(obj, 1))
}

func comRelease(obj uintptr) {
	if obj == 0 {
		return
	}
	comCall(obj, 2)
}

// comQI calls QueryInterface and returns the interface pointer and HRESULT.
//
//go:uintptrescapes
func comQI(obj uintptr, iid *GUID) (uintptr, int32) {
	var out uintptr
	hr := comCallHR(obj, 0, guidPtr(iid), uintptr(unsafe.Pointer(&out)))
	return out, hr
}

// comSetUINT32 calls IMFAttributes::SetUINT32 (slot 21).
//
//go:uintptrescapes
func comSetUINT32(obj uintptr, key *GUID, v uint32) int32 {
	return comCallHR(obj, 21, guidPtr(key), uintptr(v))
}

// comSetUINT64 calls IMFAttributes::SetUINT64 (slot 22).
//
//go:uintptrescapes
func comSetUINT64(obj uintptr, key *GUID, v uint64) int32 {
	return comCallHR(obj, 22, guidPtr(key), uintptr(v))
}

// comSetGUID calls IMFAttributes::SetGUID (slot 24).
//
//go:uintptrescapes
func comSetGUID(obj uintptr, key *GUID, val *GUID) int32 {
	return comCallHR(obj, 24, guidPtr(key), guidPtr(val))
}

// comGetUINT32 calls IMFAttributes::GetUINT32 (slot 7).
//
//go:uintptrescapes
func comGetUINT32(obj uintptr, key *GUID) (uint32, int32) {
	var v uint32
	hr := comCallHR(obj, 7, guidPtr(key), uintptr(unsafe.Pointer(&v)))
	return v, hr
}

// comGetGUID calls IMFAttributes::GetGUID (slot 10).
//
//go:uintptrescapes
func comGetGUID(obj uintptr, key *GUID) (GUID, int32) {
	var g GUID
	hr := comCallHR(obj, 10, guidPtr(key), uintptr(unsafe.Pointer(&g)))
	return g, hr
}

// comGetUINT64 calls IMFAttributes::GetUINT64 (slot 8).
//
//go:uintptrescapes
func comGetUINT64(obj uintptr, key *GUID) (uint64, int32) {
	var v uint64
	hr := comCallHR(obj, 8, guidPtr(key), uintptr(unsafe.Pointer(&v)))
	return v, hr
}

func keepAlive(xs ...any) { runtime.KeepAlive(xs) }

func hresultErr(what string, hr int32) error {
	return fmt.Errorf("%s failed: hr=0x%08x", what, uint32(hr))
}

// procFromDLL resolves a function address from a lazily loaded DLL.
func procFromDLL(dll *syscall.LazyDLL, name string) (uintptr, error) {
	if err := dll.Load(); err != nil {
		return 0, fmt.Errorf("load %s: %w", dll.Name, err)
	}
	p := dll.NewProc(name)
	if err := p.Find(); err != nil {
		return 0, fmt.Errorf("find %s in %s: %w", name, dll.Name, err)
	}
	return p.Addr(), nil
}

// loadLibrary loads a DLL by name and returns its handle.
func loadLibrary(name string) (uintptr, error) {
	p, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	h, _, _ := procLoadLibraryW.Call(uintptr(unsafe.Pointer(p)))
	if h == 0 {
		return 0, fmt.Errorf("LoadLibrary(%s) failed", name)
	}
	return h, nil
}

// getProcAddress resolves a symbol from a module handle.
func getProcAddress(mod uintptr, name string) (uintptr, error) {
	p, err := syscall.BytePtrFromString(name)
	if err != nil {
		return 0, err
	}
	a, _, _ := procGetProcAddress.Call(mod, uintptr(unsafe.Pointer(p)))
	if a == 0 {
		return 0, fmt.Errorf("GetProcAddress(%s) failed", name)
	}
	return a, nil
}
