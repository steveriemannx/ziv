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

### macOS (initial; launch verified, interactive acceptance pending)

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
| Entry points | `src/examples/macos_window.zig`, `macos_root.zig`, `src/platform/macos.zig`, `src/platform/macos/window.m` |

The example is compiled with Objective-C ARC and links `Cocoa` and
`CoreGraphics`. The selected build target must be macOS; other targets keep the
headless build and omit the example, with `run-macos` and `test-macos` reporting
unavailable.

Capabilities implemented in the initial adapter and shim:

- Native AppKit window creation, title, show/close lifecycle and event loop.
- Resize and backing-scale tracked from native callbacks, with a software RGBA
  frame buffer owned by the shim and presented into the window.
- Pointer, scroll and keyboard event delivery to the Zig adapter, plus text and
  composition event kinds in the shim interface.
- Headless software rendering and bitmap pixel-font text in the showcase.

Explicit limitations:

- No full IME or composition guarantee yet; text input remains limited to the
  forwarded event kinds.
- No accessibility tree or actions.
- No GPU rendering backend; presentation uses software RGBA frames.
- No `runtime.Runtime` loop integration in the example; AppKit callbacks drive
  the showcase directly.
- Other desktop, mobile, simulator, web, terminal and embedded targets remain
  planned.

Verification recorded on the host above (2026-12-31):

- `zig build test`: 97/97 passed; `zig build test -Dreactive=true`: 97/97 passed.
- `zig build test-macos`: 95/95 passed, including adapter conversion, showcase
  and bitmap-font tests.
- `zig build` produced `zig-out/bin/ziv-macos` (Mach-O 64-bit arm64). Launching
  it directly opened a visible layer-0 on-screen window reported by
  `CGWindowListCopyWindowInfo` as 720x512 points including the title bar.
  After 19 seconds the process remained sleeping at 0.0% CPU. A scale-2
  software frame (1440x960 RGBA) was inspected offscreen and showed the
  expected showcase content.
- The AppKit shim was also exercised in an isolated native harness for window
  creation, RGBA orientation, pointer/key/scroll/composition events, resize,
  backing-scale tracking, stop and close teardown.

Not yet accepted as full native-host evidence: end-to-end pointer/keyboard
interaction, live resize/scale changes, multilingual IME and graceful shutdown
through the example were not automated on this host because screen-capture and
accessibility automation permissions were unavailable. Presentation was
verified through the on-screen window record and the software framebuffer, not
a captured screenshot. Those checks remain required before claiming complete
native host support.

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
