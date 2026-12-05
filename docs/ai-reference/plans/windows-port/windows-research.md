Read-only review of `main` at `9886269a`, 2026-11-10, by a subagent of the architecture session. Evidence for [the plan](../windows-port-plan.md); line numbers describe that snapshot, not HEAD.

The page-fetch helper agents delivered nothing, so every VERIFIED fact was read directly (raw GitHub files, GitHub API, forum raw text, swift.org, Microsoft Learn). Raw page copies were kept in the session scratchpad only.

## Summary

**Verdict.** The shared Swift package is the low-risk part. The WinUI 3 shell in Swift is viable, but there is no maintained ready-made binding, so Swiftium generates and maintains its own projection.

**Facts that most constrain the architecture**
- VERIFIED: Swift 6.4.2 is current on Windows, x64 and ARM64. Observation and Synchronization build for Windows; Swift Testing ships in the toolchain.
- VERIFIED: there is no cross-compiling from macOS (statement from June 2025, nothing newer found).
- VERIFIED: The Browser Company archived its binding packages in October 2025, its Windows lead left, and Arc shuts down on 2026-12-22. Only the generator `swift-winrt` is still live (last push 2026-10-02).
- VERIFIED: existing bindings target Windows App SDK 1.5 (the moreSwift fork, one maintainer) or 1.7 (archived). Microsoft supports only 2.x (2.6.5, 2026-11-02), and the generator scripts break on 1.8+ (open issue #263).
- VERIFIED: neither fork projects `SwapChainPanel`.
- VERIFIED: UI is built in code; there is no XAML compiler for Swift.
- VERIFIED: clean builds with the bindings take about 10 minutes (debug) and 20 minutes (release).
- VERIFIED (one forum report, April 2026): the bindings do not compile under Swift 6 concurrency checking; swift-cross-ui imports them with `@preconcurrency`.
- VERIFIED: `@MainActor` on Windows is the Dispatch main queue. Custom main executors are still an open proposal (swift-evolution PR 2654).
- VERIFIED: the working recipe is to own the Win32 message loop and drain `RunLoop.main` in it, as in The Browser Company's last `SwiftApplication.swift`.
- VERIFIED: Foundation on Windows has `CGFloat`, `CGPoint`, `CGSize`, `CGRect` only. There is no `CGAffineTransform`, `CGPath`, `CGContext`, `UndoManager` or `NSFileCoordinator`.
- VERIFIED: the `WinSDK` module exposes D3D11, D3D12, Direct2D, DXGI, D3DCompiler and WIC. It does not expose DirectWrite, SSPI/Schannel or ODBC.
- VERIFIED: OCCT 8.0.1 prebuilt Windows binaries are x64 only. C++ exceptions crossing into Swift terminate the program on Windows.
- VERIFIED: swift-nio-ssl has no Windows support (PR 567 open). SwiftNIO builds on Windows since July 2026, with fixes pending.
- VERIFIED: Swiftium's shaders are inline MSL in two files, compiled at run time. Slang's Metal target is still "experimental".
- UNVERIFIED: macros on Windows, mapped `Data` reads, MSIX from SwiftPM, the D3D11-over-D3D12 judgment, SSPI fit for TLS inside TDS, DirectWrite/CoreText outline equality.

**Top 5 risks**
1. **WinUI binding supply.** Fork `swift-winrt`, generate a small own projection, and keep it behind the shell shim.
2. **UI thread and concurrency.** Own the message loop, in one file that can be replaced later.
3. **Dev loop.** Long builds, Windows-only builds and a weaker debugger; keep tests headless in the package.
4. **Shim volume.** One C++ target with a C API for D3D11, DirectWrite, WIC and Schannel; own geometry types; own PDF writer.
5. **Native dependencies.** OCCT behind a C API, x64 first.

**Spikes, in order**
- S1: package, CLI and tests on Windows.
- S2: projection for Windows App SDK 2.x including `SwapChainPanel`. This is the only go/no-go for the shell decision.
- S3: message loop, `@MainActor` and `@Observable`.
- S4: D3D11 in a `SwapChainPanel`.
- S5: DirectWrite versus CoreText outlines.
- S6: OCCT.
- S7: TDS TLS through SSPI.
- S8: packaging and CI.

**Recommended choices.** D3D11; a hand-written HLSL twin of the MSL (no single-source option leaves the Apple renderer untouched); Winsock + Schannel for TDS; a pure Swift PDF writer.

---

# Full report: Swiftium on Windows, Swift package + WinUI 3 shell in Swift

Research date: 2026-11-10. Web research only; nothing installed, built or edited.

Tags: **[V]** verified today, source read. **[S]** seen only in a search-result summary today. **[U]** from memory, not checked today.

## 0. Verdict

- The Swift toolchain on Windows is a regularly released platform with an official workgroup. The shared package is the low-risk part.
- The WinUI 3 part has no maintained binding. What remains is the generator and a small community fork. Whoever ships a Swift + WinUI app in 2027 generates and maintains their own projection.
- MainActor on the UI thread, Direct3D in a `SwapChainPanel`, DirectWrite, WIC, OCCT and TLS for TDS each have a known recipe, but each needs a spike because almost none is documented for Swift.
- A C# or C++ WinUI shell over a Swift DLL is the vendor-supported shell and would be safer for the shell alone. It is worse for Swiftium as a whole: the `@Observable` editor state would cross a C ABI, and `@MainActor` does not work out of the box in a Swift DLL hosted by another runtime (section 4).

## 1. Swift toolchain on Windows

| Fact | Tag | Source |
|---|---|---|
| Latest is 6.4.2 (container tag `6.4.2-windowsservercore-ltsc2022`). 6.4.1 on 2026-10-12, 6.4.0 on 2026-09-14, 6.3 on 2026-03-24, 6.2 on 2025-09-15. Every release since 6.0 has x86_64 and arm64 installers. | V | https://www.swift.org/install/windows/ |
| Install: `winget install Swift.Toolchain` after Visual Studio 2022 Community with `Windows11SDK.22621`, `VC.Tools.x86.x64`, `VC.Tools.ARM64`. | V | same page |
| Windows workgroup: charter covers the distribution, Foundation/Dispatch on Windows, bridging best practices, debugging and profiling. Meets every two weeks. | V | https://www.swift.org/windows-workgroup/ |
| Swift 6.4: Swift Build is the default SwiftPM build engine on Linux, macOS and Windows. Debug-info overhaul completed; debug builds on Windows shrink. | V | https://www.swift.org/blog/swift-6.4-released/ (2026-09-15) |
| Swift 6.2: SwiftPM uses prebuilt swift-syntax for macros. 6.3 extends this to shared macro libraries. | V | https://www.swift.org/blog/swift-6.2-released/ , https://www.swift.org/blog/swift-6.3-released/ |
| `Observation` builds for Windows (`SWIFT_MODULE_DEPENDS_WINDOWS WinSDK`). `Synchronization` has `Mutex/WindowsImpl.swift`. | V | `stdlib/public/Observation/Sources/Observation/CMakeLists.txt` and `stdlib/public/Synchronization/CMakeLists.txt` in swiftlang/swift |
| Macros (so `@Observable`) work on Windows. | U | A 2023 forum thread said they did not work then. Check in S1. |
| Swift Testing is included in the Windows toolchain and runs alongside XCTest. 6.3 added image attachments on Windows. | V | https://github.com/swiftlang/swift-testing README, 6.3 release post |
| swift-winrt CI builds with `6.2-RELEASE`. The community bindings use `swift-tools-version: 5.10`. | V | swift-winrt README; https://github.com/moreSwift/swift-winui/blob/main/Package.swift |
| Debugging: VS Code extension with LLDB DAP works on Windows; LLDB got ConPTY support in 2026. Older reports (2024-2025) of broken output exist; an lldb-dap bug on mixed C++/Swift was filed January 2026. | S | https://forums.swift.org/t/swift-extension-community-office-hour-august-7-2026/88355 , https://lists.llvm.org/pipermail/llvm-bugs/2026-January/136607.html |
| Cross-compiling to Windows from macOS or Linux is not offered. The Swift SDK alone is insufficient; it needs the Windows SDK and MSVC toolset. | V | compnerd, 2025-06-08, https://forums.swift.org/t/how-do-you-compile-to-windows-from-ubuntu-linux-22-04/80348 |

SwiftPM on Windows:
- C and C++ targets and resources work. The binding package builds C targets and ships a DLL as a `.copy` resource, loaded from `swift-winui_CWinAppSDK.resources\`. **[V]**
- Binary targets: SE-0482 gives artifact bundles with static libraries on non-Apple platforms. Swift static libraries are a future direction. DLLs are not covered, per a forum reply; on Windows you link the import `.lib`. **[V]** https://forums.swift.org/t/swift-static-libraries-in-binary-targets-on-non-apple-platforms/86957 (2026-05-28), https://forums.swift.org/t/how-to-get-artifactbundles-working-on-windows/83165 (2025-11)
- Build time: "Clean debug builds currently take around 10 minutes and clean release builds currently take around 20 minutes" on a 12-core VM; `swift-uwp` alone is about 170k generated lines. **[V]** stackotter, 2026-05-28, thread 86957.
- The moreSwift repo holds 317 generated files, 20 MB of source. **[V]** (GitHub tree API)

## 2. Foundation and system modules on Windows

Read from `swiftlang/swift-corelibs-foundation` main today:

| Item | State on Windows | Tag |
|---|---|---|
| `CGFloat`, `CGPoint`, `CGSize`, `CGRect`, `CGRectEdge` | Defined in Foundation (`CGFloat.swift`, `NSGeometry.swift`). `CGRect` has `insetBy`, `union`, `intersection`, `intersects`, `offsetBy`, `divided`, `standardized`, `integral`, `contains`. | V |
| `CGAffineTransform`, `CGVector`, `CGPath`, `CGColor`, `CGContext` | **Not defined.** Only `AffineTransform` / `NSAffineTransform`. | V |
| `UndoManager` | **No source file in the repo.** | V |
| `NSFileCoordinator`, file presenters | **Absent.** | V |
| `FileManager` | Present, with a separate `FileManager+Win32.swift`. | V |
| `URLSession` | Present in `FoundationNetworking` (separate import). | V |
| `UserDefaults`, `Bundle`, `Process`, `FileHandle`, `RunLoop`, `Timer`, `NSCache`, `Progress`, `NSKeyedArchiver` | Source files present; behaviour on Windows not tested. | V (existence) |
| `Data(contentsOf:options: .mappedIfSafe)` really mapping | Unknown. | U, check in S1 |
| `import simd` | Apple SDK module, not on Windows. Stdlib `SIMD2/3/4` exist everywhere; matrices and quaternions do not. | U |
| `CryptoKit` | Use swift-crypto. README: "suitable for use on Linux and ARM64 Windows platforms" (x64 not stated). | V https://github.com/apple/swift-crypto |
| `Compression`, `UniformTypeIdentifiers`, `os` signposts, `Network`, `Security` | No Windows equivalents in the toolchain. zlib must be vendored. | U |
| `Dispatch` | Present; it backs `MainActor` on Windows. | V |

Swiftium impact (grep of `SwiftiumKit/Sources` today, file counts):

| API | Files |
|---|---|
| mapped `Data` reads | 11 |
| `import CryptoKit` | 10 |
| `CGPath` | 9 |
| `CGContext` | 8 |
| `CTFont` | 8 |
| `UserDefaults` | 8 |
| `import simd` | 4 |
| `CGAffineTransform` | 3 |
| `import Compression` | 2 |
| `import Network` | 2 |
| `import Security` | 2 |
| `UndoManager` | 1 |
| `NSFileCoordinator` | 1 |

## 3. Swift + WinUI 3: state of the bindings

### 3.1 The Browser Company repos (GitHub API, 2026-11-10) **[V]**

| Repo | Archived | Last push | Notes |
|---|---|---|---|
| `thebrowsercompany/swift-winrt` (generator, C++) | no | 2026-10-02 | 863 stars, 14 open issues, release v0.1.396 (2026-03-11). |
| `swift-winui` | yes | 2025-10-16 | README: "outdated snapshot ... provided for illustration purposes ... we recommend using swift-winrt directly to generate your own projections". Targets Windows App SDK 1.7.250909003. "Only x64 architecture is supported for now". |
| `swift-windowsappsdk`, `swift-windowsfoundation`, `swift-uwp`, `swift-cwinrt` | yes | 2025-10-16 | Archived with local path dependencies, so they do not resolve as remote packages (issue #238, 2026-02-25). |
| `windows-samples` | yes | 2024-12-04 | |

Context:
- "stevenbrix (I am aware that he is no longer with TBCNY)". **[V]** swift-winrt issue #263, 2026-05-12.
- Arc shuts down 2026-12-22 (announced 2026-10-22); the company was bought by Atlassian in 2025. **[V]** https://www.theregister.com/a/5305114
- Dia for Windows: a signup page since March 2026, no release found. **[S]**
- Issue #263 (open, no answer): generation scripts break with Windows App SDK 1.8+ because the NuGet layout changed. **[V]**
- Open issues from October 2026: #271 "Generated string property getters never free the returned HSTRING"; #273 boxed values come back as `IInspectable`. Also #252, a compiler-crash workaround. **[V]**
- "Due to SPM limitations and the current state of swift-winrt, not all APIs can be generated as this causes export limit issues." **[V]** swift-winui README. The moreSwift fork made every product `.static`.
- "One problem of current swift-winrt projection of TBC is that can't build WinUI package with Swift 6 concurrent check." **[V]** rayman-zhao, 2026-04-16, thread 86049.

### 3.2 Windows App SDK lifecycle **[V]**
https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/release-channels

| Line | Released | Latest patch | Support |
|---|---|---|---|
| 2.0 | 2026-04-29 | 2.6.5 (2026-11-02) | Current, until 2027-04-29 |
| 1.8 | 2025-09-09 | 1.8.260921001 | Maintenance, ended 2026-09-24 |
| 1.7 | 2025-03-18 | | Out of support since 2026-03-18 |
| 1.5 | 2024-02-29 | | Out of support |

Every existing Swift binding targets an unsupported Windows App SDK, and the generator does not handle 1.8+ without script fixes.

### 3.3 Who else maintains bindings **[V]**
- `moreSwift/swift-winui`: fork, active (last push 2026-11-09, tag v0.2.2), one maintainer. Generated with swift-winrt 0.5.0 against Windows App SDK 1.5. Ships x64 and arm64 bootstrap DLLs. About 90 projected types (Button, Grid, ListView, NavigationView, MenuBar, TextBox, SplitView, Canvas, Path, ...). No `SwapChainPanel`, `TreeView`, `TabView`, `CommandBar`. https://github.com/moreSwift/swift-winui/blob/main/Support/WinUI/projections.json
- `moreSwift/swift-cross-ui`: SwiftUI-like framework with a WinUI backend, 1792 stars, 225 open issues, last push 2026-11-08.
- `tristanlabelle/swift-winrt`: alternative generator, last push 2025-05-25. Dormant.
- `compnerd/swift-win32` (2026-10-20), `compnerd/swift-com` (2026-10-14), `compnerd/swift-winmd` (2026-09-01): alive, low activity.
- `TwirlySeal/windows-kit`: new generator announced 2026-07-18; interfaces generated, interop layer not done. https://forums.swift.org/t/windows-kit-a-new-swift-projection-for-windows-apis/88363
- `ktraunmueller/winrt-monorepo`: a derived copy of the Browser Company repos for an app in development. Evidence that people fork and regenerate.

### 3.4 Where the platform is going **[V]**
"A Vision for COM Interoperability in Swift", compnerd, 2026-04-15, 92 posts, last post today: https://forums.swift.org/t/pitch-a-vision-for-com-interoperability-in-swift/86049
- A `@COM` attribute: compiler lays out vtables, `QueryInterface` as `as?`, ARC for `AddRef/Release`, `HRESULT` to `throws`. WinRT planned as a library layer on top.
- "Some of the compiler pieces are already landing behind an experimental flag" (compnerd, 2026-07-20).
- "The COM interop work that has landed so far involves extensive changes throughout the entire compiler" (Slava Pestov, 2026-11-06, raising a maintenance concern).
- compnerd: "the existing BCNY projection is built on earlier work of mine, and my plan for it is to move onto the `@COM` support plus swift-winmd."
- The toolchain's platform folder now has `winrt.modulemap`, `SwiftWinRT.h` and `WinSDK.apinotes`.

This is a vision, not a shipped feature. It means the binding layer chosen now will be replaced within a few years, so keep it behind the shell shim.

### 3.5 How a Swift WinUI app is built **[V]** (from the binding sources)
- UI is built in code. The app class implements `IXamlMetadataProvider` by forwarding to `XamlControlsXamlMetaDataProvider` and merges `XamlControlsResources()`. https://github.com/moreSwift/swift-winui/blob/main/Sources/WinUI/Application/SwiftApplication.swift
- Subclassing WinUI classes in Swift works, and events use `addHandler` closures.
- Data binding to Swift objects: not found in any source read. **[U]** Assume none; drive controls from `@Observable` state.
- Native interop interfaces are reached by `QueryInterface` plus a C vtable call: `window._inner.perform(as: __x_ABI_CMicrosoft_CUI_CXaml_CIWindowNative.self) { pThis in pThis.pointee.lpVtbl.pointee.get_WindowHandle(pThis, nil) }`. The same pattern serves `ISwapChainPanelNative`. https://github.com/moreSwift/swift-cross-ui/blob/main/Sources/WinUIBackend/WinUIBackend.swift
- Deployment in both forks is unpackaged and framework-dependent: load `Microsoft.WindowsAppRuntime.Bootstrap.dll` and call `MddBootstrapInitialize2`. The last Browser Company snapshot adds a `windowsAppSdkSelfContained` switch. MSIX from a SwiftPM build is not covered by any source read. **[U]**
- Workarounds visible in swift-cross-ui: ListView item identity ("incorrect instances ... crashes stuff"), "Having empty paths in the geometry group causes rendering it to silently crash", private `Microsoft.Internal.FrameworkUdk.dll` exports for HWND conversion.

Real apps: Arc for Windows (being shut down), SwiftCrossUI apps, one app in development on a derived monorepo. No other large shipped product found.

## 4. `@MainActor` and the WinUI UI thread

Facts **[V]**:
- On non-Darwin platforms the main executor is the Dispatch main queue, and its initialisation calls `dispatchMain()`. https://forums.swift.org/t/swift-concurrency-mainactor-does-not-execute-when-swift-dll-is-called-from-net-on-windows/88469 (2026-07-23 to 2026-08-05, Swift 6.3.2)
- In a Swift DLL hosted by .NET, `Task { @MainActor in ... }` never runs. The reporter's fix was to remove `@MainActor` from everything the C# side touches.
- "Custom Main and Global Executors" is still an open swift-evolution PR (#2654, created 2025-01-16, updated 2026-09-15). A forum post says an implementation is usable through SPI on recent toolchains. https://github.com/swiftlang/swift-evolution/pull/2654
- `swiftlang/swift-platform-executors` (pushed 2026-11-09, "under active development") has `Win32EventLoopExecutor` and `Win32ThreadPoolExecutor`. Replacing the default main executor is possible "once the relevant Swift Evolution proposal lands". There is no DispatcherQueue executor.
- Alastair Houghton, 2025-04-24: "You could easily build the DispatcherQueue one on top of the Win32 one by calling `ContentPreTranslateMessage(&msg)` from the delegate ... I'm not sure we'd want the DispatcherQueue implementation to be part of Swift Concurrency itself." https://forums.swift.org/t/pitch-custom-main-and-global-executors/77247
- `_dispatch_main_queue_callback_4CF` is explicitly unsupported; the supported drain is `RunLoop.current.run(mode: .default, before: Date.now)` or `limitDate`.

Recipes in real code **[V]**:
1. **Own the message loop** (The Browser Company, October 2025). `Application.startWithCustomRunLoop`, then a `PeekMessageW` loop with `ContentPreTranslateMessage` and `TranslateMessage`/`DispatchMessageW`. After that, `RunLoop.main.limitDate(forMode: .default)` until no timer is due, then `MsgWaitForMultipleObjects`. https://github.com/thebrowsercompany/swift-winui/blob/main/Sources/WinUI/Application/SwiftApplication.swift (`startWithCustomRunLoop` is not in the moreSwift fork.)
2. **MainRunLoopTickler** (older, still in the moreSwift fork). A `WH_CALLWNDPROCRET` hook and a `SetTimer` call `RunLoop.main.limitDate`, polling with a 50 ms to 1 s idle delay. Its own author called it "a less than ideal solution".
3. `dispatcherQueue.tryEnqueue { MainActor.assumeIsolated(action) }` for hops from background threads (swift-cross-ui).

Recommendation: recipe 1, in one file, so it can be swapped for an executor factory later.

## 5. Direct3D from Swift

- The `WinSDK` module map covers `d3d11*.h`, `d3d12.h`, `d2d1*.h`, DXGI, `d3dcompiler.h` and `wincodec.h`. `dwrite.h` is not in it, nor are ODBC, SSPI or Schannel headers. **[V]** https://github.com/swiftlang/swift/blob/main/stdlib/public/Platform/um.modulemap
- Calling COM from Swift today means C-style `lpVtbl` calls. With C++ interop enabled on the target, the `lpVtbl` member disappears. **[V]** https://forums.swift.org/t/winsdk-com-interop-value-of-type-iinitializewithwindow-has-no-member-lpvtbl/82760 (2025-10)
- SwapChainPanel: create the swap chain with `IDXGIFactory2::CreateSwapChainForComposition`, query the panel for `ISwapChainPanelNative` (WinUI 3 version in `microsoft.ui.xaml.media.dxinterop.h`), call `SetSwapChain`. **[S]** No Swift sample exists.
- Existing Swift D3D code: GateEngine (Windows listed with a warning mark, last push 2026-03-02). **[V]** https://github.com/STREGAsGate/GateEngine . Nothing reusable as a library.
- Swiftium's shaders are inline MSL compiled at run time (`makeLibrary(source:)` in `MetalPCBRenderer.swift` and `MetalPCB3DRenderer.swift`). **[V]** The Windows equivalent is inline HLSL compiled with `D3DCompile` at run time, with no build-time shader step. `dxc`/`fxc` in a SwiftPM plugin was not checked. **[U]**

**D3D11, not D3D12.** **[U]** (engineering judgment)
- For instanced quads, MSAA, a glyph atlas and layer compositing, D3D11 has everything with far less code: no descriptor heaps, no manual resource states, no fences.
- MSAA is an offscreen multisampled target resolved into the flip-model swap chain.
- Direct2D and DirectWrite sit on D3D11/DXGI surfaces.
- D3D12 pays off only for heavy multi-threaded submission.

**Put D3D11, DXGI, DirectWrite and WIC behind one small C++ file with a C API**, built as a SwiftPM C++ target like Earcut and Clipper2. DirectWrite is absent from the Swift module map and needs a COM callback object (my recollection is that it has no C interface at all, not checked); `lpVtbl` code in Swift is verbose.

## 6. Cross-API alternatives

| Option | State | Fit with "Apple stays on real Metal, unchanged" |
|---|---|---|
| Two renderers, two shader sets (MSL kept, HLSL by hand) | Nothing to adopt | Fits. Two files of inline shaders to port; share struct layouts and golden images. Recommended. |
| Slang as single source | README today: D3D11 and D3D12 "supported", Metal "experimental". **[V]** https://github.com/shader-slang/slang | Replaces the MSL source and adds a compiler on both platforms. Reject for now. |
| HLSL to DXIL to Metal Shader Converter | Takes DXIL only; needs macOS 14 / iOS 17 and argument buffers tier 2. **[S]** https://developer.apple.com/metal/shader-converter | Changes Apple's shaders and binding model. Reject. |
| HLSL to SPIR-V to SPIRV-Cross to MSL | Used by SDL_shadercross. **[S]** | Same objection. |
| SDL3 GPU API | Metal + D3D12 + Vulkan; shaders per backend (SDL_shadercross last push 2026-09-03). **[S]** | Replaces the Apple renderer. Reject. |
| WebGPU via Dawn (`adobe/swan`) | Swift bindings for macOS and Windows, v0.0.x, "a subset ... well tested". **[V]** https://github.com/adobe/swan | Replaces the Apple renderer; very young. Reject. |
| wgpu-native from Swift | No Swift binding found. **[S]** | |
| ANGLE, bgfx | Not researched. **[U]** | Replace the Apple renderer. |
| Metal on Windows | None exists. **[U]** | |

No option keeps one shader source without touching the Apple renderer.

## 7. Text on Windows

- DirectWrite gives outlines through `IDWriteFontFace::GetGlyphRunOutline` into a geometry sink, metrics through `GetDesignGlyphMetrics`, and discovery through `IDWriteFactory::GetSystemFontCollection`. **[U]** It goes through the C++ shim.
- Determinism: unhinted outlines in design units come from the font file, so CoreText and DirectWrite agree for the same file. They differ in fallback, synthesized styles and installed fonts. Bundle the fonts for identical results. **[U]**
- HarfBuzz + FreeType would be one implementation on both platforms, but they are two new dependencies and change the Apple side. A pure Swift `glyf`/`cmap`/`hmtx` reader does not cover CFF or shaping.

## 8. PDF and images on Windows

- Windows has no equivalent of a CoreGraphics PDF context. `ID2D1PrintControl` feeds the XPS print pipeline, not a PDF file, and rasterises unsupported commands at 150 dpi by default. **[S]** https://learn.microsoft.com/en-us/windows/win32/api/d2d1_1/nn-d2d1_1-id2d1printcontrol
- "Microsoft Print to PDF" is a printer driver with no control over output. `Windows.Data.Pdf` only reads. Win2D has no PDF writer. PDFium can create documents but is a large binary. **[U]**
- Recommended: a small Swiftium PDF writer in pure Swift (paths, fills, strokes, clipping, transforms, text as outlines or embedded TrueType), in the shared package and testable on the Mac. Whether Apple also switches to it is the owner's call.
- Images: WIC is in the Swift module map; decode and encode through the shim. **[V]** (header presence)

## 9. OCCT, zlib, SQLite

- OCCT 8.0.1 was released 2026-07-30 with prebuilt Windows packages; all assets are `vc14-64` (x64). No ARM64 Windows binaries. **[V]** https://github.com/Open-Cascade-SAS/OCCT/releases
- C++ interop on Windows uses the Microsoft C++ standard library only. Specialisations of `std::shared_ptr` and `std::unique_ptr` are "not supported on Windows". C++ exceptions crossing into Swift terminate the program. **[V]** https://www.swift.org/documentation/cxx-interop/status/
- Keep OCCT behind a C API on Windows (catch in C++, return error codes).
- Linking: import libraries through `linkerSettings` or a static-library artifact bundle; the packaging step copies the DLLs next to the executable.
- zlib: vendor the sources. SQLite: vendor the amalgamation. `winsqlite3.dll` exists in Windows 10+, but its version follows the OS. **[U]**

## 10. TDS 7.4 client without Network.framework / Security

- SwiftNIO: all non-test targets build since July 2026 and Windows unit tests run in CI (#3649, #3680). Ten correctness PRs were still open in October 2026. **[V]** https://github.com/apple/swift-nio/pulls?q=is%3Apr+windows+in%3Atitle
- swift-nio-ssl: "Add support for Windows" (#567) open since 2025-11-04. Not supported. **[V]**
- Options in order:
  1. Winsock + Schannel through SSPI in the C++ shim. SSPI is buffer-based, which fits TLS wrapped in TDS prelogin packets. No new dependency. **[U]**
  2. ODBC (`msodbcsql`): a separate driver install and a second code path to test. **[U]**
  3. swift-nio + swift-nio-ssl: not ready.
- Neither SSPI nor ODBC headers are in the Swift module map. **[V]**

## 11. CI and dev loop

- Build and test on Windows only.
- Apple silicon Macs: Windows 11 ARM64 in a VM with the arm64 toolchain. **[V]** toolchain exists; **[U]** VM workflow. OCCT has no ARM64 prebuilt, so either build it or run the x64 app under emulation.
- GitHub Actions Windows runners with the Swift toolchain (swift-winrt's CI does this). **[V]** Specific setup actions not checked. **[U]**
- Keep the generated bindings in their own rarely changed package.
- UI testing on Windows and MSIX signing from a SwiftPM build: not researched to a verified level. **[U]**

## 12. Risks, mitigations, spikes

### Top 5 risks
1. **WinUI binding supply.** Archived packages, a departed maintainer, a one-person fork on 1.5, and scripts broken for 1.8+, while only 2.x is supported. *Mitigation:* fork `swift-winrt`, generate only the controls used including `SwapChainPanel`, commit the generated code in a separate package, and keep all WinUI calls behind the shell shim.
2. **UI thread and concurrency.** `@MainActor` is the Dispatch main queue, custom main executors are not accepted, and the bindings are not in Swift 6 mode. *Mitigation:* own the message loop, `@preconcurrency import`, one file to replace later.
3. **Dev loop.** 10 to 20 minute clean builds, a weaker debugger, Windows-only builds, a Mac-based team. *Mitigation:* headless package and CLI tests on Windows CI, a thin shell, prebuilt bindings.
4. **Volume of platform shims.** No `CGAffineTransform`/`CGPath`/`CGContext`, no `simd` module, no DirectWrite or SSPI in the module map, no native PDF writer, no `UndoManager`, no `NSFileCoordinator`. *Mitigation:* Swiftium geometry and matrix types, one C++ shim target with a C API, own PDF writer.
5. **Native dependencies and architectures.** OCCT is x64 only, C++ interop has limits, swift-nio-ssl is missing. *Mitigation:* C API around OCCT, x64 first, SSPI for TLS.

### Spikes, ordered by risk

| # | Spike | Proves |
|---|---|---|
| S1 | Build Model, Formats, Derived, Session, the CLI and their tests on Windows x64 with Swift 6.4.2 in Swift 6 mode. | Foundation gaps, macros, mapped `Data`, C/C++ targets, test runner. |
| S2 | Generate a projection for Windows App SDK 2.x (fall back to 1.8, then 1.7) with about 20 controls plus `SwapChainPanel`; unpackaged hello app. | Whether a supported SDK is reachable. Go/no-go for risk 1. |
| S3 | In that app: own message loop, `Task { @MainActor }` from a background thread, an `@Observable` model updating a control, app target in Swift 6 mode. | Risk 2. |
| S4 | `SwapChainPanel` + D3D11 through the shim: instanced quads, runtime `D3DCompile`, MSAA resolve, resize and DPI change, pointer input. | The canvas path. |
| S5 | DirectWrite outlines for one bundled font against CoreText outlines of the same font. | Text determinism. |
| S6 | OCCT 8.0.1 x64 DLLs behind the C API, linked by SwiftPM; read one STEP file. | Risk 5. |
| S7 | TDS prelogin + TLS through SSPI against a test SQL Server. | Section 10. |
| S8 | Self-contained Windows App SDK or runtime installer, MSIX, signing, CI on a Windows runner. | Shipping. |

S1 and S2 can run in parallel. S2 failing is the only result that should reopen the shell decision.

### If a different shell were considered
- **C# WinUI 3 shell + Swift DLL over a C ABI.** It has first-party XAML tooling, binding and packaging. The editor's `@Observable` state must be flattened across the ABI, and `@MainActor` needs the same run-loop work inside a foreign host. A proof of concept by Cascable needed two wrapper layers. **[S]** https://github.com/Cascable/swift-on-windows-poc
- **SwiftCrossUI.** Less shell code, but a young dependency (225 open issues) on the same 1.5 bindings, and a new dependency needs the owner's approval.

Neither removes the D3D, DirectWrite, PDF, OCCT or TLS work.
