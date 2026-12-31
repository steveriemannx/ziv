# Architecture

Euv informs the feature goals: retain scene state, update it directly and
offer fine-grained bindings. Ziv chooses representations and APIs according
to its [Zig design principles](DesignPrinciples.md). Compatibility with Euv's
source, package structure and runtime is not a goal.

## Implemented today

These are logical boundaries within one Zig package. The build selects the
public root at compile time. The default root exposes the retained imperative
modules; enabling `-Dreactive=true` additionally exposes `reactive` and
`binding`. No headless module imports either reactive module.

| Module | Responsibility | Dependencies |
| --- | --- | --- |
| `ziv` | Public entry point and build-time selection | All headless modules, optionally `reactive` and `binding` |
| `core` | Persistent nodes, scene identity, hierarchy and invalidation flags | No reactive or platform runtime |
| `geometry` | Logical points, sizes, edges and half-open rectangles | None |
| `layout` | Retained flexbox-style box layout: fixed/percent/flex sizing, wrapping, justify/align, per-axis gaps, min/max, aspect ratio, relative/absolute placement and geometry cache | `geometry` |
| `paint` | Backend-independent draw commands and clip values | `geometry` |
| `software` | Deterministic RGBA software rasterizer | `geometry`, `paint` |
| `input` | Hit testing, focus, pointer capture and typed event routing | `core`, `geometry` |
| `text` | UTF-8 measurement, clusters and greedy line wrapping | Caller-provided metrics callback |
| `runtime` | Host-driven update phases, deadlines, wakeups and backpressure | Caller-provided host/hooks |
| `bitmap_font` | Deterministic built-in 5x7 pixel font for printable ASCII, with `?` fallback, measurement and clipped pixel drawing; no atlas or allocator | `geometry`, `paint`, `software` |
| `font` | Borrowed font vtable for logical metrics and software glyph rasterization; built-in bitmap engine and `text.Metrics` adapter; no platform or allocator ownership | `geometry`, `paint`, `software`, `bitmap_font`, `text` |
| `controls` | Retained headless panel/label/button, single-line text-input, virtual scroll-list, checkbox, toggle-switch and progress-bar values with measurement, clipped painting, selection/caret/composition decorations and semantic state; no scene, input or platform resources | `geometry`, `paint`, `font` |
| `app` | Fixed-capacity retained integration: scene/layout records, control state, per-input text/composition buffers, hit targets, semantic cache, command/clip storage, virtual-list scroll/selection, clipboard hooks and synchronous callbacks | `core`, `geometry`, `layout`, `input`, `paint`, `software`, `font`, `controls` |
| `showcase` | Fixed-storage interactive demo composing scene, layout, input, text, paint, software rendering and bitmap text; not used by the native window example | `core`, `geometry`, `input`, `layout`, `paint`, `software`, `text`, `bitmap_font` |
| `platform/macos` | macOS adapter and AppKit Objective-C shim: window lifecycle, native events, software RGBA presentation | `window.m`/`window.h` (Cocoa/CoreGraphics), Zig adapter selected by `build.zig` only for macOS targets |
| `platform/coretext` | macOS CoreText system-font adapter implementing `font.Engine` with cascade fallback and grayscale mask rasterization | `coretext.m`/`coretext.h` (CoreText/CoreGraphics/Foundation), `font`, `paint`, `software`; macOS targets only |
| `reactive` | Standalone state and change notification | No GUI |
| `binding` | Translate state changes into imperative setters | `reactive`, `core` |

A caller can own a standalone `Node` or store nodes in a `Scene`. A node starts
visible with independent paint, layout and semantic requests pending. Changing
visibility through `setVisible` marks it for repaint only. Consuming one request
clears only that kind, not the node's state or the other kinds. Repeated requests
coalesce, and repeating an equivalent value does not schedule new work.

A `Scene` is initialized in place with caller-provided fixed slots or a caller
allocator for growth. It issues generation-checked `NodeId` handles that
survive storage relocation. Lookups reject stale and foreign IDs. Parent and
child links preserve sibling order in constant extra space; reparenting
validates before changing links and rejects cycles. Destruction expires the
entire subtree before its slots can be reused, and structural edits request
paint, layout and semantic work from affected ancestors. The scene must stay at
its address until all IDs are discarded. See [Scene](Scene.md) and
[Memory](Memory.md).

The headless modules are independently usable building blocks with explicit
caller glue. `app.App` provides one fixed-capacity integration for callers that
want it: it associates scene nodes with layout slots, retains control records
and callbacks, supplies committed rectangles as input targets, translates
layout and font results into paint commands and software rendering, and caches
semantic entries, keeps text-input buffers (128 bytes of text and 64 bytes of
composition preview per input) and virtual-list scroll/selection state, and
edits single-line UTF-8 text with caret/selection, clipboard hooks and IME
composition preview. It allocates nothing; its compile-time capacities
(`max_nodes = 64`, matching hit-target/semantic limits, 272 paint commands and
16 clips) are documented on `App`, and layout slots are not recycled, so creates
report `error.LayoutFull` when the lifetime layout-node limit is reached. Callers
with other capacity needs can compose the lower-level modules directly. `text`
does not bundle a font engine; it takes caller metrics, `bitmap_font` supplies
pixel glyphs, and `font` adds a borrowed `Engine` vtable with the built-in
bitmap implementation and a `TextMetricsAdapter` for wrapping. `scroll_list`
borrows its item slice and labels and computes/draws only rows intersecting the
viewport. `runtime` does not import `core` or `app`; callers map pending
scene/App flags into runtime work at the host boundary. This avoids hidden
global registries.

The macOS example is wired outside the default library build.
`src/examples/macos_window.zig` is the example entry point; it composes
`app.App` with panel/label/button, a text input, a virtual scroll list,
checkbox, switch and progress bar, a flex-wrap control row, a CoreText
`font.Engine`, macOS pasteboard clipboard hooks, the macOS window adapter and a
host-driven `runtime.Runtime` loop. `src/showcase.zig`
remains a separate fixed-storage lower-level feature demo composed from scene,
layout, input, text, paint, software rendering and bitmap text. `macos_root.zig`
is the build-root module glue that re-exports the example entry point (so the
example and adapters can keep their imports inside `src/`) and includes the
adapter, CoreText, showcase and example-helper tests. `build.zig` compiles the
example and `test-macos` modules only when the selected target OS is macOS,
adding `src` to the include path, compiling `src/platform/macos/window.m` and
`src/platform/macos/coretext.m` with `-fobjc-arc`, and linking libc plus the
Cocoa, CoreGraphics, CoreText and Foundation frameworks. The macOS adapters use
explicit `extern` declarations mirroring `window.h` and `coretext.h` rather than
`@cImport`. Platform-specific imports stay at the adapter boundary
(`src/platform/macos.zig`, `src/platform/coretext.zig` and the Objective-C
shims); controls, `app`, scene and headless modules do not branch on OS names.
The default `ziv` module, headless tests and reactive option remain independent
of AppKit, Objective-C and CoreText.

With `-Dreactive=true`, a `VisibilityBinding` borrows a boolean signal and a
stable `Node` address. It does not accept `NodeId`; scene-backed bindings remain
deferred. Attach synchronizes the initial value. Detach before either object
moves or dies. This first signal supports one listener; a second attach fails
rather than silently replacing the first. Both paths call the same node setter.

## Construction and updates are independent

The retained scene is the single storage model. The imperative API is the
single path for creating and mutating nodes. Complete that path first.
Declarative construction and reactive synchronization are independent,
optional conveniences. Both are deferred; the existing visibility binding
is a small experiment, not a requirement for future core features.

| Construction | Updates | Status |
| --- | --- | --- |
| Imperative | Imperative | Primary path; scene, hierarchy and visibility available today |
| Declarative | Imperative | Deferred |
| Imperative | Reactive | Deferred beyond the visibility experiment |
| Declarative | Reactive | Deferred; compose the two extensions at the call site |

If introduced, [declarative construction](Declarative.md) calls the same
creation APIs once and returns ordinary scene handles. [Bindings](Reactive.md)
can then target those handles just as they can target imperatively created
nodes. Neither extension imports the other. The application chooses which
to use. Only `binding` bridges `reactive` and `core`.

All four paths must agree on node identity, setter behavior, invalidation,
event delivery and teardown for equivalent operations. Core nodes must not
carry builder metadata, subscriptions or other overhead for either extension.

## Responsibility map

The following boundaries describe logical responsibilities, not a required set
of packages, interfaces or heap objects. Implemented modules are listed above;
the remaining integration work is tracked in the [roadmap](Roadmap.md).

| Owner | Status and responsibility | Contract |
| --- | --- | --- |
| Application | Owns storage, scene and host integration | Choose capacities, capabilities and lifetime; see [Memory](Memory.md) |
| UI library | `controls` panel/label/button, single-line text input with selection/caret/clipboard/IME preview, virtual scroll list, checkbox, switch and progress bar; `app` fixed-capacity integration and clipboard hooks; themes, navigation, multi-line/rich text and accessibility actions planned | Use the public imperative API; declarative helpers are optional |
| Binding | Opt-in experiment for stable standalone `Node` values | Resolve the destination at use time; see [Reactive](Reactive.md) |
| Scene | `core`: identity, hierarchy and pending work kinds | Keep IDs valid across storage growth; see [Scene](Scene.md) |
| Input | `input`: hit test, route, capture and focus foundation | Use scene IDs and committed geometry; handle keyboard and IME |
| Layout | `layout`: flexbox-style constraints, wrap/justify/align, per-axis gaps, min/max, aspect ratio, relative/absolute insets and geometry cache | Cache only while constraints, content and relevant metrics match |
| Text | `text`: UTF-8 clusters and greedy line wrapping; `font`: borrowed metrics/rasterization vtable with bitmap engine and macOS CoreText system-font adapter; `controls`/`app`: single-line text input with caret, selection, clipboard and IME preview | Single-line editing exists; multi-line/rich text, full shaping beyond CoreText, and non-macOS system fonts still planned |
| Accessibility | `app`: cached semantic entries with role, name, rect, state, checked and progress value for panels, labels, buttons, text inputs, lists and toggles; native action routing/accessibility bridge planned | Support nonvisual interaction independently of paint |
| Paint | `paint`: backend-independent draw commands | Describe drawing and clipping without native window or GPU objects |
| Renderer | `software`: synchronous deterministic rasterizer | Queued/asynchronous backend completion and resource lifetime still planned |
| Host adapter | `runtime`: host update phases, wakeups and backpressure; `platform/macos`: initial AppKit window/event/presentation adapter driven through `runtime` by the macOS example; `platform/coretext`: macOS system-font engine | Let the application drive the [runtime](Runtime.md); native adapters beyond the initial macOS example still planned |

Data flows in both directions at the host boundary. Input and wakeups enter
through adapters; drawing and semantic updates leave through separate sinks.
The host may request a repaint without a state change. Conversely, a semantic
change need not produce a frame. Neither path requires a reactive runtime.

A future Zig OS should be able to supply storage, clocks, event delivery and
presentation without a mandatory libc, desktop toolkit or framework-owned
main loop. Freestanding execution is a design goal, not a verified backend.
