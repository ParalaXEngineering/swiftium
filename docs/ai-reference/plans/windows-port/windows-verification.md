Read-only web verification, 2026-11-10, by a subagent of the architecture session (second pass on the items the first Windows research left unverified). Tags: V = source read, S = search excerpt only, U = not checked. Evidence for [the plan](../windows-port-plan.md).

# Windows port: verification of open items

## 1. DirectWrite vs CoreText outlines
**Answer:** the outlines come from the font file, but the geometry sink only accepts lines and cubic curves. TrueType quadratics therefore arrive converted to cubics. Whether hinting is applied is not documented. Ask for the outline at `emSize = designUnitsPerEm` to get design coordinates. Swift needs a C++ shim or a C header taken from mingw.
- `GetGlyphRunOutline(emSize, …, IDWriteGeometrySink*)` takes emSize as "the logical size of the font in DIP units". The page says nothing about hinting. V, https://learn.microsoft.com/en-us/windows/win32/api/dwrite/nf-dwrite-idwritefontface-getglyphrunoutline (page dated 2018-12-05)
- In `dwrite.h`, `IDWriteGeometrySink` is a typedef of `ID2D1SimplifiedGeometrySink`. V, Windows SDK 10.0.16299 `dwrite.h` line 1037 (copy at github.com/tpn/winsdk-10)
- That sink "does not contain quadratic bezier curves or arcs" and has only `AddBeziers` (cubic) and `AddLines`. V, https://learn.microsoft.com/en-us/windows/win32/api/d2d1/nn-d2d1-id2d1simplifiedgeometrysink
  - A spike comparing DirectWrite to CoreText must raise CoreText's quadratic segments to cubics before comparing (exact up to float rounding).
  - CFF fonts are cubic on both sides.
- The cairo developers say `GetGlyphRunOutline` "only takes a height and returns a hinted outline". Their unhinted path is to fetch at the em size and rescale. V for the statement, but it is third-party: https://gitlab.freedesktop.org/cairo/cairo/-/merge_requests/444 (2023-02-04)
- Swift access:
  - The Windows SDK `dwrite.h` is C++ only (`interface … IDWriteFontFace : public IUnknown`, no C vtable). V, same SDK copy.
  - mingw-w64's `dwrite.h` does have C vtables (`IDWriteFontFaceVtbl`). V, https://raw.githubusercontent.com/mingw-w64/mingw-w64/master/mingw-w64-headers/include/dwrite.h
  - The sink is a callback object, so either Swift builds a vtable by hand or a C++ shim does it. The shim is the cleaner choice (my judgment).
- Y-axis direction of DirectWrite outlines: U.

## 2. TLS inside TDS through SChannel
**Answer:** yes. The handshake is a buffer exchange, and an open-source TDS client already runs on SChannel this way (tiberius). TDS 8 "strict" puts TLS first, before any TDS packet, but it needs SQL Server 2022 or later.
- The MS-TDS spec says each TLS message during the handshake MUST travel inside PRELOGIN (0x12) packets. V (search excerpt of the MS-TDS spec, https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/)
- tiberius (Rust) has `TlsPreloginWrapper`: while `pending_handshake` is set, outgoing data goes out as `PacketType::PreLogin`. Its default features are `["tds80","winauth","native-tls"]`. V, https://raw.githubusercontent.com/prisma/tiberius/main/src/client/tls.rs and `Cargo.toml` (main, 2026-11-10)
- On Windows, `native-tls` depends on the `schannel` crate (`[target.'cfg(target_os = "windows")'] schannel = "0.1.28"`). V, rust-native-tls `Cargo.toml`
- schannel-rs `tls_stream.rs` drives `InitializeSecurityContextW` with `SECBUFFER_TOKEN` / `SECBUFFER_EXTRA` memory buffers, plus `DecryptMessage`. This is the exact recipe to copy into a C shim. V, https://raw.githubusercontent.com/steffengy/schannel-rs/master/src/tls_stream.rs
- TDS 8 / strict: "TCP handshake ➡️ TLS handshake ➡️ TDS prelogin (encrypted)". Supported by SQL Server 2022 (16.x), Azure SQL Database and Managed Instance. Strict mode allows TLS 1.3; TDS 7.x allows TLS only up to 1.2. V, https://learn.microsoft.com/en-us/sql/relational-databases/security/networking/tds-8 (page 2026-07-14)
- Implication: plain TLS over the socket covers only 2022+ servers. Older servers still need the wrapped 7.x path.
- Current path of SqlClient's managed `SslOverTdsStream`: not found. U.

## 3. Macros on Windows
Answer: very probably they work, because the toolchain and swift-syntax are both built and tested on Windows. The catch: no swift-syntax prebuilts for Windows after 6.1, so custom macros pay a source build of swift-syntax.
- The Windows build script builds the compiler with `SWIFT_BUILD_SWIFT_SYNTAX = "YES"` and `SWIFT_ENABLE_EXPERIMENTAL_OBSERVATION = "YES"`, and builds `TestingMacros.dll` and `swift-plugin-server.exe`. V, https://raw.githubusercontent.com/swiftlang/swift/main/utils/build.ps1
- swift-syntax CI runs `swift test` on `windows-2022`, skipping Swift 5.9 to 6.1. V, swift-syntax `.github/workflows/pull_request.yml` (main)
- "There was one manifest (6.1) that included windows and linux, but since then they only include arm and x86 macOS." Prebuilts are "pretty much still an experimental feature" (dschaefer2, 2026-06-22). V, https://forums.swift.org/t/swift-syntax-prebuilts/87601
- A Release-mode hang when compiling swift-syntax on Windows was reported on 5.9.2. Not checked on 6.x. U, https://forums.swift.org/t/compiling-a-macro-target-on-windows-in-release-mode-hangs-the-compiler/69891
- Still needs spike S1: `@Observable` and `@Test` running on 6.4.2. U.

## 4. Packaging and signing
Answer: unpackaged deployment is either framework-dependent (bootstrapper plus Microsoft's runtime installer, chained into the setup) or self-contained (runtime files copied next to the exe). The Swift runtime ships as an MSM to merge into an MSI. For signing, plan on an OV certificate or Azure Artifact Signing.
- Framework-dependent unpackaged: initialise with the Bootstrapper API; deploy the runtime with `WindowsAppRuntimeInstall` (`--quiet`), chained from the app's setup, or install its MSIX packages directly; the VC++ Redistributable is required. V, https://learn.microsoft.com/en-us/windows/apps/windows-app-sdk/deploy-unpackaged-apps (2026-05-29)
- Self-contained: `WindowsAppSDKSelfContained`. For unpackaged apps, "the Windows App SDK dependencies are copied next to the .exe … xcopy-deploy … or include them in a custom installer". It needs UndockedRegFreeWinRT initialisation, and it is not serviceable: SDK fixes reach users only with a new app release. V, https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/self-contained-deploy/deploy-self-contained-apps and https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/deploy-overview (both 2026-10-02)
- These are MSBuild properties, so a SwiftPM build would have to reproduce them by hand. Inference, U.
- Swift runtime: "The redistributable is a MSM that you can integrate into your MSI" (compnerd, 2025-09-05). A static SDK existed in snapshots from 2025-11-03 ("things should be usable"), but libdispatch and libclosure may still be DLLs. V, https://forums.swift.org/t/upcoming-changes-to-windows-swift-sdks/81313. Static SDK in the 6.4.2 release: U.
- Signing, from Microsoft's table: Azure Artifact Signing about $9.99/month (organisations in USA, Canada, EU, UK); OV certificate $150-300/year; EV $400+/year, "no longer recommended specifically for SmartScreen bypass"; the Store re-signs MSIX for free; SmartScreen reputation builds over time. V, https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/code-signing-options (2026-10-29)
- An MSIX built from SwiftPM output with makeappx and signtool: no source found. U.

## 5. D3D11 in a SwapChainPanel
Answer: create a flip-model swap chain with `CreateSwapChainForComposition`, query the panel for `ISwapChainPanelNative` and call `SetSwapChain` on the UI thread. Handle DPI through `CompositionScaleChanged`. One Rust binding exists.
- `CreateSwapChainForComposition`: flip model only (`DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL`) and `DXGI_SCALING_STRETCH`; accepts a D3D11 device. V, https://learn.microsoft.com/en-us/windows/win32/api/dxgi1_2/nf-dxgi1_2-idxgifactory2-createswapchainforcomposition
- `SwapChainPanel` (WinUI 3): cast to `IUnknown`, `QueryInterface` for `ISwapChainPanelNative`, then `SetSwapChain`. "Swap chains must run on the main UI thread." Listen to `CompositionScaleChanged` and read `CompositionScaleX/Y` to render crisply. Content is not stretched on resize. No transparency or backdrop effects. At most four swap chains recommended. Input can move to background threads with `CreateCoreIndependentInputSource`. V, https://learn.microsoft.com/en-us/windows/windows-app-sdk/api/winrt/microsoft.ui.xaml.controls.swapchainpanel
- Interface declared in `microsoft.ui.xaml.media.dxinterop.h`; needs Windows App SDK 0.5 or later. V, https://learn.microsoft.com/en-us/windows/windows-app-sdk/api/win32/microsoft.ui.xaml.media.dxinterop/nn-microsoft-ui-xaml-media-dxinterop-iswapchainpanelnative
- Non-C++ example: the Rust crate winio-winui3 defines `ISwapChainPanelNative` with IID `63aad0b8-7c24-40ff-85a8-640d944cc325` and a `SetSwapChain` vtable entry. V, https://docs.rs/crate/winio-winui3/0.3.5/source/src/native.rs
- The UWP header uses a different interface; a Vortice issue reports that confusion. S.
- Applying the inverse composition scale with `IDXGISwapChain2::SetMatrixTransform` is the usual template pattern. U.

## 6. C# WinUI shell over a Swift DLL
Answer: exporting functions over a C ABI works (`@c` is official since Swift 6.3). No binding generator works on Windows: .NET's Swift interop covers Apple platforms only. `@MainActor` is broken inside a .NET host.
- SE-0495 `@c` ("formalize and extend the long experimental `@_cdecl`"): status Implemented (Swift 6.3). V, https://github.com/swiftlang/swift-evolution/blob/main/proposals/0495-cdecl.md
- SE-0541 (Swift/C interop for packages): Implemented (Swift 6.5). V, same repo.
- .NET side: callbacks are `[UnmanagedCallersOnly]` function pointers, and the calling convention must match. V, https://learn.microsoft.com/en-us/dotnet/standard/native-interop/calling-conventions
- .NET 9 Swift interop (`CallConvSwift`): "for .NET 9 we focused on Apple platforms". V, https://github.com/dotnet/runtime/issues/93631. The SwiftBindings NuGet tooling lists Apple platforms only. S.
- Forum thread (Swift 6, .NET 8, 2026-07-23 to 2026-08-05): on non-Darwin, `dispatchMain()` runs when the main executor initialises. David_Smith: `dispatch_main()` "will unconditionally call pthread_exit / _endthreadex", so starting a RunLoop does not help. A Qt user bridged with a custom `QtMainActor` executor that posts through `QMetaObject::invokeMethod`. V, https://forums.swift.org/t/swift-concurrency-mainactor-does-not-execute-when-swift-dll-is-called-from-net-on-windows/88469
- Cascable's PoC needs two generated C++ wrappers (Clang, then MSVC C++/CLI), because MSVC cannot parse the Swift interop header. V, https://github.com/Cascable/swift-on-windows-poc README
- compnerd (2025-07-26): SwiftPM does not build static libraries properly on Windows, so ship a DLL. V, thread 81313.

## 7. Qt shell
Answer: Qt's own Swift bridge is paused, was announced for Apple Silicon only and is QML-only. There is no maintained Qt Widgets binding for Swift. LGPL is workable only with dynamic linking and relink rights. The small-business licence is about EUR 546/year.
- Qt Bridge for Swift: alpha was Apple Silicon only, then CMake and Linux support in March 2026; uses private Qt API. 2026-08-05: "currently on pause … revisit once C# and Rust 1.0 are released". V, https://forums.swift.org/t/qt-bridge-for-swift-looking-for-early-feedback/84415. Repo `qt/qtbridge-swift`: last push 2026-05-18, 32 stars, tags up to `0.2.0-beta`. V, GitHub API.
- QwiftUI (Qt6 Widgets via Swift C++ interop): experiment, macOS and Linux only, last push 2025-09-17. V, https://github.com/kkostov/QwiftUI
- LGPLv3 obligations: ship Qt's source or a written offer; link dynamically to keep the app closed; users must be able to relink and run the result, with installation information provided; prominent notice; some modules are GPL only. V, https://www.qt.io/licensing/open-source-lgpl-obligations
- Commercial, small business: "Qt for Application Development Enterprise … 546 EUR ($618) per year"; revenue plus funding at most EUR 1M; at most 3 licences; 12-month terms. V, https://www.qt.io/development/qt-for-small-business and exhibit-small-business-2026-01. Full list price: the pricing page is rendered by JavaScript; about $4,660/year per a third-party site. U.
- Qt Quick vs Widgets: "Qt Quick … best on touch interfaces"; "Qt Widgets are for creating complex desktop applications". V, https://doc.qt.io/qt-6/topics-ui.html. For a dense CAD UI that points to Widgets, which means calling C++ classes from Swift (inference).

## What this changes for the decision
1. TLS for TDS is no longer a risk: port the schannel-rs buffer loop into the C shim. Strict (TDS 8) mode avoids the PRELOGIN wrapping, but only against SQL Server 2022 or later.
2. The C# shell gets weaker: no generator on Windows, only a C ABI, and `@MainActor` is broken in a .NET host until custom main executors ship. Keeping the shell in Swift with its own message loop is still the better route.
3. Qt is no escape: the Swift bridge is paused and QML-only, and Widgets means hand-written C++ interop.
4. Text spike S5 must compare cubic DirectWrite output against degree-raised CoreText outlines fetched at the em size. DirectWrite goes through the C++ shim.
5. Shipping looks routine: a self-contained or chained runtime, the Swift MSM in an MSI, and OV or Artifact Signing. Spike S1 still has to prove macros, and clean builds will pay for swift-syntax because Windows has no prebuilts.
