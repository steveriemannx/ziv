# Platform matrix

All targets below are **planned** except the initial macOS host support recorded
below. The reference is Euv revision `95f70e78`,
`cli/src/platform/{fn,const}.rs`: 36 production targets plus two explicit
simulator variants. Names identify deployment environments, not Zig CPU triples.
This inventory tracks coverage goals. Inclusion does not establish that an
environment can execute Zig-generated native code or WebAssembly.

| Family | Target identifiers |
| --- | --- |
| Desktop | `macos`, `windows`, `linux` |
| Mobile | `android`, `ios`, `ipad` |
| Simulators | `ios-sim`, `ipad-sim` |
| Web | `web` |
| Terminal | `tui`, `cli` |
| HarmonyOS | `harmony`, `harmony-pc` |
| Wearables | `wearos`, `watchos`, `harmony-wearable`, `vela`, `vivo-watch`, `oppo-watch`, `garmin`, `zeppos`, `wearable` |
| MiniApps | `wechat`, `alipay`, `douyin`, `baidu`, `qq`, `kuaishou`, `jd`, `xhs`, `dingtalk`, `feishu`, `taobao`, `meituan`, `harmony-atomic` |
| QuickApps | `quickapp`, `quickapp-alliance`, `quickapp-huawei` |

## Initial host support

### macOS (initial; runtime-loop window launch verified, interactive acceptance pending)

| Item | Recorded value |
| --- | --- |
| Matrix target | `macos` |
| Build target | Native `aarch64-macos` (build default target on this host) |
| Host | macOS 27.2.1 (26B131), arm64 |
| Toolchain | Zig 0.17.1, Apple clang 21.0.0 |
| SDK | `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk` |
| Build and launch | `zig build run-macos` |
| Adapter tests | `zig build test-macos` |
| Installed artifact | `zig-out/bin/ziv-macos` (also produced by `zig build`) |
| Entry points | `src/examples/macos_window.zig`, `macos_root.zig`, `src/platform/macos.zig`, `src/platform/macos/window.m` (window, events and pasteboard helpers), `src/platform/coretext.zig`, `src/platform/macos/coretext.m` |

The example is compiled with Objective-C ARC and links `Cocoa`, `CoreGraphics`,
`CoreText` and `Foundation`. The selected build target must be macOS; other
targets keep the headless build and omit the example, with `run-macos` and
`test-macos` reporting unavailable.

Capabilities implemented in the initial adapter and example:

- Native AppKit window creation, title, show/close lifecycle and event loop.
- Resize and backing-scale tracked from native callbacks, with a software RGBA
  frame buffer owned by the shim and presented into the window.
- Pointer, scroll and keyboard event delivery to the Zig adapter, plus text and
  composition event kinds in the shim interface.
- Host-driven `runtime.Runtime` loop integration in the example: native events
  are copied into fixed host slots, `poll_events` drains them, phase hooks
  deliver input and run layout/semantics/paint, and `Host.present` presents the
  frame. Runtime deadlines/timers and asynchronous presentation are not used.
- Retained `app.App` control tree with panel/label/button controls, a
  single-line text input, a 24-row virtual scroll list, checkbox, switch and
  progress bar; flex-wrap/justify/align control row; focus, pointer
  capture/drag selection, keyboard navigation, semantic cache and fixed storage.
- Text-input operations: UTF-8 insertion/deletion, caret movement, Shift/drag
  selection, Cmd/Ctrl+A/C/X/V through host clipboard hooks, Enter action
  invocation and IME composition preview/commit/cancel. The example connects
  clipboard hooks to the macOS general pasteboard; list scrolling uses only
  visible-row geometry/paint and clamps to content.
- `platform/coretext` system-font `font.Engine` with CoreText cascade fallback
  for CJK and other scripts, logical metrics, grayscale coverage rasterization
  and a reusable native mask buffer; single-line text only.
- Headless software rendering in the window example; `src/showcase.zig` remains
  a separate headless lower-level demo using the bitmap font.

Explicit limitations:

- `app.App` is fixed capacity (64 scene/record slots, 272 commands, 16 clips,
  128 text bytes and 64 composition bytes per input) and layout slots are not
  recycled; rendering is full-frame with no damage tracking or partial redraw.
- Text input is single-line: multi-line/rich text, grapheme-cluster-perfect
  deletion for all scripts and a custom IME candidate UI are not implemented;
  AppKit supplies marked-text events and the input draws a composition preview,
  but end-to-end IME on a real host is not yet accepted.
- No native accessibility tree, accessibility actions or bridge; `App` only
  caches semantic entries (now including text-input and list roles).
- No GPU rendering backend; presentation uses software RGBA frames.
- CoreText is main-thread only, non-reentrant, and single-line; optical sizing
  can shift logical widths slightly across device scales.
- Other desktop, mobile, simulator, web, terminal and embedded targets remain
  planned.

Verification recorded on the host above (2026-12-31):

- `zig build test`: 134/134 passed; `zig build test -Dreactive=true`: 134/134
  passed.
- `zig build test-macos`: 163/163 passed, including adapter conversion,
  CoreText, showcase, layout/controls/toggle/progress tests and example
  layout/helper tests.
- `zig build` produced `zig-out/bin/ziv-macos` (Mach-O 64-bit arm64). Launching
  it directly opened a visible layer-0 on-screen window reported by
  `CGWindowListCopyWindowInfo` as 760x732 points including the title bar. The
  process ran for 15 seconds with 0.0% recent CPU (~0.20–0.21s total process CPU time
  at 3–15s) and empty stderr, then exited when sent `SIGTERM`.
- Previously recorded on the same host: the AppKit shim was exercised in an
  isolated native harness for window creation, RGBA orientation,
  pointer/key/scroll/composition events, resize, backing-scale tracking, stop
  and close teardown.

Not yet accepted as full native-host evidence: end-to-end pointer/keyboard
interaction, live resize/scale changes, real multilingual IME and graceful shutdown
through the example were not automated on this host because screen-capture and
accessibility automation permissions were unavailable. This run verified the
on-screen window record, idle process state and clean `SIGTERM` stop, not a
captured screenshot or rendered-frame inspection of the new `App`/CoreText
content. Those checks remain required before claiming complete native host
support.

## Integration by capability

Choose an adapter by the services it supplies. Keep target-specific imports
and SDK calls at that boundary. Use build-time selection for known backends
and runtime queries for properties that can change, such as scale and input
devices. Document the fallback or explicit unsupported result for each
missing capability.

| Environment | Establish before integration |
| --- | --- |
| Headless | Deterministic time, injected events, command or pixel capture |
| Native desktop and mobile | Window or surface lifetime, host callbacks, input and presentation |
| Browser | Available WebAssembly features, imports, callback scheduling and text input |
| Terminal | Cell metrics, character width, color, keyboard and output capabilities |
| Embedded and freestanding | Storage limits, clocks, wakeups, display access and required runtime symbols |
| Managed host | Permitted artifact formats, SDK bridge, lifecycle and packaging constraints |

These categories can overlap. For each adapter also record allocation limits,
thread availability, software or GPU presentation, filesystem and font access,
pointer and touch support, keyboard, IME and accessibility services.
Freestanding use is a design goal, not a verified deployment target.

## Verification

Track compilation, packaging and runtime verification separately. For each
backend record the SDK and host versions, artifact and launch command, then
exercise input, updates, output and teardown in the target environment.
Simulator evidence does not establish device support. Headless tests verify
shared semantics and do not count as a deployed platform.
