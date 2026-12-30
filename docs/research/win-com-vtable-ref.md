# Windows COM / D3D11 / Media Foundation 纯 Go 调用精确参考（程序解析 mingw-w64 官方头文件生成）

> 本文由 Python 脚本直接扫描 mingw-w64 完整头文件的**扁平 `typedef struct IFooVtbl { ... } IFooVtbl;`** 生成：槽位号已包含 `IUnknown` 与所有父接口方法（mingw 的 `Vtbl` 结构体本身就把继承方法按顺序平铺列出），并经脚本检查连续无跳号 + 手工锚点断言（如 `IMFTransform::ProcessOutput` 槽位=25）。结构体偏移按 Windows x64 ABI 对齐规则计算。
> 生成日期：2026-12-30。源：`mingw-w64/mingw-w64` master `mingw-w64-headers/include/`。

## 0. 真机 COM 实测验证（2026-12-30 在 `win-ai` 上用本表槽位号实测）

在 `win-ai` 编译运行探针，**严格按下表槽位号**做 `GetDelegateForFunctionPointer(vtbl[slot])` 调用真实 COM 对象，结果全部符合预期：
- `IMFTransform` 槽位 **13** = `GetInputAvailableType`、槽位 **14** = `GetOutputAvailableType`；`IMFAttributes`（被 `IMFMediaType` 继承）槽位 **10** = `GetGUID`、槽位 **2** = `Release`。
- `CoCreateInstance(CLSID_CMSH264DecoderMFT = 62ce7e72-4c71-4d20-b15d-452831a87d9d, IID_IMFTransform)` 成功（`hr=0`）；`GetInputAvailableType(0, idx)`：idx 0 返回 subtype `34363248-0000-0010-8000-00aa00389b71`（H.264 Annex B），idx 1 返回 `3f40f4f0-...`（`MFVideoFormat_H264_ES`），idx 2 返回 `0xc00d36b9`（`MF_E_NO_MORE_TYPES`）。**在未 `SetInputType` 前调用 `GetOutputAvailableType` 返回 `0xc00d6d60`（`MF_E_TRANSFORM_TYPE_NOT_SET`）——实证「必须先 `SetInputType` 再 `GetOutputAvailableType`/`SetOutputType`」顺序铁律。**
- 顺带用正确 GUID 复核了 HEVC 在 `win-ai` 的可用性：`MFVideoFormat_HEVC` 的正确 GUID 是 **`43564548-0000-0010-8000-00aa00389b71`**（FourCC `FCC('HEVC')` 的小端 `Data1` 是 `0x43564548`，**不是** `43455648`！后者对应 `'HVEC'` 是错误的）。用正确 GUID 调 `MFTEnumEx`（flags=0/4/0x3f）仍全部 `count=0`；直接 `CoCreateInstance` 官方 HEVC MFT `CLSID_MSH265DecoderMFT`（**注意官方常量名没有 C：是 `MSH265` 不是 `CMSH265`**）返回 **`0x80040154`（`REGDB_E_CLASSNOTREG` 类未注册）**。铁证确认 `win-ai` 系统里对 Menma 没有可用的 MF HEVC 解码 MFT（Store 包只注册给 WsiAccount）。

---

## 1. 纯 Go `syscall.SyscallN` 调用铁律（必读）

- 本机已实测验证 Go 1.27 标准库在 `GOOS=windows GOARCH=amd64` 下自带：
  - `syscall.SyscallN(p uintptr, args ...uintptr) (r1, r2 uintptr, err Errno)`
  - `syscall.NewLazyDLL(name)` / `dll.NewProc(name)` / `proc.Addr()`
  - `syscall.GUID`（字段 `Data1 uint32, Data2 uint16, Data3 uint16, Data4 [8]byte`，`unsafe.Sizeof == 16`）
  所以**不需要任何第三方 Go 包**就能调全部 COM/Win32 API。
- COM 方法调用：
  - `obj` 是接口指针（`uintptr`，首字段即 `lpVtbl`）。读 `lpVtbl`：`vtbl := *(*uintptr)(unsafe.Pointer(obj))`。
  - 读方法地址：`fn := *(*uintptr)(unsafe.Pointer(vtbl + uintptr(slot)*8))`。
  - 调用：`r1, _, _ := syscall.SyscallN(fn, obj, arg1, arg2, ...)`（**第一个实参必须是接口指针 `obj` 本身**）。
  - 下表 `argN` 列出的参数是**不含 `This`** 的参数；传给 `SyscallN` 的总参数个数 = `len(表中参数) + 1`。
  - `r1` 判 HRESULT 失败：`int32(r1) < 0`（**必须转 int32**！`r1` 是 uint64，64 位下负 HRESULT 的高位可能是零扩展也可能是全 1，转 `int32` 只看低 32 位最稳）。返回 void 的方法忽略返回值。
- **按值浮点参数大坑（表中标 `⚠️FLOAT_BYVAL` 的方法）**：
  - Windows x64 ABI 下**按值传递的 `float`/`double` 参数放在 XMM 寄存器**，而 `syscall.SyscallN` 只放整数寄存器（RCX/RDX/R8/R9）与整数栈槽！直接把 `math.Float64bits(v)` 传进 `SyscallN` **函数收不到正确值**。
  - 典型例子：`IMFAttributes::SetDouble`（槽位 23）第二个参数是 `double` → **不要用 SyscallN 调 SetDouble**！改用指针参数的方法 **`IMFAttributes::SetItem`（槽位 18）** 传 `PROPVARIANT`（`vt=VT_R8=5`，double 位模式 `math.Float64bits` 写在 offset 8 的 uint64 里）。
- **结构体按值传参规则（Windows x64）**：只有大小恰好为 **1、2、4、8 字节** 的 struct 才按值放进整数寄存器；**其他大小（包括 16 字节 `GUID`）的 struct 按值参数在底层都传指向它的指针**。因此像 `MFTEnumEx(GUID guidCategory, ...)` 这种 C 声明写 `GUID`（不带 `*`）的第一个参数，Go 里同样传 `uintptr(unsafe.Pointer(&catGuid))` 指针即可。
- **Go 内存安全**：
  - 临时 `[]byte` 传指针给同步调用：`var p uintptr; if len(b)>0 { p = uintptr(unsafe.Pointer(&b[0])) }`，调用后立即 `runtime.KeepAlive(b)`。
  - 传给 MFT `ProcessInput` 且会被异步持有的输入 buffer：**用 `MFCreateMemoryBuffer` 让 MF 自己分配内存，`Lock`→拷贝→`Unlock`→`SetCurrentLength`**（见第 6 节代码），不要把 Go 堆上的 `[]byte` 包成 `MFCreateMediaBufferWrapper` 交给异步解码器。
  - `syscall.UTF16PtrFromString(s)` 返回的 `*uint16` 用局部变量接住，调用后 `runtime.KeepAlive`。
- **线程模型**：窗口消息循环 + D3D11 渲染 goroutine 开头 `runtime.LockOSThread()` 并 `CoInitializeEx(nil, 2)`（STA），永不 unlock 直到退出；MFT 解码 goroutine `runtime.LockOSThread()` + `CoInitializeEx(nil, 0)`（MTA）。D3D11 Device 通过 `QueryInterface(IID_ID3D10Multithread)` 调 `SetMultithreadProtected(true)` 开启多线程保护。
- **DLL 与函数名核对（我们踩过把 `shcore.dll` 函数写成 `user32.dll` 导致崩溃的坑）**：
  - `user32.dll`：`CreateWindowExW`, `DefWindowProcW`, `PeekMessageW`, `GetMessageW`, `TranslateMessage`, `DispatchMessageW`, `PostQuitMessage`, `ShowWindow`, `UpdateWindow`, `SetWindowPos`, `GetClientRect`, `GetWindowRect`, `DestroyWindow`, `RegisterClassExW`, `GetModuleHandleW`（在 `kernel32.dll`！）, `SetProcessDpiAwarenessContext`, `GetDpiForWindow`, `GetSystemMetrics`, `EnumDisplayMonitors`, `GetMonitorInfoW`, `SetCursorPos`, `GetCursorPos`, `SetFocus`, `SetForegroundWindow`, `LoadCursorW`。
  - **`shcore.dll`**：`GetDpiForMonitor`（不在 user32！）。`GetDpiForWindow` 在 `user32.dll`。
  - `kernel32.dll`：`GetModuleHandleW`, `CloseHandle`, `WaitForSingleObject`, `CreateEventW`, `LocalAlloc`, `LocalFree`, `VirtualAlloc`, `VirtualFree`, `LoadLibraryW`（Go 直接用 `syscall.NewLazyDLL` 更省事）。
  - `ole32.dll`：`CoInitializeEx`, `CoUninitialize`, `CoCreateInstance`, `CoTaskMemFree`。
  - `mfplat.dll`：`MFStartup`, `MFShutdown`, `MFTEnumEx`, `MFCreateMediaType`, `MFCreateSample`, `MFCreateMemoryBuffer`, `MFCreateAlignedMemoryBuffer`, `MFCreateDXGIDeviceManager`, `MFCreateAttributes`, `MFGetService`。
  - `d3d11.dll`：`D3D11CreateDevice`。`dxgi.dll`：`CreateDXGIFactory1`, `CreateDXGIFactory2`。`d3dcompiler_47.dll`：`D3DCompile`。

## 2. GUID 表

### 2.1 接口 IID 与解码器 CLSID / 媒体类型 GUID

| 名称 | GUID 字符串 |
|---|---|
| `CLSID_CMSH264DecoderMFT` | `62ce7e72-4c71-4d20-b15d-452831a87d9d` |
| `CLSID_MSH264DecoderMFT` | `62ce7e72-4c71-4d20-b15d-452831a87d9d` |
| `CLSID_MSH265DecoderMFT` | `420a51a3-d605-430c-b4fc-45274fa6c562` |
| `CODECAPI_AVDecVideoAcceleration_H264` | `f7db8a2f-4f48-4ee8-ae31-8b6ebe558ae2` |
| `CODECAPI_AVDecVideoMaxCodedHeight` | `7262a16a-d2dc-4e75-9ba8-65c0c6d32b13` |
| `CODECAPI_AVDecVideoMaxCodedWidth` | `5ae557b8-77af-41f5-9fa6-4db2fe1d4bca` |
| `CODECAPI_AVLowLatencyMode` | `9c27891a-ed7a-40e1-88e8-b22727a024ee` |
| `IID_AsyncIUnknown` | `000e0000-0000-0000-c000-000000000046` |
| `IID_IClassFactory` | `00000001-0000-0000-c000-000000000046` |
| `IID_ICodecAPI` | `901db4c7-31ce-41a2-85dc-8fa0bf41b8da` |
| `IID_ID3D10Asynchronous` | `9b7e4c0d-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10BlendState` | `edad8d19-8a35-4d6d-8566-2ea276cde161` |
| `IID_ID3D10Blob` | `8ba5fb08-5195-40e2-ac58-0d989c3a0102` |
| `IID_ID3D10Buffer` | `9b7e4c02-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Counter` | `9b7e4c11-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10DepthStencilState` | `2b4b1cc8-a4ad-41f8-8322-ca86fc3ec675` |
| `IID_ID3D10DepthStencilView` | `9b7e4c09-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Device` | `9b7e4c0f-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10DeviceChild` | `9b7e4c00-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10GeometryShader` | `6316be88-54cd-4040-ab44-20461bc81f68` |
| `IID_ID3D10InputLayout` | `9b7e4c0b-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Multithread` | `9b7e4e00-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10PixelShader` | `4968b601-9d00-4cde-8346-8e7f675819b6` |
| `IID_ID3D10Predicate` | `9b7e4c10-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Query` | `9b7e4c0e-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10RasterizerState` | `a2a07292-89af-4345-be2e-c53d9fbb6e9f` |
| `IID_ID3D10RenderTargetView` | `9b7e4c08-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Resource` | `9b7e4c01-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10SamplerState` | `9b7e4c0c-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10ShaderResourceView` | `9b7e4c07-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Texture1D` | `9b7e4c03-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Texture2D` | `9b7e4c04-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10Texture3D` | `9b7e4c05-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10VertexShader` | `9b7e4c0a-342c-4106-a19f-4f2704f689f0` |
| `IID_ID3D10View` | `c902b03f-60a7-49ba-9936-2a3ab37a7e33` |
| `IID_ID3D11Asynchronous` | `4b35d0cd-1e15-4258-9c98-1b1333f6dd3b` |
| `IID_ID3D11AuthenticatedChannel` | `3015a308-dcbd-47aa-a747-192486d14d4a` |
| `IID_ID3D11BlendState` | `75b68faa-347d-4159-8f45-a0640f01cd9a` |
| `IID_ID3D11Buffer` | `48570b85-d1ee-4fcd-a250-eb350722b037` |
| `IID_ID3D11ClassInstance` | `a6cd7faa-b0b7-4a2f-9436-8662a65797cb` |
| `IID_ID3D11ClassLinkage` | `ddf57cba-9543-46e4-a12b-f207a0fe7fed` |
| `IID_ID3D11CommandList` | `a24bc4d1-769e-43f7-8013-98ff566c18e2` |
| `IID_ID3D11ComputeShader` | `4f5b196e-c2bd-495e-bd01-1fded38e4969` |
| `IID_ID3D11Counter` | `6e8c49fb-a371-4770-b440-29086022b741` |
| `IID_ID3D11CryptoSession` | `9b32f9ad-bdcc-40a6-a39d-d5c865845720` |
| `IID_ID3D11DepthStencilState` | `03823efb-8d8f-4e1c-9aa2-f64bb2cbfdf1` |
| `IID_ID3D11DepthStencilView` | `9fdac92a-1876-48c3-afad-25b94f84a9b6` |
| `IID_ID3D11Device` | `db6f6ddb-ac77-4e88-8253-819df9bbf140` |
| `IID_ID3D11DeviceChild` | `1841e5c8-16b0-489b-bcc8-44cfb0d5deae` |
| `IID_ID3D11DeviceContext` | `c0bfa96c-e089-44fb-8eaf-26f8796190da` |
| `IID_ID3D11DomainShader` | `f582c508-0f36-490c-9977-31eece268cfa` |
| `IID_ID3D11GeometryShader` | `38325b96-effb-4022-ba02-2e795b70275c` |
| `IID_ID3D11HullShader` | `8e5c6061-628a-4c8e-8264-bbe45cb3d5dd` |
| `IID_ID3D11InputLayout` | `e4819ddc-4cf0-4025-bd26-5de82a3e07b7` |
| `IID_ID3D11PixelShader` | `ea82e40d-51dc-4f33-93d4-db7c9125ae8c` |
| `IID_ID3D11Predicate` | `9eb576dd-9f77-4d86-81aa-8bab5fe490e2` |
| `IID_ID3D11Query` | `d6c00747-87b7-425e-b84d-44d108560afd` |
| `IID_ID3D11RasterizerState` | `9bb4ab81-ab1a-4d8f-b506-fc04200b6ee7` |
| `IID_ID3D11RenderTargetView` | `dfdba067-0b8d-4865-875b-d7b4516cc164` |
| `IID_ID3D11Resource` | `dc8e63f3-d12b-4952-b47b-5e45026a862d` |
| `IID_ID3D11SamplerState` | `da6fea51-564c-4487-9810-f0d0f9b4e3a5` |
| `IID_ID3D11ShaderResourceView` | `b0e06fe0-8192-4e1a-b1ca-36d7414710b2` |
| `IID_ID3D11Texture1D` | `f8fb5c27-c6b3-4f75-a4c8-439af2ef564c` |
| `IID_ID3D11Texture2D` | `6f15aaf2-d208-4e89-9ab4-489535d34f9c` |
| `IID_ID3D11Texture3D` | `037e866e-f56d-4357-a8af-9dabbe6e250e` |
| `IID_ID3D11UnorderedAccessView` | `28acf509-7f5c-48f6-8611-f316010a6380` |
| `IID_ID3D11VertexShader` | `3b301d64-d678-4289-8897-22f8928b72f3` |
| `IID_ID3D11VideoContext` | `61f21c45-3c0e-4a74-9cea-67100d9ad5e4` |
| `IID_ID3D11VideoDecoder` | `3c9c5b51-995d-48d1-9b8d-fa5caeded65c` |
| `IID_ID3D11VideoDecoderOutputView` | `c2931aea-2a85-4f20-860f-fba1fd256e18` |
| `IID_ID3D11VideoDevice` | `10ec4d5b-975a-4689-b9e4-d0aac30fe333` |
| `IID_ID3D11VideoProcessor` | `1d7b0652-185f-41c6-85ce-0c5be3d4ae6c` |
| `IID_ID3D11VideoProcessorEnumerator` | `31627037-53ab-4200-9061-05faa9ab45f9` |
| `IID_ID3D11VideoProcessorInputView` | `11ec5a5f-51dc-4945-ab34-6e8c21300ea5` |
| `IID_ID3D11VideoProcessorOutputView` | `a048285e-25a9-4527-bd93-d68b68c44254` |
| `IID_ID3D11View` | `839d1216-bb2e-412b-b7f4-a9dbebe08ed1` |
| `IID_ID3DDestructionNotifier` | `a06eb39a-50da-425b-8c31-4eecd6c270f3` |
| `IID_IDXGIAdapter` | `2411e7e1-12ac-4ccf-bd14-9798e8534dc0` |
| `IID_IDXGIAdapter1` | `29038f61-3839-4626-91fd-086879011a05` |
| `IID_IDXGIAdapter2` | `0aa1ae0a-fa0e-4b84-8644-e05ff8e5acb5` |
| `IID_IDXGIDecodeSwapChain` | `2633066b-4514-4c7a-8fd8-12ea98059d18` |
| `IID_IDXGIDevice` | `54ec77fa-1377-44e6-8c32-88fd5f44c84c` |
| `IID_IDXGIDevice1` | `77db970f-6276-48ba-ba28-070143b4392c` |
| `IID_IDXGIDevice2` | `05008617-fbfd-4051-a790-144884b4f6a9` |
| `IID_IDXGIDevice3` | `6007896c-3244-4afd-bf18-a6d3beda5023` |
| `IID_IDXGIDevice4` | `95b4f95f-d8da-4ca4-9ee6-3b76d5968a10` |
| `IID_IDXGIDeviceSubObject` | `3d3e0379-f9de-4d58-bb6c-18d62992f1a6` |
| `IID_IDXGIDisplayControl` | `ea9dbf1a-c88e-4486-854a-98aa0138f30c` |
| `IID_IDXGIFactory` | `7b7166ec-21c7-44ae-b21a-c9ae321ae369` |
| `IID_IDXGIFactory1` | `770aae78-f26f-4dba-a829-253c83d1b387` |
| `IID_IDXGIFactory2` | `50c83a1c-e072-4c48-87b0-3630fa36a6d0` |
| `IID_IDXGIFactory3` | `25483823-cd46-4c7d-86ca-47aa95b837bd` |
| `IID_IDXGIFactory5` | `7632e1f5-ee65-4dca-87fd-84cd75f8838d` |
| `IID_IDXGIFactoryMedia` | `41e7d1f2-a591-4f7b-a2e5-fa9c843e1c12` |
| `IID_IDXGIKeyedMutex` | `9d8e1289-d7b3-465f-8126-250e349af85d` |
| `IID_IDXGIObject` | `aec22fb8-76f3-4639-9be0-28eb43a67a2e` |
| `IID_IDXGIOutput` | `ae02eedb-c735-4690-8d52-5a8dc20213aa` |
| `IID_IDXGIOutput1` | `00cddea8-939b-4b83-a340-a685226666cc` |
| `IID_IDXGIOutput2` | `595e39d1-2724-4663-99b1-da969de28364` |
| `IID_IDXGIOutput3` | `8a6bb301-7e7e-41f4-a8e0-5b32f7f99b18` |
| `IID_IDXGIOutput5` | `80a07424-ab52-42eb-833c-0c42fd282d98` |
| `IID_IDXGIOutputDuplication` | `191cfac3-a341-470d-b26e-a864f428319c` |
| `IID_IDXGIResource` | `035f3ab4-482e-4e50-b41f-8a7f8bd8960b` |
| `IID_IDXGIResource1` | `30961379-4609-4a41-998e-54fe567ee0c1` |
| `IID_IDXGISurface` | `cafcb56c-6ac3-4889-bf47-9e23bbd260ec` |
| `IID_IDXGISurface1` | `4ae63092-6327-4c1b-80ae-bfe12ea32b86` |
| `IID_IDXGISurface2` | `aba496dd-b617-4cb8-a866-bc44d7eb1fa2` |
| `IID_IDXGISwapChain` | `310d36a0-d2e7-4c0a-aa04-6a9d23b8886a` |
| `IID_IDXGISwapChain1` | `790a45f7-0d42-4876-983a-0a55cfe6f4aa` |
| `IID_IDXGISwapChain2` | `a8be2ac4-199f-4946-b331-79599fb98de7` |
| `IID_IDXGISwapChain4` | `3d585d5a-bd4a-489e-b1f4-3dbcb6452ffb` |
| `IID_IDXGISwapChainMedia` | `dd95b90b-f05f-4f6a-bd65-25bfb264bd84` |
| `IID_IEnumSTATPROPSETSTG` | `0000013b-0000-0000-c000-000000000046` |
| `IID_IEnumSTATPROPSTG` | `00000139-0000-0000-c000-000000000046` |
| `IID_IMF2DBuffer` | `7dc9d5f9-9ed9-44ec-9bbf-0600bb589fbb` |
| `IID_IMF2DBuffer2` | `33ae5ea6-4316-436f-8ddd-d73d22f829ec` |
| `IID_IMFActivate` | `7fee9e9a-4a89-47a6-899c-b6a53a70fb67` |
| `IID_IMFAsyncCallback` | `a27003cf-2354-4f2a-8d6a-ab7cff15437e` |
| `IID_IMFAsyncCallbackLogging` | `c7a4dca1-f5f0-47b6-b92b-bf0106d25791` |
| `IID_IMFAsyncResult` | `ac6b7889-0740-4d51-8619-905994a55cc6` |
| `IID_IMFAttributes` | `2cd2d921-c447-44a7-a13c-4adabfc247e3` |
| `IID_IMFAudioMediaType` | `26a0adc3-ce26-4672-9304-69552edd3faf` |
| `IID_IMFAudioStreamVolume` | `76b1bbdb-4ec8-4f36-b106-70a9316df593` |
| `IID_IMFByteStream` | `ad4c1b00-4bf7-422f-9175-756693d9130d` |
| `IID_IMFByteStreamBuffering` | `6d66d782-1d4f-4db7-8c63-cb8c77f1ef5e` |
| `IID_IMFByteStreamProxyClassFactory` | `a6b43f84-5c0a-42e8-a44d-b1857a76992f` |
| `IID_IMFClock` | `2eb1e945-18b8-4139-9b1a-d5d584818530` |
| `IID_IMFClockStateSink` | `f6696e82-74f7-4f3d-a178-8a5e09c3659f` |
| `IID_IMFCollection` | `5bc8a76b-869a-46a3-9b03-fa218a66aebe` |
| `IID_IMFDXGIBuffer` | `e7174cfa-1c9e-48b1-8866-626226bfc258` |
| `IID_IMFDXGIDeviceManager` | `eb533d5d-2db6-40f8-97a9-494692014f07` |
| `IID_IMFFinalizableMediaSink` | `eaecb74a-9a50-42ce-9541-6a7f57aa4ad7` |
| `IID_IMFGetService` | `fa993888-4383-415a-a930-dd472a8cf6f7` |
| `IID_IMFMediaBuffer` | `045fa593-8799-42b8-bc8d-8968c6453507` |
| `IID_IMFMediaEvent` | `df598932-f10c-4e39-bba2-c308f101daa3` |
| `IID_IMFMediaEventGenerator` | `2cd0bd52-bcd5-4b89-b62c-eadc0c031e7d` |
| `IID_IMFMediaEventQueue` | `36f846fc-2256-48b6-b58e-e2b638316581` |
| `IID_IMFMediaSession` | `90377834-21d0-4dee-8214-ba2e3e6c1127` |
| `IID_IMFMediaSink` | `6ef2a660-47c0-4666-b13d-cbb717f2fa2c` |
| `IID_IMFMediaSinkPreroll` | `5dfd4b2a-7674-4110-a4e6-8a68fd5f3688` |
| `IID_IMFMediaSource` | `279a808d-aec7-40c8-9c6b-a6b492c78a66` |
| `IID_IMFMediaSourceEx` | `3c9b2eb9-86d5-4514-a394-f56664f9f0d8` |
| `IID_IMFMediaStream` | `d182108f-4ec6-443f-aa42-a71106ec825f` |
| `IID_IMFMediaType` | `44ae0fa8-ea31-4109-8d2e-4cae4997c555` |
| `IID_IMFMediaTypeHandler` | `e93dcf6c-4b07-4e1e-8123-aa16ed6eadf5` |
| `IID_IMFMetadata` | `f88cfb8c-ef16-4991-b450-cb8c69e51704` |
| `IID_IMFMetadataProvider` | `56181d2d-e221-4adb-b1c8-3cee6a53f76f` |
| `IID_IMFMuxStreamAttributesManager` | `ce8bd576-e440-43b3-be34-1e53f565f7e8` |
| `IID_IMFMuxStreamMediaTypeManager` | `505a2c72-42f7-4690-aeab-8f513d0ffdb8` |
| `IID_IMFMuxStreamSampleManager` | `74abbc19-b1cc-4e41-bb8b-9d9b86a8f6ca` |
| `IID_IMFPluginControl` | `5c6c44bf-1db6-435b-9249-e8cd10fdec96` |
| `IID_IMFPluginControl2` | `c6982083-3ddc-45cb-af5e-0f7a8ce4de77` |
| `IID_IMFPresentationClock` | `868ce85c-8ea9-4f55-ab82-b009a910a805` |
| `IID_IMFPresentationDescriptor` | `03cb2711-24d7-4db6-a17f-f3a7a479a536` |
| `IID_IMFPresentationTimeSource` | `7ff12cce-f76f-41c2-863b-1666c8e5e139` |
| `IID_IMFRateControl` | `88ddcd21-03c3-4275-91ed-55ee3929328f` |
| `IID_IMFRateSupport` | `0a9ccdbc-d797-4563-9667-94ec5d79292d` |
| `IID_IMFRemoteAsyncCallback` | `a27003d0-2354-4f2a-8d6a-ab7cff15437e` |
| `IID_IMFSample` | `c40a00f2-b93a-4d80-ae8c-5a1c634f58e4` |
| `IID_IMFSampleGrabberSinkCallback` | `8c7b80bf-ee42-4b59-b1df-55668e1bdca8` |
| `IID_IMFSampleOutputStream` | `8feed468-6f7e-440d-869a-49bdd283ad0d` |
| `IID_IMFShutdown` | `97ec2ea4-0e42-4937-97ac-9d6d328824e1` |
| `IID_IMFSimpleAudioVolume` | `089edf13-cf71-4338-8d13-9e569dbdc319` |
| `IID_IMFSourceResolver` | `fbe5a32d-a497-4b61-bb85-97b1a848a6e3` |
| `IID_IMFStreamDescriptor` | `56c03d9c-9dbb-45f5-ab4b-d80f47c05938` |
| `IID_IMFStreamSink` | `0a97b3cf-8e7c-4a3d-8f8c-0c843dc247fb` |
| `IID_IMFTimer` | `e56e4cbd-8f70-49d8-a0f8-edb3d6ab9bf2` |
| `IID_IMFTopoLoader` | `de9a6157-f660-4643-b56a-df9f7998c7cd` |
| `IID_IMFTopology` | `83cf873a-f6da-4bc8-823f-bacfd55dc433` |
| `IID_IMFTopologyNode` | `83cf873a-f6da-4bc8-823f-bacfd55dc430` |
| `IID_IMFTransform` | `bf94c121-5b05-4e6f-8000-ba598961414d` |
| `IID_IMFVideoMediaType` | `b99f381f-a8f9-47a2-a5af-ca3a225a3890` |
| `IID_IMFVideoProcessorControl` | `a3f675d5-6119-4f7f-a100-1d8b280f0efb` |
| `IID_IMFVideoProcessorControl2` | `bde633d3-e1dc-4a7f-a693-bbae399c4a20` |
| `IID_IMFVideoProcessorControl3` | `2424b3f2-eb23-40f1-91aa-74bddeea0883` |
| `IID_IMFVideoRendererEffectControl` | `604d33d7-cf23-41d5-8224-5bbbb1a87475` |
| `IID_IMFVideoSampleAllocator` | `86cbc910-e533-4751-8e3b-f19b5b806a03` |
| `IID_IMFVideoSampleAllocatorCallback` | `992388b4-3372-4f67-8b6f-c84c071f4751` |
| `IID_IMFVideoSampleAllocatorEx` | `545b3a48-3283-4f62-866f-a62d8f598f9f` |
| `IID_IMFVideoSampleAllocatorNotify` | `a792cdbe-c374-4e89-8335-278e7b9956a4` |
| `IID_IMFVideoSampleAllocatorNotifyEx` | `3978aa1a-6d5b-4b7f-a340-90899189ae34` |
| `IID_IPropertySetStorage` | `0000013a-0000-0000-c000-000000000046` |
| `IID_IPropertyStorage` | `00000138-0000-0000-c000-000000000046` |
| `IID_IUnknown` | `00000000-0000-0000-c000-000000000046` |
| `IID_IWMColorConvProps` | `e6a49e22-c099-421d-aad3-c061fb4ae85b` |
| `IID_IWMValidate` | `cee3def2-3808-414d-be66-fafd472210bc` |
| `MFMediaType_Video` | `73646976-0000-0010-8000-00aa00389b71` |
| `MFT_CATEGORY_VIDEO_DECODER` | `d6c02d4b-6833-45b4-971a-05a4b04bab91` |
| `MFVideoFormat_H264` | `34363248-0000-0010-8000-00aa00389b71` |
| `MFVideoFormat_HEVC` | `43564548-0000-0010-8000-00aa00389b71` |
| `MFVideoFormat_HEVC_ES` | `53564548-0000-0010-8000-00aa00389b71` |
| `MFVideoFormat_NV12` | `3231564e-0000-0010-8000-00aa00389b71` |
| `MF_MT_FRAME_RATE` | `c459a2e8-3d2c-4e44-b132-fee5156c7bb0` |
| `MF_MT_FRAME_SIZE` | `1652c33d-d6b2-4012-b834-72030849a37d` |
| `MF_MT_INTERLACE_MODE` | `e2724bb8-e676-4806-b4b2-a8d6efb44ccd` |
| `MF_MT_MAJOR_TYPE` | `48eba18e-f8c9-4687-bf11-0a74c9f96a8f` |
| `MF_MT_PIXEL_ASPECT_RATIO` | `c6376a1e-8d0a-4027-be45-6d9a0ad39bb6` |
| `MF_MT_SUBTYPE` | `f7e34c9a-42e8-4714-b74b-cb29d72c35e5` |
| `MF_SA_D3D11_AWARE` | `206b4fc8-fcf9-4c51-afe3-9764369e33a0` |
| `MF_SA_D3D11_BINDFLAGS` | `eacf97ad-065c-4408-bee3-fdcbfd128be2` |
| `MF_TRANSFORM_ASYNC_UNLOCK` | `e5666d6b-3422-4eb6-a421-da7db1f8e207` |

Go 辅助函数（`ParseGUID` 与常用 GUID 直接初始化）：

```go
func guidFromStr(s string) syscall.GUID {
    h := func(t string) uint64 { v, _ := strconv.ParseUint(t, 16, 64); return v }
    p := strings.Split(s, "-")
    return syscall.GUID{
        Data1: uint32(h(p[0])), Data2: uint16(h(p[1])), Data3: uint16(h(p[2])),
        Data4: [8]byte{byte(h(p[3][0:2])), byte(h(p[3][2:4])), byte(h(p[4][0:2])), byte(h(p[4][2:4])),
            byte(h(p[4][4:6])), byte(h(p[4][6:8])), byte(h(p[4][8:10])), byte(h(p[4][10:12]))},
    }
}
// 初始化一次后取地址传入（REFGUID/REFIID 本质是 const GUID*）：
// var iidITransform = guidFromStr("bf94c121-5b05-4e6f-8000-ba598961414d")
// 传参：uintptr(unsafe.Pointer(&iidITransform))
```

## 3. 常量数值表

### D3D11 / DXGI / SwapChain / Present / 纹理

| 常量 | 值（十进制） | 16 进制 | 来源文件 |
|---|---:|---:|---|
| `D3D11_SDK_VERSION` | 7 | `0x7` | `d3d11.h` |
| `D3D11_CREATE_DEVICE_BGRA_SUPPORT` | 32 | `0x20` | `d3d11.h` |
| `D3D11_CREATE_DEVICE_DEBUG` | 2 | `0x2` | `d3d11.h` |
| `D3D11_CREATE_DEVICE_SINGLETHREADED` | 1 | `0x1` | `d3d11.h` |
| `D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST` | 4 | `0x4` | `d3dcommon.h` |
| `D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP` | 5 | `0x5` | `d3dcommon.h` |
| `D3D11_USAGE_DEFAULT` | 0 | `0x0` | `d3d11.h` |
| `D3D11_USAGE_IMMUTABLE` | 1 | `0x1` | `d3d11.h` |
| `D3D11_USAGE_DYNAMIC` | 2 | `0x2` | `d3d11.h` |
| `D3D11_USAGE_STAGING` | 3 | `0x3` | `d3d11.h` |
| `D3D11_BIND_VERTEX_BUFFER` | 1 | `0x1` | `d3d11.h` |
| `D3D11_BIND_INDEX_BUFFER` | 2 | `0x2` | `d3d11.h` |
| `D3D11_BIND_SHADER_RESOURCE` | 8 | `0x8` | `d3d11.h` |
| `D3D11_BIND_RENDER_TARGET` | 32 | `0x20` | `d3d11.h` |
| `D3D11_BIND_DECODER` | 512 | `0x200` | `d3d11.h` |
| `D3D11_CPU_ACCESS_WRITE` | 65536 | `0x10000` | `d3d11.h` |
| `D3D11_CPU_ACCESS_READ` | 131072 | `0x20000` | `d3d11.h` |
| `D3D11_MAP_READ` | 1 | `0x1` | `d3d11.h` |
| `D3D11_MAP_WRITE` | 2 | `0x2` | `d3d11.h` |
| `D3D11_MAP_WRITE_DISCARD` | 4 | `0x4` | `d3d11.h` |
| `D3D11_SRV_DIMENSION_TEXTURE2D` | 4 | `0x4` | `d3dcommon.h` |
| `D3D11_SRV_DIMENSION_TEXTURE2DARRAY` | 5 | `0x5` | `d3dcommon.h` |
| `D3D11_FILTER_MIN_MAG_MIP_LINEAR` | 21 | `0x15` | `d3d11.h` |
| `D3D11_FILTER_MIN_MAG_MIP_POINT` | 0 | `0x0` | `d3d11.h` |
| `D3D11_TEXTURE_ADDRESS_CLAMP` | 3 | `0x3` | `d3d11.h` |
| `D3D11_TEXTURE_ADDRESS_WRAP` | 1 | `0x1` | `d3d11.h` |
| `D3D11_FILL_SOLID` | 3 | `0x3` | `d3d11.h` |
| `D3D11_CULL_NONE` | 1 | `0x1` | `d3d11.h` |
| `D3D_DRIVER_TYPE_UNKNOWN` | 0 | `0x0` | `d3dcommon.h` |
| `D3D_DRIVER_TYPE_HARDWARE` | 1 | `0x1` | `d3dcommon.h` |
| `D3D_FEATURE_LEVEL_11_0` | 45056 | `0xb000` | `d3dcommon.h` |
| `D3D_FEATURE_LEVEL_11_1` | 45312 | `0xb100` | `d3dcommon.h` |
| `D3D_FEATURE_LEVEL_10_1` | 41216 | `0xa100` | `d3dcommon.h` |
| `D3D_FEATURE_LEVEL_10_0` | 40960 | `0xa000` | `d3dcommon.h` |
| `DXGI_FORMAT_UNKNOWN` | 0 | `0x0` | `dxgiformat.h` |
| `DXGI_FORMAT_R8_UNORM` | 61 | `0x3d` | `dxgiformat.h` |
| `DXGI_FORMAT_R8G8_UNORM` | 49 | `0x31` | `dxgiformat.h` |
| `DXGI_FORMAT_NV12` | 103 | `0x67` | `dxgiformat.h` |
| `DXGI_FORMAT_P010` | 104 | `0x68` | `dxgiformat.h` |
| `DXGI_FORMAT_B8G8R8A8_UNORM` | 87 | `0x57` | `dxgiformat.h` |
| `DXGI_FORMAT_R8G8B8A8_UNORM` | 28 | `0x1c` | `dxgiformat.h` |
| `DXGI_FORMAT_B8G8R8A8_UNORM_SRGB` | 91 | `0x5b` | `dxgiformat.h` |
| `DXGI_FORMAT_R16G16B16A16_FLOAT` | 10 | `0xa` | `dxgiformat.h` |
| `DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL` | 3 | `0x3` | `dxgi.h` |
| `DXGI_SWAP_EFFECT_FLIP_DISCARD` | 4 | `0x4` | `dxgi.h` |
| `DXGI_SWAP_EFFECT_DISCARD` | 0 | `0x0` | `dxgi.h` |
| `DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT` | 64 | `0x40` | `dxgi.h` |
| `DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING` | 2048 | `0x800` | `dxgi.h` |
| `DXGI_SWAP_CHAIN_FLAG_GDI_COMPATIBLE` | 4 | `0x4` | `dxgi.h` |
| `DXGI_USAGE_RENDER_TARGET_OUTPUT` | 32 | `0x20` | `dxgi.h` |
| `DXGI_USAGE_SHADER_INPUT` | 16 | `0x10` | `dxgi.h` |
| `DXGI_USAGE_BACK_BUFFER` | 64 | `0x40` | `dxgi.h` |
| `DXGI_USAGE_SHARED` | 128 | `0x80` | `dxgi.h` |
| `DXGI_PRESENT_ALLOW_TEARING` | 512 | `0x200` | `dxgi.h` |
| `DXGI_PRESENT_DO_NOT_WAIT` | 8 | `0x8` | `dxgi.h` |
| `DXGI_MWA_NO_WINDOW_CHANGES` | 1 | `0x1` | `dxgi.h` |
| `DXGI_MWA_NO_ALT_ENTER` | 2 | `0x2` | `dxgi.h` |
| `DXGI_MWA_NO_PRINT_SCREEN` | 4 | `0x4` | `dxgi.h` |
| `DXGI_ALPHA_MODE_UNSPECIFIED` | 0 | `0x0` | `dxgi1_2.h` |
| `DXGI_MODE_SCALING_UNSPECIFIED` | 0 | `0x0` | `dxgitype.h` |

### Media Foundation MFT / 属性 / 消息 / Stream 标志 / COM

| 常量 | 值（十进制） | 16 进制 | 来源文件 |
|---|---:|---:|---|
| `MF_VERSION` | 131184 | `0x20070` | `mfapi.h` |
| `MFSTARTUP_FULL` | 0 | `0x0` | `mfapi.h` |
| `MFSTARTUP_LITE` | 1 | `0x1` | `mfapi.h` |
| `MFSTARTUP_NOSOCKET` | 1 | `0x1` | `mfapi.h` |
| `MFT_ENUM_FLAG_SYNCMFT` | 1 | `0x1` | `mfapi.h` |
| `MFT_ENUM_FLAG_ASYNCMFT` | 2 | `0x2` | `mfapi.h` |
| `MFT_ENUM_FLAG_HARDWARE` | 4 | `0x4` | `mfapi.h` |
| `MFT_ENUM_FLAG_FIELDOFUSE` | 8 | `0x8` | `mfapi.h` |
| `MFT_ENUM_FLAG_LOCALMFT` | 16 | `0x10` | `mfapi.h` |
| `MFT_ENUM_FLAG_ALL` | 63 | `0x3f` | `mfapi.h` |
| `MFT_MESSAGE_COMMAND_FLUSH` | 0 | `0x0` | `mftransform.h` |
| `MFT_MESSAGE_COMMAND_DRAIN` | 1 | `0x1` | `mftransform.h` |
| `MFT_MESSAGE_SET_D3D_MANAGER` | 2 | `0x2` | `mftransform.h` |
| `MFT_MESSAGE_DROP_SAMPLES` | 3 | `0x3` | `mftransform.h` |
| `MFT_MESSAGE_COMMAND_TICK` | 4 | `0x4` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_BEGIN_STREAMING` | 268435456 | `0x10000000` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_END_STREAMING` | 268435457 | `0x10000001` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_END_OF_STREAM` | 268435458 | `0x10000002` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_START_OF_STREAM` | 268435459 | `0x10000003` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_RELEASE_RESOURCES` | 268435460 | `0x10000004` | `mftransform.h` |
| `MFT_MESSAGE_NOTIFY_REACQUIRE_RESOURCES` | 268435461 | `0x10000005` | `mftransform.h` |
| `MFT_INPUT_STREAM_WHOLE_SAMPLES` | 1 | `0x1` | `mftransform.h` |
| `MFT_INPUT_STREAM_SINGLE_SAMPLE_PER_BUFFER` | 2 | `0x2` | `mftransform.h` |
| `MFT_INPUT_STREAM_FIXED_SAMPLE_SIZE` | 4 | `0x4` | `mftransform.h` |
| `MFT_OUTPUT_STREAM_WHOLE_SAMPLES` | 1 | `0x1` | `mftransform.h` |
| `MFT_OUTPUT_STREAM_SINGLE_SAMPLE_PER_BUFFER` | 2 | `0x2` | `mftransform.h` |
| `MFT_OUTPUT_STREAM_FIXED_SAMPLE_SIZE` | 4 | `0x4` | `mftransform.h` |
| `MFT_OUTPUT_STREAM_PROVIDES_SAMPLES` | 256 | `0x100` | `mftransform.h` |
| `MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES` | 512 | `0x200` | `mftransform.h` |
| `MFT_PROCESS_OUTPUT_DISCARD_WHEN_NO_BUFFER` | 1 | `0x1` | `mftransform.h` |
| `MFT_OUTPUT_DATA_BUFFER_INCOMPLETE` | 16777216 | `0x1000000` | `mftransform.h` |
| `MFT_OUTPUT_DATA_BUFFER_FORMAT_CHANGE` | 256 | `0x100` | `mftransform.h` |
| `MFT_OUTPUT_DATA_BUFFER_STREAM_END` | 512 | `0x200` | `mftransform.h` |
| `MFT_OUTPUT_DATA_BUFFER_NO_SAMPLE` | 768 | `0x300` | `mftransform.h` |
| `MF_TRANSFORM_ASYNC_UNLOCK` | 这是 GUID 属性键（见下方 GUID 补充行），不是数值 HRESULT | — | `mfapi.h` |
| `MFVideoInterlace_Progressive` | 2 | `0x2` | `mfobjects.h` |
| `MFVideoInterlace_Unknown` | 0 | `0x0` | `mfobjects.h` |
| `CLSCTX_INPROC_SERVER` | 1 | `0x1` | `wtypesbase.h` |
| `CLSCTX_LOCAL_SERVER` | 4 | `0x4` | `wtypesbase.h` |
| `CLSCTX_ALL` | 23 | `0x17` | `combaseapi.h`（已在 win-ai 实测 CoCreateInstance 传 0x17 成功） |
| `COINIT_MULTITHREADED` | 0 | `0x0` | `wtypes.h/objbase.h` |
| `COINIT_APARTMENTTHREADED` | 2 | `0x2` | `wtypes.h/objbase.h` |
| `VT_EMPTY` | 0 | `0x0` | `wtypes.h/objbase.h` |
| `VT_I2` | 2 | `0x2` | `wtypes.h/objbase.h` |
| `VT_UI2` | 18 | `0x12` | `wtypes.h/objbase.h` |
| `VT_I4` | 3 | `0x3` | `wtypes.h/objbase.h` |
| `VT_UI4` | 19 | `0x13` | `wtypes.h/objbase.h` |
| `VT_R8` | 5 | `0x5` | `wtypes.h/objbase.h` |
| `VT_BOOL` | 11 | `0xb` | `wtypes.h/objbase.h` |
| `VT_UNKNOWN` | 13 | `0xd` | `wtypes.h/objbase.h` |
| `VT_UI8` | 21 | `0x15` | `wtypes.h/objbase.h` |

### HRESULT / 错误码

| 常量 | 值（十进制） | 16 进制 | 来源文件 |
|---|---:|---:|---|
| `S_OK` | 0 | `0x0` | `winerror.h` |
| `S_FALSE` | 1 | `0x1` | `winerror.h` |
| `E_NOINTERFACE` | 2147500034 | `0x80004002` | `winerror.h` |
| `E_POINTER` | 2147500035 | `0x80004003` | `winerror.h` |
| `E_FAIL` | 2147500037 | `0x80004005` | `winerror.h` |
| `E_INVALIDARG` | 2147942487 | `0x80070057` | `winerror.h` |
| `E_NOTIMPL` | 2147500033 | `0x80004001` | `winerror.h` |
| `E_OUTOFMEMORY` | 2147942414 | `0x8007000e` | `winerror.h` |
| `MF_E_TRANSFORM_NEED_MORE_INPUT` | 3222105458 | `0xc00d6d72` | `mferror.h` |
| `MF_E_TRANSFORM_STREAM_CHANGE` | 3222105441 | `0xc00d6d61` | `mferror.h` |
| `MF_E_TRANSFORM_TYPE_NOT_SET` | 3222105440 | `0xc00d6d60` | `mferror.h` |
| `MF_E_TRANSFORM_CANNOT_CHANGE_MEDIATYPE_WHILE_PROCESSING` | 3222105460 | `0xc00d6d74` | `mferror.h` |
| `MF_E_NOTACCEPTING` | 3222091445 | `0xc00d36b5` | `mferror.h` |
| `MF_E_INVALIDMEDIATYPE` | 3222091444 | `0xc00d36b4` | `mferror.h` |
| `MF_E_INVALIDSTREAMNUMBER` | 3222091443 | `0xc00d36b3` | `mferror.h` |
| `MF_E_NO_MORE_TYPES` | 3222091449 | `0xc00d36b9` | `mferror.h` |
| `MF_E_NO_SAMPLE_DURATION` | 3222091465 | `0xc00d36c9` | `mferror.h` |
| `MF_E_NO_SAMPLE_TIMESTAMP` | 3222091464 | `0xc00d36c8` | `mferror.h` |
| `MF_E_DXGI_DEVICE_NOT_INITIALIZED` | 2147749888 | `0x80041000` | `mfapi.h` |
| `MF_E_DXGI_NEW_VIDEO_DEVICE` | 2147749889 | `0x80041001` | `mfapi.h` |
| `MF_E_DXGI_VIDEO_DEVICE_LOCKED` | 2147749890 | `0x80041002` | `mfapi.h` |
| `MF_E_TRANSFORM_ASYNC_LOCKED` | 3222105463 | `0xc00d6d77` | `mferror.h` |
| `MF_E_ATTRIBUTENOTFOUND` | 3222091494 | `0xc00d36e6` | `mferror.h` |

### Win32 窗口 / 消息 / DPI

| 常量 | 值（十进制） | 16 进制 | 来源文件 |
|---|---:|---:|---|
| `WS_POPUP` | 2147483648 | `0x80000000` | `winuser.h` |
| `WS_VISIBLE` | 268435456 | `0x10000000` | `winuser.h` |
| `WS_OVERLAPPEDWINDOW` | 13565952 | `0xcf0000` | `winuser.h` |
| `WS_CLIPSIBLINGS` | 67108864 | `0x4000000` | `winuser.h` |
| `WS_CLIPCHILDREN` | 33554432 | `0x2000000` | `winuser.h` |
| `WS_EX_TOPMOST` | 8 | `0x8` | `winuser.h` |
| `WS_EX_TOOLWINDOW` | 128 | `0x80` | `winuser.h` |
| `WM_DESTROY` | 2 | `0x2` | `winuser.h` |
| `WM_CLOSE` | 16 | `0x10` | `winuser.h` |
| `WM_PAINT` | 15 | `0xf` | `winuser.h` |
| `WM_SIZE` | 5 | `0x5` | `winuser.h` |
| `WM_KEYDOWN` | 256 | `0x100` | `winuser.h` |
| `WM_KEYUP` | 257 | `0x101` | `winuser.h` |
| `WM_SYSKEYDOWN` | 260 | `0x104` | `winuser.h` |
| `WM_DPICHANGED` | 736 | `0x2e0` | `winuser.h` |
| `WM_SETFOCUS` | 7 | `0x7` | `winuser.h` |
| `WM_MOUSEMOVE` | 512 | `0x200` | `winuser.h` |
| `CS_HREDRAW` | 2 | `0x2` | `winuser.h` |
| `CS_VREDRAW` | 1 | `0x1` | `winuser.h` |
| `CS_OWNDC` | 32 | `0x20` | `winuser.h` |
| `SW_SHOW` | 5 | `0x5` | `winuser.h` |
| `SW_SHOWNORMAL` | 1 | `0x1` | `winuser.h` |
| `SW_HIDE` | 0 | `0x0` | `winuser.h` |
| `VK_ESCAPE` | 27 | `0x1b` | `winuser.h` |
| `VK_RETURN` | 13 | `0xd` | `winuser.h` |
| `VK_F11` | 122 | `0x7a` | `winuser.h` |
| `SWP_NOZORDER` | 4 | `0x4` | `winuser.h` |
| `SWP_NOACTIVATE` | 16 | `0x10` | `winuser.h` |
| `SWP_SHOWWINDOW` | 64 | `0x40` | `winuser.h` |
| `SWP_FRAMECHANGED` | 32 | `0x20` | `winuser.h` |
| `MONITORINFOF_PRIMARY` | 1 | `0x1` | `winuser.h` |
| `WAIT_OBJECT_0` | 0 | `0x0` | `wtypes.h/objbase.h` |
| `WAIT_TIMEOUT` | 258 | `0x102` | `winerror.h` |
| `INFINITE` | 4294967295 | `0xffffffff` | `winbase.h` |
| `TRUE` | 1 | `0x1` | `wtypes.h/objbase.h` |
| `FALSE` | 0 | `0x0` | `wtypes.h/objbase.h` |

指针常量补充（Go 写法）：`DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2` = `uintptr(0) - 4`（已在 `win-ai` 实测成功）；`DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE` = `uintptr(0) - 3`；`HWND_TOPMOST` = `uintptr(0) - 1`；`HWND_NOTOPMOST` = `uintptr(0) - 2`。`SetProcessDpiAwarenessContext` 在 `user32.dll`。

## 4. C 结构体 x64 字段偏移与 sizeof

Go struct 按相同字段顺序声明对应固定宽度类型后，可用 `unsafe.Offsetof` 和 `unsafe.Sizeof` 直接对照下表断言。

### `GUID` — `sizeof` = **16** 字节（来源 winnt.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Data1` | 0 |
| `Data2` | 4 |
| `Data3` | 6 |
| `Data4` | 8 |

### `MFT_REGISTER_TYPE_INFO` — `sizeof` = **32** 字节（来源 mfapi.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `guidMajorType` | 0 |
| `guidSubtype` | 16 |

### `MFT_INPUT_STREAM_INFO` — `sizeof` = **24** 字节（来源 mftransform.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `hnsMaxLatency` | 0 |
| `dwFlags` | 8 |
| `cbSize` | 12 |
| `cbMaxLookahead` | 16 |
| `cbAlignment` | 20 |

### `MFT_OUTPUT_STREAM_INFO` — `sizeof` = **12** 字节（来源 mftransform.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `dwFlags` | 0 |
| `cbSize` | 4 |
| `cbAlignment` | 8 |

### `MFT_OUTPUT_DATA_BUFFER` — `sizeof` = **32** 字节（来源 mftransform.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `dwStreamID` | 0 |
| `pSample` | 8 |
| `dwStatus` | 16 |
| `pEvents` | 24 |

### `D3D11_TEXTURE2D_DESC` — `sizeof` = **44** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Width` | 0 |
| `Height` | 4 |
| `MipLevels` | 8 |
| `ArraySize` | 12 |
| `Format` | 16 |
| `SampleDesc` | 20 |
| `Usage` | 28 |
| `BindFlags` | 32 |
| `CPUAccessFlags` | 36 |
| `MiscFlags` | 40 |

### `D3D11_BUFFER_DESC` — `sizeof` = **24** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `ByteWidth` | 0 |
| `Usage` | 4 |
| `BindFlags` | 8 |
| `CPUAccessFlags` | 12 |
| `MiscFlags` | 16 |
| `StructureByteStride` | 20 |

### `D3D11_SUBRESOURCE_DATA` — `sizeof` = **16** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `pSysMem` | 0 |
| `SysMemPitch` | 8 |
| `SysMemSlicePitch` | 12 |

### `D3D11_BOX` — `sizeof` = **24** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `left` | 0 |
| `top` | 4 |
| `front` | 8 |
| `right` | 12 |
| `bottom` | 16 |
| `back` | 20 |

### `D3D11_MAPPED_SUBRESOURCE` — `sizeof` = **16** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `pData` | 0 |
| `RowPitch` | 8 |
| `DepthPitch` | 12 |

### `D3D11_VIEWPORT` — `sizeof` = **24** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `TopLeftX` | 0 |
| `TopLeftY` | 4 |
| `Width` | 8 |
| `Height` | 12 |
| `MinDepth` | 16 |
| `MaxDepth` | 20 |

### `D3D11_RASTERIZER_DESC` — `sizeof` = **40** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `FillMode` | 0 |
| `CullMode` | 4 |
| `FrontCounterClockwise` | 8 |
| `DepthBias` | 12 |
| `DepthBiasClamp` | 16 |
| `SlopeScaledDepthBias` | 20 |
| `DepthClipEnable` | 24 |
| `ScissorEnable` | 28 |
| `MultisampleEnable` | 32 |
| `AntialiasedLineEnable` | 36 |

### `D3D11_SHADER_RESOURCE_VIEW_DESC` — `sizeof` = **24** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Format` | 0 |
| `ViewDimension` | 4 |
| `u` | 8 |

`Texture2D` 视图成员的绝对偏移（相对结构体首地址）：`MostDetailedMip` = **8**、`MipLevels` = **12**（NV12 Y 平面 SRV 建法：`Format=DXGI_FORMAT_R8_UNORM(61), ViewDimension=D3D11_SRV_DIMENSION_TEXTURE2D(4), Texture2D.MostDetailedMip=0, Texture2D.MipLevels=1`，其余字节填 0；UV 平面把 Format 换成 `DXGI_FORMAT_R8G8_UNORM(49)` 再建一个 SRV 指向同一 NV12 纹理即可，D3D11 会自动映射到 plane 1）。


### `D3D11_SAMPLER_DESC` — `sizeof` = **52** 字节（来源 d3d11.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Filter` | 0 |
| `AddressU` | 4 |
| `AddressV` | 8 |
| `AddressW` | 12 |
| `MipLODBias` | 16 |
| `MaxAnisotropy` | 20 |
| `ComparisonFunc` | 24 |
| `BorderColor` | 28 |
| `MinLOD` | 44 |
| `MaxLOD` | 48 |

### `DXGI_SWAP_CHAIN_DESC1` — `sizeof` = **48** 字节（来源 dxgi1_2.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Width` | 0 |
| `Height` | 4 |
| `Format` | 8 |
| `Stereo` | 12 |
| `SampleDesc` | 16 |
| `BufferUsage` | 24 |
| `BufferCount` | 28 |
| `Scaling` | 32 |
| `SwapEffect` | 36 |
| `AlphaMode` | 40 |
| `Flags` | 44 |

### `DXGI_MODE_DESC1` — `sizeof` = **32** 字节（来源 dxgi1_2.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `Width` | 0 |
| `Height` | 4 |
| `RefreshRate` | 8 |
| `Format` | 16 |
| `ScanlineOrdering` | 20 |
| `Scaling` | 24 |
| `Stereo` | 28 |

### `RECT` — `sizeof` = **16** 字节（来源 windef.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `left` | 0 |
| `top` | 4 |
| `right` | 8 |
| `bottom` | 12 |

### `MONITORINFO` — `sizeof` = **40** 字节（来源 winuser.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `cbSize` | 0 |
| `rcMonitor` | 4 |
| `rcWork` | 20 |
| `dwFlags` | 36 |

### `WNDCLASSEXW` — `sizeof` = **80** 字节（来源 winuser.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `cbSize` | 0 |
| `style` | 4 |
| `lpfnWndProc` | 8 |
| `cbClsExtra` | 16 |
| `cbWndExtra` | 20 |
| `hInstance` | 24 |
| `hIcon` | 32 |
| `hCursor` | 40 |
| `hbrBackground` | 48 |
| `lpszMenuName` | 56 |
| `lpszClassName` | 64 |
| `hIconSm` | 72 |

### `MSG` — `sizeof` = **48** 字节（来源 winuser.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `hwnd` | 0 |
| `message` | 8 |
| `wParam` | 16 |
| `lParam` | 24 |
| `time` | 32 |
| `pt` | 36 |

### `PROPVARIANT` — `sizeof` = **24** 字节（来源 propidl.h）

| 字段 | 偏移 offset（字节） |
|---|---:|
| `vt` | 0 |
| `wReserved1` | 2 |
| `wReserved2` | 4 |
| `wReserved3` | 6 |
| `u` | 8 |

`PROPVARIANT` 精确偏移（x64 总大小 **24** 字节）：`vt` 在 offset **0**，值 union 在 offset **8**！`VT_BOOL`（=`11`）时 `boolVal`（int16）在 offset **8**（`VARIANT_TRUE` = `-1`，`VARIANT_FALSE` = `0`）；`VT_UI4` 时 uint32 在 offset 8；`VT_R8` 时 float64 位模式在 offset 8。

## 5. 完整接口 vtable 槽位表（0-based，程序平铺展开生成）

### `IMFAttributes`（共 33 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetItem` | `REFGUID guidKey, PROPVARIANT *pValue` | 2 |  |
| 4 | `GetItemType` | `REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType` | 2 |  |
| 5 | `CompareItem` | `REFGUID guidKey, REFPROPVARIANT Value, WINBOOL *pbResult` | 3 |  |
| 6 | `Compare` | `IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, WINBOOL *pbResult` | 3 |  |
| 7 | `GetUINT32` | `REFGUID guidKey, UINT32 *punValue` | 2 |  |
| 8 | `GetUINT64` | `REFGUID guidKey, UINT64 *punValue` | 2 |  |
| 9 | `GetDouble` | `REFGUID guidKey, double *pfValue` | 2 |  |
| 10 | `GetGUID` | `REFGUID guidKey, GUID *pguidValue` | 2 |  |
| 11 | `GetStringLength` | `REFGUID guidKey, UINT32 *pcchLength` | 2 |  |
| 12 | `GetString` | `REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32 *pcchLength` | 4 |  |
| 13 | `GetAllocatedString` | `REFGUID guidKey, LPWSTR *ppwszValue, UINT32 *pcchLength` | 3 |  |
| 14 | `GetBlobSize` | `REFGUID guidKey, UINT32 *pcbBlobSize` | 2 |  |
| 15 | `GetBlob` | `REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize, UINT32 *pcbBlobSize` | 4 |  |
| 16 | `GetAllocatedBlob` | `REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize` | 3 |  |
| 17 | `GetUnknown` | `REFGUID guidKey, REFIID riid, LPVOID *ppv` | 3 |  |
| 18 | `SetItem` | `REFGUID guidKey, REFPROPVARIANT Value` | 2 |  |
| 19 | `DeleteItem` | `REFGUID guidKey` | 1 |  |
| 20 | `DeleteAllItems` | `` | 0 |  |
| 21 | `SetUINT32` | `REFGUID guidKey, UINT32 unValue` | 2 |  |
| 22 | `SetUINT64` | `REFGUID guidKey, UINT64 unValue` | 2 |  |
| 23 | `SetDouble` | `REFGUID guidKey, double fValue` | 2 | ⚠️FLOAT_BYVAL 含按值浮点参数，禁用 SyscallN 传浮点 |
| 24 | `SetGUID` | `REFGUID guidKey, REFGUID guidValue` | 2 |  |
| 25 | `SetString` | `REFGUID guidKey, LPCWSTR wszValue` | 2 |  |
| 26 | `SetBlob` | `REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize` | 3 |  |
| 27 | `SetUnknown` | `REFGUID guidKey, IUnknown *pUnknown` | 2 |  |
| 28 | `LockStore` | `` | 0 |  |
| 29 | `UnlockStore` | `` | 0 |  |
| 30 | `GetCount` | `UINT32 *pcItems` | 1 |  |
| 31 | `GetItemByIndex` | `UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue` | 3 |  |
| 32 | `CopyAllItems` | `IMFAttributes *pDest` | 1 |  |

### `IMFMediaType`（共 38 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetItem` | `REFGUID guidKey, PROPVARIANT *pValue` | 2 |  |
| 4 | `GetItemType` | `REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType` | 2 |  |
| 5 | `CompareItem` | `REFGUID guidKey, REFPROPVARIANT Value, WINBOOL *pbResult` | 3 |  |
| 6 | `Compare` | `IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, WINBOOL *pbResult` | 3 |  |
| 7 | `GetUINT32` | `REFGUID guidKey, UINT32 *punValue` | 2 |  |
| 8 | `GetUINT64` | `REFGUID guidKey, UINT64 *punValue` | 2 |  |
| 9 | `GetDouble` | `REFGUID guidKey, double *pfValue` | 2 |  |
| 10 | `GetGUID` | `REFGUID guidKey, GUID *pguidValue` | 2 |  |
| 11 | `GetStringLength` | `REFGUID guidKey, UINT32 *pcchLength` | 2 |  |
| 12 | `GetString` | `REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32 *pcchLength` | 4 |  |
| 13 | `GetAllocatedString` | `REFGUID guidKey, LPWSTR *ppwszValue, UINT32 *pcchLength` | 3 |  |
| 14 | `GetBlobSize` | `REFGUID guidKey, UINT32 *pcbBlobSize` | 2 |  |
| 15 | `GetBlob` | `REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize, UINT32 *pcbBlobSize` | 4 |  |
| 16 | `GetAllocatedBlob` | `REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize` | 3 |  |
| 17 | `GetUnknown` | `REFGUID guidKey, REFIID riid, LPVOID *ppv` | 3 |  |
| 18 | `SetItem` | `REFGUID guidKey, REFPROPVARIANT Value` | 2 |  |
| 19 | `DeleteItem` | `REFGUID guidKey` | 1 |  |
| 20 | `DeleteAllItems` | `` | 0 |  |
| 21 | `SetUINT32` | `REFGUID guidKey, UINT32 unValue` | 2 |  |
| 22 | `SetUINT64` | `REFGUID guidKey, UINT64 unValue` | 2 |  |
| 23 | `SetDouble` | `REFGUID guidKey, double fValue` | 2 | ⚠️FLOAT_BYVAL 含按值浮点参数，禁用 SyscallN 传浮点 |
| 24 | `SetGUID` | `REFGUID guidKey, REFGUID guidValue` | 2 |  |
| 25 | `SetString` | `REFGUID guidKey, LPCWSTR wszValue` | 2 |  |
| 26 | `SetBlob` | `REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize` | 3 |  |
| 27 | `SetUnknown` | `REFGUID guidKey, IUnknown *pUnknown` | 2 |  |
| 28 | `LockStore` | `` | 0 |  |
| 29 | `UnlockStore` | `` | 0 |  |
| 30 | `GetCount` | `UINT32 *pcItems` | 1 |  |
| 31 | `GetItemByIndex` | `UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue` | 3 |  |
| 32 | `CopyAllItems` | `IMFAttributes *pDest` | 1 |  |
| 33 | `GetMajorType` | `GUID *pguidMajorType` | 1 |  |
| 34 | `IsCompressedFormat` | `WINBOOL *pfCompressed` | 1 |  |
| 35 | `IsEqual` | `IMFMediaType *pIMediaType, DWORD *pdwFlags` | 2 |  |
| 36 | `GetRepresentation` | `GUID guidRepresentation, LPVOID *ppvRepresentation` | 2 |  |
| 37 | `FreeRepresentation` | `GUID guidRepresentation, LPVOID pvRepresentation` | 2 |  |

### `IMFMediaBuffer`（共 8 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `Lock` | `BYTE **ppbBuffer, DWORD *pcbMaxLength, DWORD *pcbCurrentLength` | 3 |  |
| 4 | `Unlock` | `` | 0 |  |
| 5 | `GetCurrentLength` | `DWORD *pcbCurrentLength` | 1 |  |
| 6 | `SetCurrentLength` | `DWORD cbCurrentLength` | 1 |  |
| 7 | `GetMaxLength` | `DWORD *pcbMaxLength` | 1 |  |

### `IMFSample`（共 47 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetItem` | `REFGUID guidKey, PROPVARIANT *pValue` | 2 |  |
| 4 | `GetItemType` | `REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType` | 2 |  |
| 5 | `CompareItem` | `REFGUID guidKey, REFPROPVARIANT Value, WINBOOL *pbResult` | 3 |  |
| 6 | `Compare` | `IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, WINBOOL *pbResult` | 3 |  |
| 7 | `GetUINT32` | `REFGUID guidKey, UINT32 *punValue` | 2 |  |
| 8 | `GetUINT64` | `REFGUID guidKey, UINT64 *punValue` | 2 |  |
| 9 | `GetDouble` | `REFGUID guidKey, double *pfValue` | 2 |  |
| 10 | `GetGUID` | `REFGUID guidKey, GUID *pguidValue` | 2 |  |
| 11 | `GetStringLength` | `REFGUID guidKey, UINT32 *pcchLength` | 2 |  |
| 12 | `GetString` | `REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32 *pcchLength` | 4 |  |
| 13 | `GetAllocatedString` | `REFGUID guidKey, LPWSTR *ppwszValue, UINT32 *pcchLength` | 3 |  |
| 14 | `GetBlobSize` | `REFGUID guidKey, UINT32 *pcbBlobSize` | 2 |  |
| 15 | `GetBlob` | `REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize, UINT32 *pcbBlobSize` | 4 |  |
| 16 | `GetAllocatedBlob` | `REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize` | 3 |  |
| 17 | `GetUnknown` | `REFGUID guidKey, REFIID riid, LPVOID *ppv` | 3 |  |
| 18 | `SetItem` | `REFGUID guidKey, REFPROPVARIANT Value` | 2 |  |
| 19 | `DeleteItem` | `REFGUID guidKey` | 1 |  |
| 20 | `DeleteAllItems` | `` | 0 |  |
| 21 | `SetUINT32` | `REFGUID guidKey, UINT32 unValue` | 2 |  |
| 22 | `SetUINT64` | `REFGUID guidKey, UINT64 unValue` | 2 |  |
| 23 | `SetDouble` | `REFGUID guidKey, double fValue` | 2 | ⚠️FLOAT_BYVAL 含按值浮点参数，禁用 SyscallN 传浮点 |
| 24 | `SetGUID` | `REFGUID guidKey, REFGUID guidValue` | 2 |  |
| 25 | `SetString` | `REFGUID guidKey, LPCWSTR wszValue` | 2 |  |
| 26 | `SetBlob` | `REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize` | 3 |  |
| 27 | `SetUnknown` | `REFGUID guidKey, IUnknown *pUnknown` | 2 |  |
| 28 | `LockStore` | `` | 0 |  |
| 29 | `UnlockStore` | `` | 0 |  |
| 30 | `GetCount` | `UINT32 *pcItems` | 1 |  |
| 31 | `GetItemByIndex` | `UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue` | 3 |  |
| 32 | `CopyAllItems` | `IMFAttributes *pDest` | 1 |  |
| 33 | `GetSampleFlags` | `DWORD *pdwSampleFlags` | 1 |  |
| 34 | `SetSampleFlags` | `DWORD dwSampleFlags` | 1 |  |
| 35 | `GetSampleTime` | `LONGLONG *phnsSampleTime` | 1 |  |
| 36 | `SetSampleTime` | `LONGLONG hnsSampleTime` | 1 |  |
| 37 | `GetSampleDuration` | `LONGLONG *phnsSampleDuration` | 1 |  |
| 38 | `SetSampleDuration` | `LONGLONG hnsSampleDuration` | 1 |  |
| 39 | `GetBufferCount` | `DWORD *pdwBufferCount` | 1 |  |
| 40 | `GetBufferByIndex` | `DWORD dwIndex, IMFMediaBuffer **ppBuffer` | 2 |  |
| 41 | `ConvertToContiguousBuffer` | `IMFMediaBuffer **ppBuffer` | 1 |  |
| 42 | `AddBuffer` | `IMFMediaBuffer *pBuffer` | 1 |  |
| 43 | `RemoveBufferByIndex` | `DWORD dwIndex` | 1 |  |
| 44 | `RemoveAllBuffers` | `` | 0 |  |
| 45 | `GetTotalLength` | `DWORD *pcbTotalLength` | 1 |  |
| 46 | `CopyToBuffer` | `IMFMediaBuffer *pBuffer` | 1 |  |

### `IMF2DBuffer`（共 10 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `Lock2D` | `BYTE **ppbScanline0, LONG *plPitch` | 2 |  |
| 4 | `Unlock2D` | `` | 0 |  |
| 5 | `GetScanline0AndPitch` | `BYTE **pbScanline0, LONG *plPitch` | 2 |  |
| 6 | `IsContiguousFormat` | `WINBOOL *pfIsContiguous` | 1 |  |
| 7 | `GetContiguousLength` | `DWORD *pcbLength` | 1 |  |
| 8 | `ContiguousCopyTo` | `BYTE *pbDestBuffer, DWORD cbDestBuffer` | 2 |  |
| 9 | `ContiguousCopyFrom` | `const BYTE *pbSrcBuffer, DWORD cbSrcBuffer` | 2 |  |

### `IMFTransform`（共 26 个方法，连续校验=✅，来源 `mftransform.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetStreamLimits` | `DWORD *input_minimum, DWORD *input_maximum, DWORD *output_minimum, DWORD *output_maximum` | 4 |  |
| 4 | `GetStreamCount` | `DWORD *inputs, DWORD *outputs` | 2 |  |
| 5 | `GetStreamIDs` | `DWORD input_size, DWORD *inputs, DWORD output_size, DWORD *outputs` | 4 |  |
| 6 | `GetInputStreamInfo` | `DWORD id, MFT_INPUT_STREAM_INFO *info` | 2 |  |
| 7 | `GetOutputStreamInfo` | `DWORD id, MFT_OUTPUT_STREAM_INFO *info` | 2 |  |
| 8 | `GetAttributes` | `IMFAttributes **attributes` | 1 |  |
| 9 | `GetInputStreamAttributes` | `DWORD id, IMFAttributes **attributes` | 2 |  |
| 10 | `GetOutputStreamAttributes` | `DWORD id, IMFAttributes **attributes` | 2 |  |
| 11 | `DeleteInputStream` | `DWORD id` | 1 |  |
| 12 | `AddInputStreams` | `DWORD streams, DWORD *ids` | 2 |  |
| 13 | `GetInputAvailableType` | `DWORD id, DWORD index, IMFMediaType **type` | 3 |  |
| 14 | `GetOutputAvailableType` | `DWORD id, DWORD index, IMFMediaType **type` | 3 |  |
| 15 | `SetInputType` | `DWORD id, IMFMediaType *type, DWORD flags` | 3 |  |
| 16 | `SetOutputType` | `DWORD id, IMFMediaType *type, DWORD flags` | 3 |  |
| 17 | `GetInputCurrentType` | `DWORD id, IMFMediaType **type` | 2 |  |
| 18 | `GetOutputCurrentType` | `DWORD id, IMFMediaType **type` | 2 |  |
| 19 | `GetInputStatus` | `DWORD id, DWORD *flags` | 2 |  |
| 20 | `GetOutputStatus` | `DWORD *flags` | 1 |  |
| 21 | `SetOutputBounds` | `LONGLONG lower, LONGLONG upper` | 2 |  |
| 22 | `ProcessEvent` | `DWORD id, IMFMediaEvent *event` | 2 |  |
| 23 | `ProcessMessage` | `MFT_MESSAGE_TYPE message, ULONG_PTR param` | 2 |  |
| 24 | `ProcessInput` | `DWORD id, IMFSample *sample, DWORD flags` | 3 |  |
| 25 | `ProcessOutput` | `DWORD flags, DWORD count, MFT_OUTPUT_DATA_BUFFER *samples, DWORD *status` | 4 |  |

### `IMFDXGIBuffer`（共 7 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetResource` | `REFIID riid, LPVOID *ppvObject` | 2 |  |
| 4 | `GetSubresourceIndex` | `UINT *puSubresource` | 1 |  |
| 5 | `GetUnknown` | `REFIID guid, REFIID riid, LPVOID *ppvObject` | 3 |  |
| 6 | `SetUnknown` | `REFIID guid, IUnknown *pUnkData` | 2 |  |

### `IMFDXGIDeviceManager`（共 10 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `CloseDeviceHandle` | `HANDLE hDevice` | 1 |  |
| 4 | `GetVideoService` | `HANDLE hDevice, REFIID riid, void **ppService` | 3 |  |
| 5 | `LockDevice` | `HANDLE hDevice, REFIID riid, void **ppUnkDevice, WINBOOL fBlock` | 4 |  |
| 6 | `OpenDeviceHandle` | `HANDLE *phDevice` | 1 |  |
| 7 | `ResetDevice` | `IUnknown *pUnkDevice, UINT resetToken` | 2 |  |
| 8 | `TestDevice` | `HANDLE hDevice` | 1 |  |
| 9 | `UnlockDevice` | `HANDLE hDevice, WINBOOL fSaveState` | 2 |  |

### `IMFActivate`（共 36 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetItem` | `REFGUID guidKey, PROPVARIANT *pValue` | 2 |  |
| 4 | `GetItemType` | `REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType` | 2 |  |
| 5 | `CompareItem` | `REFGUID guidKey, REFPROPVARIANT Value, WINBOOL *pbResult` | 3 |  |
| 6 | `Compare` | `IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, WINBOOL *pbResult` | 3 |  |
| 7 | `GetUINT32` | `REFGUID guidKey, UINT32 *punValue` | 2 |  |
| 8 | `GetUINT64` | `REFGUID guidKey, UINT64 *punValue` | 2 |  |
| 9 | `GetDouble` | `REFGUID guidKey, double *pfValue` | 2 |  |
| 10 | `GetGUID` | `REFGUID guidKey, GUID *pguidValue` | 2 |  |
| 11 | `GetStringLength` | `REFGUID guidKey, UINT32 *pcchLength` | 2 |  |
| 12 | `GetString` | `REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32 *pcchLength` | 4 |  |
| 13 | `GetAllocatedString` | `REFGUID guidKey, LPWSTR *ppwszValue, UINT32 *pcchLength` | 3 |  |
| 14 | `GetBlobSize` | `REFGUID guidKey, UINT32 *pcbBlobSize` | 2 |  |
| 15 | `GetBlob` | `REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize, UINT32 *pcbBlobSize` | 4 |  |
| 16 | `GetAllocatedBlob` | `REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize` | 3 |  |
| 17 | `GetUnknown` | `REFGUID guidKey, REFIID riid, LPVOID *ppv` | 3 |  |
| 18 | `SetItem` | `REFGUID guidKey, REFPROPVARIANT Value` | 2 |  |
| 19 | `DeleteItem` | `REFGUID guidKey` | 1 |  |
| 20 | `DeleteAllItems` | `` | 0 |  |
| 21 | `SetUINT32` | `REFGUID guidKey, UINT32 unValue` | 2 |  |
| 22 | `SetUINT64` | `REFGUID guidKey, UINT64 unValue` | 2 |  |
| 23 | `SetDouble` | `REFGUID guidKey, double fValue` | 2 | ⚠️FLOAT_BYVAL 含按值浮点参数，禁用 SyscallN 传浮点 |
| 24 | `SetGUID` | `REFGUID guidKey, REFGUID guidValue` | 2 |  |
| 25 | `SetString` | `REFGUID guidKey, LPCWSTR wszValue` | 2 |  |
| 26 | `SetBlob` | `REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize` | 3 |  |
| 27 | `SetUnknown` | `REFGUID guidKey, IUnknown *pUnknown` | 2 |  |
| 28 | `LockStore` | `` | 0 |  |
| 29 | `UnlockStore` | `` | 0 |  |
| 30 | `GetCount` | `UINT32 *pcItems` | 1 |  |
| 31 | `GetItemByIndex` | `UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue` | 3 |  |
| 32 | `CopyAllItems` | `IMFAttributes *pDest` | 1 |  |
| 33 | `ActivateObject` | `REFIID riid, void **ppv` | 2 |  |
| 34 | `ShutdownObject` | `` | 0 |  |
| 35 | `DetachObject` | `` | 0 |  |

### `IMFMediaEventGenerator`（共 7 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetEvent` | `DWORD dwFlags, IMFMediaEvent **ppEvent` | 2 |  |
| 4 | `BeginGetEvent` | `IMFAsyncCallback *pCallback, IUnknown *punkState` | 2 |  |
| 5 | `EndGetEvent` | `IMFAsyncResult *pResult, IMFMediaEvent **ppEvent` | 2 |  |
| 6 | `QueueEvent` | `MediaEventType met, REFGUID guidExtendedType, HRESULT hrStatus, const PROPVARIANT *pvValue` | 4 |  |

### `IMFMediaEvent`（共 37 个方法，连续校验=✅，来源 `mfobjects.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetItem` | `REFGUID guidKey, PROPVARIANT *pValue` | 2 |  |
| 4 | `GetItemType` | `REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType` | 2 |  |
| 5 | `CompareItem` | `REFGUID guidKey, REFPROPVARIANT Value, WINBOOL *pbResult` | 3 |  |
| 6 | `Compare` | `IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType, WINBOOL *pbResult` | 3 |  |
| 7 | `GetUINT32` | `REFGUID guidKey, UINT32 *punValue` | 2 |  |
| 8 | `GetUINT64` | `REFGUID guidKey, UINT64 *punValue` | 2 |  |
| 9 | `GetDouble` | `REFGUID guidKey, double *pfValue` | 2 |  |
| 10 | `GetGUID` | `REFGUID guidKey, GUID *pguidValue` | 2 |  |
| 11 | `GetStringLength` | `REFGUID guidKey, UINT32 *pcchLength` | 2 |  |
| 12 | `GetString` | `REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize, UINT32 *pcchLength` | 4 |  |
| 13 | `GetAllocatedString` | `REFGUID guidKey, LPWSTR *ppwszValue, UINT32 *pcchLength` | 3 |  |
| 14 | `GetBlobSize` | `REFGUID guidKey, UINT32 *pcbBlobSize` | 2 |  |
| 15 | `GetBlob` | `REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize, UINT32 *pcbBlobSize` | 4 |  |
| 16 | `GetAllocatedBlob` | `REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize` | 3 |  |
| 17 | `GetUnknown` | `REFGUID guidKey, REFIID riid, LPVOID *ppv` | 3 |  |
| 18 | `SetItem` | `REFGUID guidKey, REFPROPVARIANT Value` | 2 |  |
| 19 | `DeleteItem` | `REFGUID guidKey` | 1 |  |
| 20 | `DeleteAllItems` | `` | 0 |  |
| 21 | `SetUINT32` | `REFGUID guidKey, UINT32 unValue` | 2 |  |
| 22 | `SetUINT64` | `REFGUID guidKey, UINT64 unValue` | 2 |  |
| 23 | `SetDouble` | `REFGUID guidKey, double fValue` | 2 | ⚠️FLOAT_BYVAL 含按值浮点参数，禁用 SyscallN 传浮点 |
| 24 | `SetGUID` | `REFGUID guidKey, REFGUID guidValue` | 2 |  |
| 25 | `SetString` | `REFGUID guidKey, LPCWSTR wszValue` | 2 |  |
| 26 | `SetBlob` | `REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize` | 3 |  |
| 27 | `SetUnknown` | `REFGUID guidKey, IUnknown *pUnknown` | 2 |  |
| 28 | `LockStore` | `` | 0 |  |
| 29 | `UnlockStore` | `` | 0 |  |
| 30 | `GetCount` | `UINT32 *pcItems` | 1 |  |
| 31 | `GetItemByIndex` | `UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue` | 3 |  |
| 32 | `CopyAllItems` | `IMFAttributes *pDest` | 1 |  |
| 33 | `GetType` | `MediaEventType *pmet` | 1 |  |
| 34 | `GetExtendedType` | `GUID *pguidExtendedType` | 1 |  |
| 35 | `GetStatus` | `HRESULT *phrStatus` | 1 |  |
| 36 | `GetValue` | `PROPVARIANT *pvValue` | 1 |  |

### `ICodecAPI`（共 18 个方法，连续校验=✅，来源 `icodecapi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `IsSupported` | `const GUID *Api` | 1 |  |
| 4 | `IsModifiable` | `const GUID *Api` | 1 |  |
| 5 | `GetParameterRange` | `const GUID *Api, VARIANT *ValueMin, VARIANT *ValueMax, VARIANT *SteppingDelta` | 4 |  |
| 6 | `GetParameterValues` | `const GUID *Api, VARIANT **Values, ULONG *ValuesCount` | 3 |  |
| 7 | `GetDefaultValue` | `const GUID *Api, VARIANT *Value` | 2 |  |
| 8 | `GetValue` | `const GUID *Api, VARIANT *Value` | 2 |  |
| 9 | `SetValue` | `const GUID *Api, VARIANT *Value` | 2 |  |
| 10 | `RegisterForEvent` | `const GUID *Api, LONG_PTR userData` | 2 |  |
| 11 | `UnregisterForEvent` | `const GUID *Api` | 1 |  |
| 12 | `SetAllDefaults` | `` | 0 |  |
| 13 | `SetValueWithNotify` | `const GUID *Api, VARIANT *Value, GUID **ChangedParam, ULONG *ChangedParamCount` | 4 |  |
| 14 | `SetAllDefaultsWithNotify` | `GUID **ChangedParam, ULONG *ChangedParamCount` | 2 |  |
| 15 | `GetAllSettings` | `IStream *a` | 1 |  |
| 16 | `SetAllSettings` | `IStream *a` | 1 |  |
| 17 | `SetAllSettingsWithNotify` | `IStream *a, GUID **ChangedParam, ULONG *ChangedParamCount` | 3 |  |

### `ID3D10Multithread`（共 7 个方法，连续校验=✅，来源 `d3d10.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `Enter` | `` | 0 | void 返回 |
| 4 | `Leave` | `` | 0 | void 返回 |
| 5 | `SetMultithreadProtected` | `WINBOOL bMTProtect` | 1 |  |
| 6 | `GetMultithreadProtected` | `` | 0 |  |

### `ID3D11Device`（共 43 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `CreateBuffer` | `const D3D11_BUFFER_DESC *pDesc, const D3D11_SUBRESOURCE_DATA *pInitialData, ID3D11Buffer **ppBuffer` | 3 |  |
| 4 | `CreateTexture1D` | `const D3D11_TEXTURE1D_DESC *pDesc, const D3D11_SUBRESOURCE_DATA *pInitialData, ID3D11Texture1D **ppTexture1D` | 3 |  |
| 5 | `CreateTexture2D` | `const D3D11_TEXTURE2D_DESC *pDesc, const D3D11_SUBRESOURCE_DATA *pInitialData, ID3D11Texture2D **ppTexture2D` | 3 |  |
| 6 | `CreateTexture3D` | `const D3D11_TEXTURE3D_DESC *pDesc, const D3D11_SUBRESOURCE_DATA *pInitialData, ID3D11Texture3D **ppTexture3D` | 3 |  |
| 7 | `CreateShaderResourceView` | `ID3D11Resource *pResource, const D3D11_SHADER_RESOURCE_VIEW_DESC *pDesc, ID3D11ShaderResourceView **ppSRView` | 3 |  |
| 8 | `CreateUnorderedAccessView` | `ID3D11Resource *pResource, const D3D11_UNORDERED_ACCESS_VIEW_DESC *pDesc, ID3D11UnorderedAccessView **ppUAView` | 3 |  |
| 9 | `CreateRenderTargetView` | `ID3D11Resource *pResource, const D3D11_RENDER_TARGET_VIEW_DESC *pDesc, ID3D11RenderTargetView **ppRTView` | 3 |  |
| 10 | `CreateDepthStencilView` | `ID3D11Resource *pResource, const D3D11_DEPTH_STENCIL_VIEW_DESC *pDesc, ID3D11DepthStencilView **ppDepthStencilView` | 3 |  |
| 11 | `CreateInputLayout` | `const D3D11_INPUT_ELEMENT_DESC *pInputElementDescs, UINT NumElements, const void *pShaderBytecodeWithInputSignature, SIZE_T BytecodeLength, ID3D11InputLayout **ppInputLayout` | 5 |  |
| 12 | `CreateVertexShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11VertexShader **ppVertexShader` | 4 |  |
| 13 | `CreateGeometryShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11GeometryShader **ppGeometryShader` | 4 |  |
| 14 | `CreateGeometryShaderWithStreamOutput` | `const void *pShaderBytecode, SIZE_T BytecodeLength, const D3D11_SO_DECLARATION_ENTRY *pSODeclaration, UINT NumEntries, const UINT *pBufferStrides, UINT NumStrides, UINT RasterizedStream, ID3D11ClassLinkage *pClassLinkage, ID3D11GeometryShader **ppGeometryShader` | 9 |  |
| 15 | `CreatePixelShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11PixelShader **ppPixelShader` | 4 |  |
| 16 | `CreateHullShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11HullShader **ppHullShader` | 4 |  |
| 17 | `CreateDomainShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11DomainShader **ppDomainShader` | 4 |  |
| 18 | `CreateComputeShader` | `const void *pShaderBytecode, SIZE_T BytecodeLength, ID3D11ClassLinkage *pClassLinkage, ID3D11ComputeShader **ppComputeShader` | 4 |  |
| 19 | `CreateClassLinkage` | `ID3D11ClassLinkage **ppLinkage` | 1 |  |
| 20 | `CreateBlendState` | `const D3D11_BLEND_DESC *pBlendStateDesc, ID3D11BlendState **ppBlendState` | 2 |  |
| 21 | `CreateDepthStencilState` | `const D3D11_DEPTH_STENCIL_DESC *pDepthStencilDesc, ID3D11DepthStencilState **ppDepthStencilState` | 2 |  |
| 22 | `CreateRasterizerState` | `const D3D11_RASTERIZER_DESC *pRasterizerDesc, ID3D11RasterizerState **ppRasterizerState` | 2 |  |
| 23 | `CreateSamplerState` | `const D3D11_SAMPLER_DESC *pSamplerDesc, ID3D11SamplerState **ppSamplerState` | 2 |  |
| 24 | `CreateQuery` | `const D3D11_QUERY_DESC *pQueryDesc, ID3D11Query **ppQuery` | 2 |  |
| 25 | `CreatePredicate` | `const D3D11_QUERY_DESC *pPredicateDesc, ID3D11Predicate **ppPredicate` | 2 |  |
| 26 | `CreateCounter` | `const D3D11_COUNTER_DESC *pCounterDesc, ID3D11Counter **ppCounter` | 2 |  |
| 27 | `CreateDeferredContext` | `UINT ContextFlags, ID3D11DeviceContext **ppDeferredContext` | 2 |  |
| 28 | `OpenSharedResource` | `HANDLE hResource, REFIID ReturnedInterface, void **ppResource` | 3 |  |
| 29 | `CheckFormatSupport` | `DXGI_FORMAT Format, UINT *pFormatSupport` | 2 |  |
| 30 | `CheckMultisampleQualityLevels` | `DXGI_FORMAT Format, UINT SampleCount, UINT *pNumQualityLevels` | 3 |  |
| 31 | `CheckCounterInfo` | `D3D11_COUNTER_INFO *pCounterInfo` | 1 | void 返回 |
| 32 | `CheckCounter` | `const D3D11_COUNTER_DESC *pDesc, D3D11_COUNTER_TYPE *pType, UINT *pActiveCounters, LPSTR szName, UINT *pNameLength, LPSTR szUnits, UINT *pUnitsLength, LPSTR szDescription, UINT *pDescriptionLength` | 9 |  |
| 33 | `CheckFeatureSupport` | `D3D11_FEATURE Feature, void *pFeatureSupportData, UINT FeatureSupportDataSize` | 3 |  |
| 34 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 35 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 36 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 37 | `GetFeatureLevel` | `` | 0 |  |
| 38 | `GetCreationFlags` | `` | 0 |  |
| 39 | `GetDeviceRemovedReason` | `` | 0 |  |
| 40 | `GetImmediateContext` | `ID3D11DeviceContext **ppImmediateContext` | 1 | void 返回 |
| 41 | `SetExceptionMode` | `UINT RaiseFlags` | 1 |  |
| 42 | `GetExceptionMode` | `` | 0 |  |

### `ID3D11DeviceContext`（共 115 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `VSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 8 | `PSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 9 | `PSSetShader` | `ID3D11PixelShader *pPixelShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 10 | `PSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 11 | `VSSetShader` | `ID3D11VertexShader *pVertexShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 12 | `DrawIndexed` | `UINT IndexCount, UINT StartIndexLocation, INT BaseVertexLocation` | 3 | void 返回 |
| 13 | `Draw` | `UINT VertexCount, UINT StartVertexLocation` | 2 | void 返回 |
| 14 | `Map` | `ID3D11Resource *pResource, UINT Subresource, D3D11_MAP MapType, UINT MapFlags, D3D11_MAPPED_SUBRESOURCE *pMappedResource` | 5 |  |
| 15 | `Unmap` | `ID3D11Resource *pResource, UINT Subresource` | 2 | void 返回 |
| 16 | `PSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 17 | `IASetInputLayout` | `ID3D11InputLayout *pInputLayout` | 1 | void 返回 |
| 18 | `IASetVertexBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppVertexBuffers, const UINT *pStrides, const UINT *pOffsets` | 5 | void 返回 |
| 19 | `IASetIndexBuffer` | `ID3D11Buffer *pIndexBuffer, DXGI_FORMAT Format, UINT Offset` | 3 | void 返回 |
| 20 | `DrawIndexedInstanced` | `UINT IndexCountPerInstance, UINT InstanceCount, UINT StartIndexLocation, INT BaseVertexLocation, UINT StartInstanceLocation` | 5 | void 返回 |
| 21 | `DrawInstanced` | `UINT VertexCountPerInstance, UINT InstanceCount, UINT StartVertexLocation, UINT StartInstanceLocation` | 4 | void 返回 |
| 22 | `GSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 23 | `GSSetShader` | `ID3D11GeometryShader *pShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 24 | `IASetPrimitiveTopology` | `D3D11_PRIMITIVE_TOPOLOGY Topology` | 1 | void 返回 |
| 25 | `VSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 26 | `VSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 27 | `Begin` | `ID3D11Asynchronous *pAsync` | 1 | void 返回 |
| 28 | `End` | `ID3D11Asynchronous *pAsync` | 1 | void 返回 |
| 29 | `GetData` | `ID3D11Asynchronous *pAsync, void *pData, UINT DataSize, UINT GetDataFlags` | 4 |  |
| 30 | `SetPredication` | `ID3D11Predicate *pPredicate, WINBOOL PredicateValue` | 2 | void 返回 |
| 31 | `GSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 32 | `GSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 33 | `OMSetRenderTargets` | `UINT NumViews, ID3D11RenderTargetView *const *ppRenderTargetViews, ID3D11DepthStencilView *pDepthStencilView` | 3 | void 返回 |
| 34 | `OMSetRenderTargetsAndUnorderedAccessViews` | `UINT NumRTVs, ID3D11RenderTargetView *const *ppRenderTargetViews, ID3D11DepthStencilView *pDepthStencilView, UINT UAVStartSlot, UINT NumUAVs, ID3D11UnorderedAccessView *const *ppUnorderedAccessViews, const UINT *pUAVInitialCounts` | 7 | void 返回 |
| 35 | `OMSetBlendState` | `ID3D11BlendState *pBlendState, const FLOAT BlendFactor[4], UINT SampleMask` | 3 | void 返回 |
| 36 | `OMSetDepthStencilState` | `ID3D11DepthStencilState *pDepthStencilState, UINT StencilRef` | 2 | void 返回 |
| 37 | `SOSetTargets` | `UINT NumBuffers, ID3D11Buffer *const *ppSOTargets, const UINT *pOffsets` | 3 | void 返回 |
| 38 | `DrawAuto` | `` | 0 | void 返回 |
| 39 | `DrawIndexedInstancedIndirect` | `ID3D11Buffer *pBufferForArgs, UINT AlignedByteOffsetForArgs` | 2 | void 返回 |
| 40 | `DrawInstancedIndirect` | `ID3D11Buffer *pBufferForArgs, UINT AlignedByteOffsetForArgs` | 2 | void 返回 |
| 41 | `Dispatch` | `UINT ThreadGroupCountX, UINT ThreadGroupCountY, UINT ThreadGroupCountZ` | 3 | void 返回 |
| 42 | `DispatchIndirect` | `ID3D11Buffer *pBufferForArgs, UINT AlignedByteOffsetForArgs` | 2 | void 返回 |
| 43 | `RSSetState` | `ID3D11RasterizerState *pRasterizerState` | 1 | void 返回 |
| 44 | `RSSetViewports` | `UINT NumViewports, const D3D11_VIEWPORT *pViewports` | 2 | void 返回 |
| 45 | `RSSetScissorRects` | `UINT NumRects, const D3D11_RECT *pRects` | 2 | void 返回 |
| 46 | `CopySubresourceRegion` | `ID3D11Resource *pDstResource, UINT DstSubresource, UINT DstX, UINT DstY, UINT DstZ, ID3D11Resource *pSrcResource, UINT SrcSubresource, const D3D11_BOX *pSrcBox` | 8 | void 返回 |
| 47 | `CopyResource` | `ID3D11Resource *pDstResource, ID3D11Resource *pSrcResource` | 2 | void 返回 |
| 48 | `UpdateSubresource` | `ID3D11Resource *pDstResource, UINT DstSubresource, const D3D11_BOX *pDstBox, const void *pSrcData, UINT SrcRowPitch, UINT SrcDepthPitch` | 6 | void 返回 |
| 49 | `CopyStructureCount` | `ID3D11Buffer *pDstBuffer, UINT DstAlignedByteOffset, ID3D11UnorderedAccessView *pSrcView` | 3 | void 返回 |
| 50 | `ClearRenderTargetView` | `ID3D11RenderTargetView *pRenderTargetView, const FLOAT ColorRGBA[4]` | 2 | void 返回 |
| 51 | `ClearUnorderedAccessViewUint` | `ID3D11UnorderedAccessView *pUnorderedAccessView, const UINT Values[4]` | 2 | void 返回 |
| 52 | `ClearUnorderedAccessViewFloat` | `ID3D11UnorderedAccessView *pUnorderedAccessView, const FLOAT Values[4]` | 2 | void 返回 |
| 53 | `ClearDepthStencilView` | `ID3D11DepthStencilView *pDepthStencilView, UINT ClearFlags, FLOAT Depth, UINT8 Stencil` | 4 | void 返回 |
| 54 | `GenerateMips` | `ID3D11ShaderResourceView *pShaderResourceView` | 1 | void 返回 |
| 55 | `SetResourceMinLOD` | `ID3D11Resource *pResource, FLOAT MinLOD` | 2 | void 返回 |
| 56 | `GetResourceMinLOD` | `ID3D11Resource *pResource` | 1 |  |
| 57 | `ResolveSubresource` | `ID3D11Resource *pDstResource, UINT DstSubresource, ID3D11Resource *pSrcResource, UINT SrcSubresource, DXGI_FORMAT Format` | 5 | void 返回 |
| 58 | `ExecuteCommandList` | `ID3D11CommandList *pCommandList, WINBOOL RestoreContextState` | 2 | void 返回 |
| 59 | `HSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 60 | `HSSetShader` | `ID3D11HullShader *pHullShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 61 | `HSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 62 | `HSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 63 | `DSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 64 | `DSSetShader` | `ID3D11DomainShader *pDomainShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 65 | `DSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 66 | `DSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 67 | `CSSetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView *const *ppShaderResourceViews` | 3 | void 返回 |
| 68 | `CSSetUnorderedAccessViews` | `UINT StartSlot, UINT NumUAVs, ID3D11UnorderedAccessView *const *ppUnorderedAccessViews, const UINT *pUAVInitialCounts` | 4 | void 返回 |
| 69 | `CSSetShader` | `ID3D11ComputeShader *pComputeShader, ID3D11ClassInstance *const *ppClassInstances, UINT NumClassInstances` | 3 | void 返回 |
| 70 | `CSSetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState *const *ppSamplers` | 3 | void 返回 |
| 71 | `CSSetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer *const *ppConstantBuffers` | 3 | void 返回 |
| 72 | `VSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 73 | `PSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 74 | `PSGetShader` | `ID3D11PixelShader **ppPixelShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 75 | `PSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 76 | `VSGetShader` | `ID3D11VertexShader **ppVertexShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 77 | `PSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 78 | `IAGetInputLayout` | `ID3D11InputLayout **ppInputLayout` | 1 | void 返回 |
| 79 | `IAGetVertexBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppVertexBuffers, UINT *pStrides, UINT *pOffsets` | 5 | void 返回 |
| 80 | `IAGetIndexBuffer` | `ID3D11Buffer **pIndexBuffer, DXGI_FORMAT *Format, UINT *Offset` | 3 | void 返回 |
| 81 | `GSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 82 | `GSGetShader` | `ID3D11GeometryShader **ppGeometryShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 83 | `IAGetPrimitiveTopology` | `D3D11_PRIMITIVE_TOPOLOGY *pTopology` | 1 | void 返回 |
| 84 | `VSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 85 | `VSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 86 | `GetPredication` | `ID3D11Predicate **ppPredicate, WINBOOL *pPredicateValue` | 2 | void 返回 |
| 87 | `GSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 88 | `GSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 89 | `OMGetRenderTargets` | `UINT NumViews, ID3D11RenderTargetView **ppRenderTargetViews, ID3D11DepthStencilView **ppDepthStencilView` | 3 | void 返回 |
| 90 | `OMGetRenderTargetsAndUnorderedAccessViews` | `UINT NumRTVs, ID3D11RenderTargetView **ppRenderTargetViews, ID3D11DepthStencilView **ppDepthStencilView, UINT UAVStartSlot, UINT NumUAVs, ID3D11UnorderedAccessView **ppUnorderedAccessViews` | 6 | void 返回 |
| 91 | `OMGetBlendState` | `ID3D11BlendState **ppBlendState, FLOAT BlendFactor[4], UINT *pSampleMask` | 3 | void 返回 |
| 92 | `OMGetDepthStencilState` | `ID3D11DepthStencilState **ppDepthStencilState, UINT *pStencilRef` | 2 | void 返回 |
| 93 | `SOGetTargets` | `UINT NumBuffers, ID3D11Buffer **ppSOTargets` | 2 | void 返回 |
| 94 | `RSGetState` | `ID3D11RasterizerState **ppRasterizerState` | 1 | void 返回 |
| 95 | `RSGetViewports` | `UINT *pNumViewports, D3D11_VIEWPORT *pViewports` | 2 | void 返回 |
| 96 | `RSGetScissorRects` | `UINT *pNumRects, D3D11_RECT *pRects` | 2 | void 返回 |
| 97 | `HSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 98 | `HSGetShader` | `ID3D11HullShader **ppHullShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 99 | `HSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 100 | `HSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 101 | `DSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 102 | `DSGetShader` | `ID3D11DomainShader **ppDomainShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 103 | `DSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 104 | `DSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 105 | `CSGetShaderResources` | `UINT StartSlot, UINT NumViews, ID3D11ShaderResourceView **ppShaderResourceViews` | 3 | void 返回 |
| 106 | `CSGetUnorderedAccessViews` | `UINT StartSlot, UINT NumUAVs, ID3D11UnorderedAccessView **ppUnorderedAccessViews` | 3 | void 返回 |
| 107 | `CSGetShader` | `ID3D11ComputeShader **ppComputeShader, ID3D11ClassInstance **ppClassInstances, UINT *pNumClassInstances` | 3 | void 返回 |
| 108 | `CSGetSamplers` | `UINT StartSlot, UINT NumSamplers, ID3D11SamplerState **ppSamplers` | 3 | void 返回 |
| 109 | `CSGetConstantBuffers` | `UINT StartSlot, UINT NumBuffers, ID3D11Buffer **ppConstantBuffers` | 3 | void 返回 |
| 110 | `ClearState` | `` | 0 | void 返回 |
| 111 | `Flush` | `` | 0 | void 返回 |
| 112 | `GetType` | `` | 0 |  |
| 113 | `GetContextFlags` | `` | 0 |  |
| 114 | `FinishCommandList` | `WINBOOL RestoreDeferredContextState, ID3D11CommandList **ppCommandList` | 2 |  |

### `ID3D11DeviceChild`（共 7 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |

### `ID3D11Resource`（共 10 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetType` | `D3D11_RESOURCE_DIMENSION *pResourceDimension` | 1 | void 返回 |
| 8 | `SetEvictionPriority` | `UINT EvictionPriority` | 1 | void 返回 |
| 9 | `GetEvictionPriority` | `` | 0 |  |

### `ID3D11Texture2D`（共 11 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetType` | `D3D11_RESOURCE_DIMENSION *pResourceDimension` | 1 | void 返回 |
| 8 | `SetEvictionPriority` | `UINT EvictionPriority` | 1 | void 返回 |
| 9 | `GetEvictionPriority` | `` | 0 |  |
| 10 | `GetDesc` | `D3D11_TEXTURE2D_DESC *pDesc` | 1 | void 返回 |

### `ID3D11View`（共 8 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetResource` | `ID3D11Resource **ppResource` | 1 | void 返回 |

### `ID3D11ShaderResourceView`（共 9 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetResource` | `ID3D11Resource **ppResource` | 1 | void 返回 |
| 8 | `GetDesc` | `D3D11_SHADER_RESOURCE_VIEW_DESC *pDesc` | 1 | void 返回 |

### `ID3D11RenderTargetView`（共 9 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetResource` | `ID3D11Resource **ppResource` | 1 | void 返回 |
| 8 | `GetDesc` | `D3D11_RENDER_TARGET_VIEW_DESC *pDesc` | 1 | void 返回 |

### `ID3D11Buffer`（共 11 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetType` | `D3D11_RESOURCE_DIMENSION *pResourceDimension` | 1 | void 返回 |
| 8 | `SetEvictionPriority` | `UINT EvictionPriority` | 1 | void 返回 |
| 9 | `GetEvictionPriority` | `` | 0 |  |
| 10 | `GetDesc` | `D3D11_BUFFER_DESC *pDesc` | 1 | void 返回 |

### `ID3D11VertexShader`（共 7 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |

### `ID3D11PixelShader`（共 7 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |

### `ID3D11SamplerState`（共 8 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetDesc` | `D3D11_SAMPLER_DESC *pDesc` | 1 | void 返回 |

### `ID3D11Query`（共 9 个方法，连续校验=✅，来源 `d3d11.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetDevice` | `ID3D11Device **ppDevice` | 1 | void 返回 |
| 4 | `GetPrivateData` | `REFGUID guid, UINT *pDataSize, void *pData` | 3 |  |
| 5 | `SetPrivateData` | `REFGUID guid, UINT DataSize, const void *pData` | 3 |  |
| 6 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *pData` | 2 |  |
| 7 | `GetDataSize` | `` | 0 |  |
| 8 | `GetDesc` | `D3D11_QUERY_DESC *pDesc` | 1 | void 返回 |

### `IDXGIObject`（共 7 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |

### `IDXGIDeviceSubObject`（共 8 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetDevice` | `REFIID riid, void **device` | 2 |  |

### `IDXGIDevice`（共 12 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetAdapter` | `IDXGIAdapter **adapter` | 1 |  |
| 8 | `CreateSurface` | `const DXGI_SURFACE_DESC *desc, UINT surface_count, DXGI_USAGE usage, const DXGI_SHARED_RESOURCE *shared_resource, IDXGISurface **surface` | 5 |  |
| 9 | `QueryResourceResidency` | `IUnknown *const *resources, DXGI_RESIDENCY *residency, UINT resource_count` | 3 |  |
| 10 | `SetGPUThreadPriority` | `INT priority` | 1 |  |
| 11 | `GetGPUThreadPriority` | `INT *priority` | 1 |  |

### `IDXGIFactory`（共 12 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `EnumAdapters` | `UINT adapter_idx, IDXGIAdapter **adapter` | 2 |  |
| 8 | `MakeWindowAssociation` | `HWND window, UINT flags` | 2 |  |
| 9 | `GetWindowAssociation` | `HWND *window` | 1 |  |
| 10 | `CreateSwapChain` | `IUnknown *device, DXGI_SWAP_CHAIN_DESC *desc, IDXGISwapChain **swapchain` | 3 |  |
| 11 | `CreateSoftwareAdapter` | `HMODULE swrast, IDXGIAdapter **adapter` | 2 |  |

### `IDXGIFactory1`（共 14 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `EnumAdapters` | `UINT adapter_idx, IDXGIAdapter **adapter` | 2 |  |
| 8 | `MakeWindowAssociation` | `HWND window, UINT flags` | 2 |  |
| 9 | `GetWindowAssociation` | `HWND *window` | 1 |  |
| 10 | `CreateSwapChain` | `IUnknown *device, DXGI_SWAP_CHAIN_DESC *desc, IDXGISwapChain **swapchain` | 3 |  |
| 11 | `CreateSoftwareAdapter` | `HMODULE swrast, IDXGIAdapter **adapter` | 2 |  |
| 12 | `EnumAdapters1` | `UINT Adapter, IDXGIAdapter1 **ppAdapter` | 2 |  |
| 13 | `IsCurrent` | `` | 0 |  |

### `IDXGIFactory2`（共 25 个方法，连续校验=✅，来源 `dxgi1_2.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `EnumAdapters` | `UINT adapter_idx, IDXGIAdapter **adapter` | 2 |  |
| 8 | `MakeWindowAssociation` | `HWND window, UINT flags` | 2 |  |
| 9 | `GetWindowAssociation` | `HWND *window` | 1 |  |
| 10 | `CreateSwapChain` | `IUnknown *device, DXGI_SWAP_CHAIN_DESC *desc, IDXGISwapChain **swapchain` | 3 |  |
| 11 | `CreateSoftwareAdapter` | `HMODULE swrast, IDXGIAdapter **adapter` | 2 |  |
| 12 | `EnumAdapters1` | `UINT Adapter, IDXGIAdapter1 **ppAdapter` | 2 |  |
| 13 | `IsCurrent` | `` | 0 |  |
| 14 | `IsWindowedStereoEnabled` | `` | 0 |  |
| 15 | `CreateSwapChainForHwnd` | `IUnknown *pDevice, HWND hWnd, const DXGI_SWAP_CHAIN_DESC1 *pDesc, const DXGI_SWAP_CHAIN_FULLSCREEN_DESC *pFullscreenDesc, IDXGIOutput *pRestrictToOutput, IDXGISwapChain1 **ppSwapChain` | 6 |  |
| 16 | `CreateSwapChainForCoreWindow` | `IUnknown *pDevice, IUnknown *pWindow, const DXGI_SWAP_CHAIN_DESC1 *pDesc, IDXGIOutput *pRestrictToOutput, IDXGISwapChain1 **ppSwapChain` | 5 |  |
| 17 | `GetSharedResourceAdapterLuid` | `HANDLE hResource, LUID *pLuid` | 2 |  |
| 18 | `RegisterStereoStatusWindow` | `HWND WindowHandle, UINT wMsg, DWORD *pdwCookie` | 3 |  |
| 19 | `RegisterStereoStatusEvent` | `HANDLE hEvent, DWORD *pdwCookie` | 2 |  |
| 20 | `UnregisterStereoStatus` | `DWORD dwCookie` | 1 | void 返回 |
| 21 | `RegisterOcclusionStatusWindow` | `HWND WindowHandle, UINT wMsg, DWORD *pdwCookie` | 3 |  |
| 22 | `RegisterOcclusionStatusEvent` | `HANDLE hEvent, DWORD *pdwCookie` | 2 |  |
| 23 | `UnregisterOcclusionStatus` | `DWORD dwCookie` | 1 | void 返回 |
| 24 | `CreateSwapChainForComposition` | `IUnknown *pDevice, const DXGI_SWAP_CHAIN_DESC1 *pDesc, IDXGIOutput *pRestrictToOutput, IDXGISwapChain1 **ppSwapChain` | 4 |  |

### `IDXGISwapChain`（共 18 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetDevice` | `REFIID riid, void **device` | 2 |  |
| 8 | `Present` | `UINT sync_interval, UINT flags` | 2 |  |
| 9 | `GetBuffer` | `UINT buffer_idx, REFIID riid, void **surface` | 3 |  |
| 10 | `SetFullscreenState` | `WINBOOL fullscreen, IDXGIOutput *target` | 2 |  |
| 11 | `GetFullscreenState` | `WINBOOL *fullscreen, IDXGIOutput **target` | 2 |  |
| 12 | `GetDesc` | `DXGI_SWAP_CHAIN_DESC *desc` | 1 |  |
| 13 | `ResizeBuffers` | `UINT buffer_count, UINT width, UINT height, DXGI_FORMAT format, UINT flags` | 5 |  |
| 14 | `ResizeTarget` | `const DXGI_MODE_DESC *target_mode_desc` | 1 |  |
| 15 | `GetContainingOutput` | `IDXGIOutput **output` | 1 |  |
| 16 | `GetFrameStatistics` | `DXGI_FRAME_STATISTICS *stats` | 1 |  |
| 17 | `GetLastPresentCount` | `UINT *last_present_count` | 1 |  |

### `IDXGISwapChain1`（共 29 个方法，连续校验=✅，来源 `dxgi1_2.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetDevice` | `REFIID riid, void **device` | 2 |  |
| 8 | `Present` | `UINT sync_interval, UINT flags` | 2 |  |
| 9 | `GetBuffer` | `UINT buffer_idx, REFIID riid, void **surface` | 3 |  |
| 10 | `SetFullscreenState` | `WINBOOL fullscreen, IDXGIOutput *target` | 2 |  |
| 11 | `GetFullscreenState` | `WINBOOL *fullscreen, IDXGIOutput **target` | 2 |  |
| 12 | `GetDesc` | `DXGI_SWAP_CHAIN_DESC *desc` | 1 |  |
| 13 | `ResizeBuffers` | `UINT buffer_count, UINT width, UINT height, DXGI_FORMAT format, UINT flags` | 5 |  |
| 14 | `ResizeTarget` | `const DXGI_MODE_DESC *target_mode_desc` | 1 |  |
| 15 | `GetContainingOutput` | `IDXGIOutput **output` | 1 |  |
| 16 | `GetFrameStatistics` | `DXGI_FRAME_STATISTICS *stats` | 1 |  |
| 17 | `GetLastPresentCount` | `UINT *last_present_count` | 1 |  |
| 18 | `GetDesc1` | `DXGI_SWAP_CHAIN_DESC1 *pDesc` | 1 |  |
| 19 | `GetFullscreenDesc` | `DXGI_SWAP_CHAIN_FULLSCREEN_DESC *pDesc` | 1 |  |
| 20 | `GetHwnd` | `HWND *pHwnd` | 1 |  |
| 21 | `GetCoreWindow` | `REFIID refiid, void **ppUnk` | 2 |  |
| 22 | `Present1` | `UINT SyncInterval, UINT PresentFlags, const DXGI_PRESENT_PARAMETERS *pPresentParameters` | 3 |  |
| 23 | `IsTemporaryMonoSupported` | `` | 0 |  |
| 24 | `GetRestrictToOutput` | `IDXGIOutput **ppRestrictToOutput` | 1 |  |
| 25 | `SetBackgroundColor` | `const DXGI_RGBA *pColor` | 1 |  |
| 26 | `GetBackgroundColor` | `DXGI_RGBA *pColor` | 1 |  |
| 27 | `SetRotation` | `DXGI_MODE_ROTATION Rotation` | 1 |  |
| 28 | `GetRotation` | `DXGI_MODE_ROTATION *pRotation` | 1 |  |

### `IDXGISwapChain2`（共 36 个方法，连续校验=✅，来源 `dxgi1_3.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetDevice` | `REFIID riid, void **device` | 2 |  |
| 8 | `Present` | `UINT sync_interval, UINT flags` | 2 |  |
| 9 | `GetBuffer` | `UINT buffer_idx, REFIID riid, void **surface` | 3 |  |
| 10 | `SetFullscreenState` | `WINBOOL fullscreen, IDXGIOutput *target` | 2 |  |
| 11 | `GetFullscreenState` | `WINBOOL *fullscreen, IDXGIOutput **target` | 2 |  |
| 12 | `GetDesc` | `DXGI_SWAP_CHAIN_DESC *desc` | 1 |  |
| 13 | `ResizeBuffers` | `UINT buffer_count, UINT width, UINT height, DXGI_FORMAT format, UINT flags` | 5 |  |
| 14 | `ResizeTarget` | `const DXGI_MODE_DESC *target_mode_desc` | 1 |  |
| 15 | `GetContainingOutput` | `IDXGIOutput **output` | 1 |  |
| 16 | `GetFrameStatistics` | `DXGI_FRAME_STATISTICS *stats` | 1 |  |
| 17 | `GetLastPresentCount` | `UINT *last_present_count` | 1 |  |
| 18 | `GetDesc1` | `DXGI_SWAP_CHAIN_DESC1 *pDesc` | 1 |  |
| 19 | `GetFullscreenDesc` | `DXGI_SWAP_CHAIN_FULLSCREEN_DESC *pDesc` | 1 |  |
| 20 | `GetHwnd` | `HWND *pHwnd` | 1 |  |
| 21 | `GetCoreWindow` | `REFIID refiid, void **ppUnk` | 2 |  |
| 22 | `Present1` | `UINT SyncInterval, UINT PresentFlags, const DXGI_PRESENT_PARAMETERS *pPresentParameters` | 3 |  |
| 23 | `IsTemporaryMonoSupported` | `` | 0 |  |
| 24 | `GetRestrictToOutput` | `IDXGIOutput **ppRestrictToOutput` | 1 |  |
| 25 | `SetBackgroundColor` | `const DXGI_RGBA *pColor` | 1 |  |
| 26 | `GetBackgroundColor` | `DXGI_RGBA *pColor` | 1 |  |
| 27 | `SetRotation` | `DXGI_MODE_ROTATION Rotation` | 1 |  |
| 28 | `GetRotation` | `DXGI_MODE_ROTATION *pRotation` | 1 |  |
| 29 | `SetSourceSize` | `UINT width, UINT height` | 2 |  |
| 30 | `GetSourceSize` | `UINT *width, UINT *height` | 2 |  |
| 31 | `SetMaximumFrameLatency` | `UINT max_latency` | 1 |  |
| 32 | `GetMaximumFrameLatency` | `UINT *max_latency` | 1 |  |
| 33 | `GetFrameLatencyWaitableObject` | `` | 0 |  |
| 34 | `SetMatrixTransform` | `const DXGI_MATRIX_3X2_F *matrix` | 1 |  |
| 35 | `GetMatrixTransform` | `DXGI_MATRIX_3X2_F *matrix` | 1 |  |

### `IDXGISurface`（共 11 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `GetDevice` | `REFIID riid, void **device` | 2 |  |
| 8 | `GetDesc` | `DXGI_SURFACE_DESC *desc` | 1 |  |
| 9 | `Map` | `DXGI_MAPPED_RECT *mapped_rect, UINT flags` | 2 |  |
| 10 | `Unmap` | `` | 0 |  |

### `IDXGIAdapter`（共 10 个方法，连续校验=✅，来源 `dxgi.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `SetPrivateData` | `REFGUID guid, UINT data_size, const void *data` | 3 |  |
| 4 | `SetPrivateDataInterface` | `REFGUID guid, const IUnknown *object` | 2 |  |
| 5 | `GetPrivateData` | `REFGUID guid, UINT *data_size, void *data` | 3 |  |
| 6 | `GetParent` | `REFIID riid, void **parent` | 2 |  |
| 7 | `EnumOutputs` | `UINT output_idx, IDXGIOutput **output` | 2 |  |
| 8 | `GetDesc` | `DXGI_ADAPTER_DESC *desc` | 1 |  |
| 9 | `CheckInterfaceSupport` | `REFGUID guid, LARGE_INTEGER *umd_version` | 2 |  |

### `ID3D10Blob`（共 5 个方法，连续校验=✅，来源 `d3dcommon.h`）

| slot | 方法名 | 参数列表（不含 This） | argN | 备注 |
|---:|---|---|---:|---|
| 0 | `QueryInterface` | `REFIID riid, void **ppvObject` | 2 |  |
| 1 | `AddRef` | `` | 0 |  |
| 2 | `Release` | `` | 0 |  |
| 3 | `GetBufferPointer` | `` | 0 |  |
| 4 | `GetBufferSize` | `` | 0 |  |

## 6. 最常用槽位速查（供一眼核对）

- **IMFAttributes**：`GetItem`=**3**, `GetUINT32`=**7**, `GetGUID`=**10**, `GetBlob`=**15**, `SetItem`=**18**, `SetUINT32`=**21**, `SetUINT64`=**22**, `SetGUID`=**24**, `SetBlob`=**26**, `SetUnknown`=**27**
- **IMFMediaType**：`GetMajorType`=**33**, `IsEqual`=**35**
- **IMFMediaBuffer**：`Lock`=**3**, `Unlock`=**4**, `GetCurrentLength`=**5**, `SetCurrentLength`=**6**, `GetMaxLength`=**7**
- **IMFSample**：`GetBufferCount`=**39**, `GetBufferByIndex`=**40**, `ConvertToContiguousBuffer`=**41**, `AddBuffer`=**42**, `RemoveAllBuffers`=**44**, `GetTotalLength`=**45**, `SetSampleTime`=**36**, `SetSampleDuration`=**38**
- **IMF2DBuffer**：`Lock2D`=**3**, `Unlock2D`=**4**, `GetContiguousLength`=**7**, `GetPitch`=(未在该接口)
- **IMFTransform**：`GetInputStreamInfo`=**6**, `GetOutputStreamInfo`=**7**, `GetAttributes`=**8**, `GetInputAvailableType`=**13**, `GetOutputAvailableType`=**14**, `SetInputType`=**15**, `SetOutputType`=**16**, `GetInputStatus`=**19**, `GetOutputStatus`=**20**, `ProcessMessage`=**23**, `ProcessInput`=**24**, `ProcessOutput`=**25**
- **IMFDXGIBuffer**：`GetResource`=**3**, `GetSubresourceIndex`=**4**
- **IMFDXGIDeviceManager**：`LockDevice`=**5**, `UnlockDevice`=**9**, `OpenDeviceHandle`=**6**
- **IMFActivate**：`ActivateObject`=**33**
- **ICodecAPI**：`IsSupported`=**3**, `SetValue`=**9**
- **ID3D10Multithread**：`SetMultithreadProtected`=**5**
- **ID3D11Device**：`CreateBuffer`=**3**, `CreateTexture2D`=**5**, `CreateShaderResourceView`=**7**, `CreateRenderTargetView`=**9**, `CreateVertexShader`=**12**, `CreatePixelShader`=**15**, `CreateSamplerState`=**23**, `GetImmediateContext`=**40**
- **ID3D11DeviceContext**：`VSSetShader`=**11**, `PSSetShader`=**9**, `PSSetShaderResources`=**8**, `PSSetSamplers`=**10**, `VSSetConstantBuffers`=**7**, `PSSetConstantBuffers`=**16**, `IASetPrimitiveTopology`=**24**, `OMSetRenderTargets`=**33**, `RSSetViewports`=**44**, `Draw`=**13**, `Map`=**14**, `Unmap`=**15**, `UpdateSubresource`=**48**, `CopyResource`=**47**, `CopySubresourceRegion`=**46**, `ClearRenderTargetView`=**50**, `Flush`=**111**
- **IDXGISwapChain**：`Present`=**8**, `GetBuffer`=**9**, `ResizeBuffers`=**13**
- **IDXGISwapChain2**：`SetMaximumFrameLatency`=**31**, `GetFrameLatencyWaitableObject`=**33**
- **IDXGIFactory2**：`CreateSwapChainForHwnd`=**15**
- **IDXGIDeviceSubObject**：`GetDevice`=**7**
- **ID3D10Blob**：`GetBufferPointer`=**3**, `GetBufferSize`=**4**

## 7. 关键 C 导出函数与 `MFT_OUTPUT_DATA_BUFFER` 调用模板

### C 导出函数速查
| 函数 | DLL | 参数（按顺序） | 备注 |
|---|---|---|---|
| `MFStartup` | `mfplat.dll` | `Version=0x20070`（用常量表 `MF_VERSION` 的值），`dwFlags=0` | 进程启动一次，`MFShutdown()` 配对 |
| `MFTEnumEx` | `mfplat.dll` | `&catGuid, flags, &inTypeInfo, &outTypeInfo, &arrPtr, &count` | 6 参；返回 `arrPtr` 是 `IMFActivate*` 指针数组（第 i 个元素在 `arrPtr + i*8` 读取）。用完先对每个元素调 `Release`，再 `CoTaskMemFree(arrPtr)` |
| `MFCreateMediaType` | `mfplat.dll` | `&mediaTypePtr` | 建后调 `IMFMediaType::SetGUID` 设 `MF_MT_MAJOR_TYPE`/`MF_MT_SUBTYPE` |
| `MFCreateMemoryBuffer` | `mfplat.dll` | `sizeBytes, &bufPtr` | 建后 `Lock(&ptr, nil, nil)` → `copy` 写入 → `Unlock()` → `SetCurrentLength(n)` |
| `MFCreateSample` | `mfplat.dll` | `&samplePtr` | 建后 `AddBuffer(bufPtr)`，用完 `Release(sample)` 与 `Release(buf)`（Sample 内部已 AddRef buffer） |
| `MFCreateDXGIDeviceManager` | `mfplat.dll` | `&resetToken(uint32), &mgrPtr` | `ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, mgrPtr, 0)` 第 2 参传 manager 指针地址值（不是 `&mgrPtr`！是 `mgrPtr` 本身这个 COM 指针值） |
| `D3D11CreateDevice` | `d3d11.dll` | 10 参：`adapter=0, DriverType=1(HARDWARE), Software=0, Flags=0x20, pFeatureLevels=0, FeatureLevels=0, SDKVersion=7, &devPtr, &flOut, &ctxPtr` | 若指定 `adapter != 0` 则 `DriverType` 必须传 `0` (`D3D_DRIVER_TYPE_UNKNOWN`) |
| `D3DCompile` | `d3dcompiler_47.dll` | **11 参**：`srcBytesPtr, srcLen, 0, 0, 0, entryPtrUTF8, targetPtrUTF8, Flags1=0, Flags2=0, &codeBlobPtr, &errBlobPtr` | 成功后 `codeBlobPtr` 是 `ID3DBlob`（槽位 3=`GetBufferPointer()` 返回字节地址、槽位 4=`GetBufferSize()` 返回长度，用后立即 `Release`） |

### MFT `ProcessOutput` 纯 Go 内存结构（精确对齐 `MFT_OUTPUT_DATA_BUFFER`）
`MFT_OUTPUT_DATA_BUFFER` 总大小 **32 字节**（x64）：
- offset 0：`dwStreamID`（uint32，填 0）→ 4 字节 padding 到 offset 8
- offset 8：`pSample`（uintptr 指针，8B）
- offset 16：`dwStatus`（uint32，初值写 0）→ 4 字节 padding 到 offset 24
- offset 24：`pEvents`（uintptr，初值写 0，若 MFT 返回非 0 事件对象需 Release）

```go
type mftOutData struct {
    StreamID uint32
    _        uint32 // padding
    Sample   uintptr
    Status   uint32
    _        uint32 // padding
    Events   uintptr
}
// unsafe.Sizeof(mftOutData{}) == 32

// 调用 ProcessOutput（slot 25）：
// fn := vtableMethod(mft, 25)
// // 先查 GetOutputStreamInfo（slot 7）拿 dwFlags：
// //   若 flags 含 MFT_OUTPUT_STREAM_PROVIDES_SAMPLES：out.Sample = 0（MFT 自己分配并填回）
// //   若 flags 含 MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES 且不含 PROVIDES_SAMPLES：自己 MFCreateSample + MFCreateMemoryBuffer(所需大小) + SetSampleDuration 填进 out.Sample（调用后 Release 自己的引用，MFT 持有其 AddRef）
// out := mftOutData{StreamID: 0}
// var statusOut uint32
// r1, _, _ := syscall.SyscallN(fn, mft, 0 /*flags*/, 1 /*cOutputBufferCount*/, uintptr(unsafe.Pointer(&out)), uintptr(unsafe.Pointer(&statusOut)))
// hr := int32(r1)
// 根据 hr 分支：
//   hr == 0 (S_OK): 处理 out.Sample（用完后 Release(out.Sample)）；若 out.Events != 0 则 Release(out.Events)
//   uint32(hr) == 0xC00D6D72 (MF_E_TRANSFORM_NEED_MORE_INPUT): 该帧还没产出，继续喂下一帧 ProcessInput 或再试 ProcessOutput（不报错）
//   uint32(hr) == 0xC00D6D61 (MF_E_TRANSFORM_STREAM_CHANGE): 重新枚举 GetOutputAvailableType → SetOutputType(NV12) → 清空重建输出缓冲，然后重新 ProcessInput 该帧（Input sample 未消费时需重喂）或继续拉输出
```
**SetInputType / SetOutputType 顺序铁律**：先 `SetInputType` 成功 → `ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER=2, dxgiMgrPtr, 0)` → 再 `SetOutputType(NV12)`（微软 MF D3D11 解码器文档顺序）。若 `SetOutputType` 返回 `MF_E_INVALIDMEDIATYPE`（`0xc00d36e6`）或 `MF_E_TRANSFORM_TYPE_NOT_SET`，枚举 `GetOutputAvailableType(0, i)` 找到 NV12 那个 index 传入并补上 `MF_MT_FRAME_SIZE` / `MF_MT_FRAME_RATE`（部分 MFT 只接受它枚举出来的完整 media type——直接拿 `GetOutputAvailableType` 返回的 `IMFMediaType` 对象本身传给 `SetOutputType` 最省事！）。

### `D3D11CreateDevice` 之后拿 `IDXGIFactory2` 与创建 SwapChain 顺序
1. `dev` 调 `QueryInterface(IID_IDXGIDevice)` → `IDXGIDevice`（或直接 `dev.GetImmediateContext` 不需要，走 QI `IID_IDXGIDevice`）。
2. `dxgiDev` 调 `IDXGIDevice::GetAdapter`（槽位见上表）→ `adapter`。
3. `adapter` 调 `IDXGIAdapter::GetParent`（`IDXGIObject` 的 `GetParent`，槽位见 `IDXGIObject` 表，参数传 `IID_IDXGIFactory2` 和 `&factoryPtr`）→ 拿到与当前 GPU 匹配的 `IDXGIFactory2`！
4. `factory2` 调 `CreateSwapChainForHwnd`（槽位见 `IDXGIFactory2` 表，参数：`pDevice=dev 指针, hWnd, pDesc1=&DXGI_SWAP_CHAIN_DESC1, pFullscreenDesc=0, pRestrictToOutput=0, ppSwapChain=&swapPtr`）→ QI `IID_IDXGISwapChain2` 拿 `swap2` 调 `SetMaximumFrameLatency(1)` 和 `GetFrameLatencyWaitableObject()`。

### `MFSetAttributeSize` 在纯 Go 中的等价实现（直接从 `mfapi.h` inline 核实）
头文件 `mfapi.h` 中 `MFSetAttributeSize` 原始内联实现：
```c
return MFSetAttribute2UINT32asUINT64 (pattr, guid, uw, uh);
```
因此纯 Go 封装：`SetUINT64(attrs, MF_MT_FRAME_SIZE, (uint64(width)<<32)|uint64(height))`（宽度在高 32 位，高度在低 32 位）；读取时用 `(val >> 32)` 得宽、`(val & 0xffffffff)` 得高。`MF_MT_FRAME_RATE` 同理 `(num<<32)|den`。

