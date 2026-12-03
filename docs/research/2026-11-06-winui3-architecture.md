# Research note: WinUI 3's architecture (2026-11-06)

**Question.** Is WinUI 3 a side-car to Win32, or something built beside it? Is it .NET-only, and
does it have C bindings?

**Answer.** It is not a side-car. WinUI 3 is Win32 plus COM, with a framework on top that takes
over the message loop: the framework calls your code; you never call into a loop of your own.
It is not .NET-only, and it has no C API.

Jim has no plans to use it. This was asked out of curiosity, in the context of the future engine's
Windows backend.

## History: why it exists

- **UWP:** the XAML UI framework (`Windows.UI.Xaml`) was part of Windows itself. It was versioned
  with the OS, tied to UWP's `CoreWindow`, and ran in the AppContainer sandbox.
- **WinUI 2:** only an extra set of controls on top of that OS XAML.
- **WinUI 3:** Microsoft moved the whole XAML framework out of the OS into a NuGet package, under
  a new namespace (`Microsoft.UI.Xaml`). It ships as part of the Windows App SDK (formerly
  "Project Reunion") and runs in an ordinary Win32 desktop process on Windows 10 1809 and later.

## The layers

```
  C# app (C#/WinRT projection)        C++ app (C++/WinRT projection)
 ═════════ WinRT ABI: COM vtables + .winmd metadata ═════════════════
  Microsoft.UI.Xaml            controls, layout, styles, binding, markup
  Microsoft.UI.Composition     in-process visual tree + animations
  Microsoft.UI.Content /       ContentIsland, DesktopChildSiteBridge,
    Microsoft.UI.Windowing     AppWindow: the glue that hosts content in an HWND
  DispatcherQueue              wraps the Win32 message loop
 ════════════════════════════════════════════════════════════════════
  user32 (HWND, messages) · D3D11/DXGI · Direct2D/DirectWrite · DWM
```

How much of it is Win32:

- Every WinUI `Window` is an HWND. `IWindowNative::get_WindowHandle` (C#:
  `WindowNative.GetWindowHandle`) returns the handle. Anything WinUI does not cover (custom message
  handling, some shell dialogs) is done in plain Win32 on that handle. Even `FileOpenPicker` has to
  be handed the HWND (`InitializeWithWindow`) before it works.
- `Application.Start` runs an ordinary Win32 message pump and calls the app back. The framework
  owns the loop.
- Drawing goes through Direct3D 11 and Direct2D, text through DirectWrite, and the result goes to
  DWM, Windows' compositor.

## The WinRT interface (ABI)

- Every runtime class is a set of COM interfaces deriving from `IInspectable`, which is `IUnknown`
  plus `GetIids`, `GetRuntimeClassName` and `GetTrustLevel`.
- Strings are `HSTRING`. Objects come from activation factories. A generic interface gets its ID
  from a SHA-1 hash of its type signature.
- Type information ships in `.winmd` files, which use the same metadata format as .NET assemblies
  (ECMA-335). The language bindings ("projections") are generated from them: `cppwinrt.exe` emits
  C++ headers, and CsWinRT emits C#.

Language access:

| Language | Status                                                                                           |
|----------|--------------------------------------------------------------------------------------------------|
| C#       | Supported (C#/WinRT); where the tooling is best and most apps are written                        |
| C++      | Supported (C++/WinRT)                                                                            |
| C        | No API; the COM vtables are callable from C, the way C calls Direct3D. Headers must be generated |
| Rust     | `windows-rs` covers WinRT generally; WinUI 3 is not a supported target there (unverified)        |

For the OS's own WinRT types, the Windows SDK's MIDL-generated headers include C-style vtable
structs (the `__x_ABI_C…` names). For WinUI's `.winmd` you would generate your own.

## Catches if you're not using .NET

- **Build tools.** The XAML markup compiler runs as an MSBuild step, so even a C++ app builds
  inside Microsoft's MSBuild/Visual Studio toolchain. You can skip XAML markup and build the UI tree
  in code instead.
- **Deployment.** The Windows App SDK runtime normally installs as a shared framework package
  (MSIX). An app that isn't packaged as MSIX reaches it through a bootstrapper
  (`MddBootstrapInitialize`), or bundles the runtime ("self-contained"). A bare `.exe` takes some
  effort.

## Open-source status (checked 2026-11-06)

- **Repository:** `microsoft/microsoft-ui-xaml`.
- **Phased plan:** Phase 4 ("GitHub as center of gravity") was announced on 2026-08-27; Microsoft's
  own WinUI development now happens on GitHub.
- **Building from source:** you can build the `Microsoft.UI.Xaml.*.dll` binaries yourself, with
  two exceptions:
  - `Microsoft.UI.Xaml.Internal.dll`, which Microsoft says will not be open-sourced;
  - the XAML compiler, which isn't shared yet, so builds use a prebuilt copy.
- **Latest release seen:** WinUI 3 in Windows App SDK **2.6.4**, 2026-10-31.

## How it relates to this project

- **The same move as our generator.** WinUI's language bindings are generated from `.winmd`
  metadata, as `modules/wayland/` is generated from protocol XML. A Jai binding would be a generator
  reading ECMA-335 metadata tables and emitting vtable structs. That's the same kind of job as
  `src/generator.jai`, only bigger: generics, activation factories, `HSTRING` lifetimes.
- **The opposite programming model.** The framework owns the loop, keeps a retained UI tree, and
  reaches app code through events and data binding. This project's "no inversion of control" rule
  rejects exactly that.
- **Where a Windows backend plugs in.** The counterpart of this repo's Linux path is what WinUI
  itself sits on: Win32 HWNDs plus a DXGI flip-model swapchain, with DWM playing the role the
  Wayland compositor plays here (it takes the app's finished buffers). The future engine's Windows
  backend belongs at that level, not at WinUI.

## Sources

Checked live on 2026-11-06:

- `https://github.com/microsoft/microsoft-ui-xaml` (README)
- `https://raw.githubusercontent.com/microsoft/microsoft-ui-xaml/main/GettingStarted.md`
  ("Current limitations")
- `https://github.com/microsoft/microsoft-ui-xaml/discussions/10700` (the phased open-source plan
  and its status updates)
- `https://github.com/microsoft/microsoft-ui-xaml/releases/tag/winui3%2Frelease%2F2.6.4`
- `https://learn.microsoft.com/en-us/windows/apps/winui/` (C# and C++ as the supported languages;
  Windows 10 1809 minimum)

Everything else here (the layers, the interface details, `IWindowNative`, the bootstrapper, the
toolchain) is from model knowledge, not re-checked on 2026-11-06. It is well-established material,
but treat the specific names as starting points to look up, not citations.
