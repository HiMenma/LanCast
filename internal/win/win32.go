//go:build windows

package win

import (
	"fmt"
	"syscall"
	"unsafe"
)

var (
	procSetProcessDpiAwarenessContext = user32.NewProc("SetProcessDpiAwarenessContext")
	procGetDpiForWindow               = user32.NewProc("GetDpiForWindow")
	procGetSystemMetrics              = user32.NewProc("GetSystemMetrics")
	procEnumDisplayMonitors           = user32.NewProc("EnumDisplayMonitors")
	procGetMonitorInfoW               = user32.NewProc("GetMonitorInfoW")
	procRegisterClassExW              = user32.NewProc("RegisterClassExW")
	procCreateWindowExW               = user32.NewProc("CreateWindowExW")
	procDefWindowProcW                = user32.NewProc("DefWindowProcW")
	procShowWindow                    = user32.NewProc("ShowWindow")
	procUpdateWindow                  = user32.NewProc("UpdateWindow")
	procPeekMessageW                  = user32.NewProc("PeekMessageW")
	procTranslateMessage              = user32.NewProc("TranslateMessage")
	procDispatchMessageW              = user32.NewProc("DispatchMessageW")
	procPostQuitMessage               = user32.NewProc("PostQuitMessage")
	procPostMessageW                  = user32.NewProc("PostMessageW")
	procDestroyWindow                 = user32.NewProc("DestroyWindow")
	procSetWindowPos                  = user32.NewProc("SetWindowPos")
	procGetClientRect                 = user32.NewProc("GetClientRect")
	procGetWindowRect                 = user32.NewProc("GetWindowRect")
	procSetForegroundWindow           = user32.NewProc("SetForegroundWindow")
	procSetFocus                      = user32.NewProc("SetFocus")
	procLoadCursorW                   = user32.NewProc("LoadCursorW")
	procDwmGetWindowAttribute         = syscall.NewLazyDLL("dwmapi.dll").NewProc("DwmGetWindowAttribute")
	procMonitorFromWindow             = user32.NewProc("MonitorFromWindow")
	procGetWindowLongPtrW             = user32.NewProc("GetWindowLongPtrW")
	procSetWindowLongPtrW             = user32.NewProc("SetWindowLongPtrW")
)

const (
	wsPopup                  = 0x80000000
	wsVisible                = 0x10000000
	wsOverlappedWindow       = 0x00cf0000
	wsExTopmost              = 0x00000008
	wsExToolWindow           = 0x00000080
	wmDestroy                = 0x0002
	wmClose                  = 0x0010
	wmPaint                  = 0x000F
	wmKeyDown                = 0x0100
	wmSysKeyDown             = 0x0104
	wmHotkey                 = 0x0312
	wmApp                    = 0x8000
	swShow                   = 5
	swHide                   = 0
	swpNoZOrder              = 0x0004
	swpNoActivate            = 0x0010
	swpShowWindow            = 0x0040
	swpFrameChanged          = 0x0020
	pmRemove                 = 0x0001
	vkEscape                 = 0x1B
	vkF11                    = 0x7A
	csVRedraw                = 0x0001
	csHRedraw                = 0x0002
	idcArrow                 = 32512
	monitorInfoFPrimary      = 1
	dwmwaExtendedFrameBounds = 9
)

type RECT struct {
	Left, Top, Right, Bottom int32
}

func (r RECT) W() int { return int(r.Right - r.Left) }
func (r RECT) H() int { return int(r.Bottom - r.Top) }

type POINT struct {
	X, Y int32
}

type MONITORINFO struct {
	CbSize    uint32
	RcMonitor RECT
	RcWork    RECT
	DwFlags   uint32
}

type WNDCLASSEXW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type MSG struct {
	Hwnd    uintptr
	Message uint32
	_       uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      POINT
}

// MonitorInfo describes one active display in physical pixels (PMv2).
type MonitorInfo struct {
	Index   int
	Rect    RECT
	Work    RECT
	Primary bool
	DPI     uint32
}

// SetPerMonitorV2DPI makes the process DPI aware before any window is created.
func SetPerMonitorV2DPI() bool {
	// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
	r, _, _ := procSetProcessDpiAwarenessContext.Call(^uintptr(3))
	return r != 0
}

// GetDpiForWindow returns the effective DPI of a window.
func GetDpiForWindow(hwnd uintptr) uint32 {
	r, _, _ := procGetDpiForWindow.Call(hwnd)
	return uint32(r)
}

var enumMonitorsResult []MonitorInfo
var enumMonitorsCallback = syscall.NewCallback(func(hmon uintptr, hdc uintptr, rect uintptr, data uintptr) uintptr {
	mi := MONITORINFO{CbSize: uint32(unsafe.Sizeof(MONITORINFO{}))}
	r, _, _ := procGetMonitorInfoW.Call(hmon, uintptr(unsafe.Pointer(&mi)))
	if r == 0 {
		return 1
	}
	info := MonitorInfo{
		Rect:    mi.RcMonitor,
		Work:    mi.RcWork,
		Primary: mi.DwFlags&monitorInfoFPrimary != 0,
	}
	// GetDpiForMonitor lives in shcore.dll.
	if shcore := syscall.NewLazyDLL("shcore.dll"); shcore.Load() == nil {
		if p := shcore.NewProc("GetDpiForMonitor"); p.Find() == nil {
			var dx, dy uint32
			hr, _, _ := p.Call(hmon, 0, uintptr(unsafe.Pointer(&dx)), uintptr(unsafe.Pointer(&dy)))
			if int32(hr) >= 0 {
				info.DPI = dx
			}
		}
	}
	enumMonitorsResult = append(enumMonitorsResult, info)
	return 1
})

// EnumMonitors lists active monitors in physical pixels.
func EnumMonitors() []MonitorInfo {
	enumMonitorsResult = nil
	procEnumDisplayMonitors.Call(0, 0, enumMonitorsCallback, 0)
	res := enumMonitorsResult
	for i := range res {
		res[i].Index = i
	}
	return res
}

// SessionID returns the Windows Terminal Services session id of this process.
func SessionID() int {
	pid, _, _ := procGetCurrentProcessId.Call()
	var sid uint32
	r, _, _ := procProcessIdToSessionId.Call(pid, uintptr(unsafe.Pointer(&sid)))
	if r == 0 {
		return -1
	}
	return int(sid)
}

// GetClientRectSize returns the client area size of hwnd.
func GetClientRectSize(hwnd uintptr) (int, int) {
	var rc RECT
	procGetClientRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
	return rc.W(), rc.H()
}

// GetWindowRectSize returns the window rect (possibly extended frame bounds).
func GetWindowRectSize(hwnd uintptr) RECT {
	var rc RECT
	procGetWindowRect.Call(hwnd, uintptr(unsafe.Pointer(&rc)))
	return rc
}

// Window is a Win32 top-level window.
type Window struct {
	Hwnd      uintptr
	OnKeyDown func(vk uint32)
	OnClose   func()
	OnPaint   func()
	// HideOnClose hides the window on WM_CLOSE instead of destroying it
	// (used by the GUI kernel's display window between sessions).
	HideOnClose bool
	closed      bool
	className   string
}

var (
	windowRegistry  = map[uintptr]*Window{}
	wndProcCallback = syscall.NewCallback(wndProc)
)

func wndProc(hwnd uintptr, msg uint32, wparam, lparam uintptr) uintptr {
	if w, ok := windowRegistry[hwnd]; ok {
		switch msg {
		case wmKeyDown, wmSysKeyDown:
			if w.OnKeyDown != nil {
				w.OnKeyDown(uint32(wparam))
			}
			return 0
		case wmClose:
			if w.HideOnClose {
				if w.OnClose != nil {
					w.OnClose()
				}
				procShowWindow.Call(hwnd, swHide)
				return 0
			}
			w.closed = true
			if w.OnClose != nil {
				w.OnClose()
			}
			procDestroyWindow.Call(hwnd)
			return 0
		case wmDestroy:
			delete(windowRegistry, hwnd)
			procPostQuitMessage.Call(0)
			return 0
		case wmPaint:
			if w.OnPaint != nil {
				w.OnPaint()
			}
			// Fall through to DefWindowProc so the update region is validated.
		}
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, uintptr(msg), wparam, lparam)
	return r
}

// CreateWindow creates a top-level window. If fullscreen is true it is a
// borderless popup covering rect; otherwise a normal overlapped window.
func CreateWindow(title string, rect RECT, fullscreen bool, topmost bool) (*Window, error) {
	hinst, _, _ := procGetModuleHandleW.Call(0)
	className := "LanCastReceiverWindow"
	cn, _ := syscall.UTF16PtrFromString(className)
	tn, _ := syscall.UTF16PtrFromString(title)
	cursor, _, _ := procLoadCursorW.Call(0, idcArrow)
	wc := WNDCLASSEXW{
		CbSize:        uint32(unsafe.Sizeof(WNDCLASSEXW{})),
		Style:         csHRedraw | csVRedraw,
		LpfnWndProc:   wndProcCallback,
		HInstance:     hinst,
		HCursor:       cursor,
		LpszClassName: cn,
	}
	atom, _, _ := procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))
	if atom == 0 {
		// Class may already be registered (ERROR_CLASS_ALREADY_EXISTS); continue.
	}
	var style uintptr = wsPopup | wsVisible
	var exStyle uintptr
	if topmost {
		exStyle |= wsExTopmost
	}
	if !fullscreen {
		style = wsOverlappedWindow | wsVisible
	}
	hwnd, _, _ := procCreateWindowExW.Call(
		exStyle, uintptr(unsafe.Pointer(cn)), uintptr(unsafe.Pointer(tn)), style,
		uintptr(rect.Left), uintptr(rect.Top), uintptr(rect.W()), uintptr(rect.H()),
		0, 0, hinst, 0,
	)
	if hwnd == 0 {
		return nil, fmt.Errorf("CreateWindowExW failed")
	}
	w := &Window{Hwnd: hwnd, className: className}
	windowRegistry[hwnd] = w
	return w, nil
}

// Show shows the window and brings it to front.
func (w *Window) Show() {
	procShowWindow.Call(w.Hwnd, swShow)
	procUpdateWindow.Call(w.Hwnd)
	procSetForegroundWindow.Call(w.Hwnd)
	procSetFocus.Call(w.Hwnd)
}

// SetBounds moves/resizes the window.
func (w *Window) SetBounds(rect RECT, topmost bool) {
	var hwndInsert uintptr = 0
	if topmost {
		hwndInsert = ^uintptr(0) // HWND_TOPMOST
	}
	procSetWindowPos.Call(w.Hwnd, hwndInsert, uintptr(rect.Left), uintptr(rect.Top), uintptr(rect.W()), uintptr(rect.H()), swpNoActivate|swpShowWindow)
}

// Hide hides the window.
func (w *Window) Hide() { procShowWindow.Call(w.Hwnd, swHide) }

// Destroy destroys the window.
func (w *Window) Destroy() {
	if w.Hwnd != 0 {
		procDestroyWindow.Call(w.Hwnd)
	}
}

// Closed reports whether WM_CLOSE was received.
func (w *Window) Closed() bool { return w.closed }

// PumpMessages dispatches all pending messages without blocking.
func PumpMessages() {
	var msg MSG
	for {
		r, _, _ := procPeekMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0, pmRemove)
		if r == 0 {
			return
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&msg)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&msg)))
	}
}

// WaitForObject waits for a Win32 handle with a timeout in milliseconds.
func WaitForObject(h uintptr, timeoutMs uint32) uint32 {
	r, _, _ := procWaitForSingleObject.Call(h, uintptr(timeoutMs))
	return uint32(r)
}

// CloseHandle closes a kernel handle.
func CloseHandle(h uintptr) {
	if h != 0 {
		procCloseHandle.Call(h)
	}
}
