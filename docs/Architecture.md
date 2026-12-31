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
| `layout` | Retained box layout, constraints and geometry cache | `geometry` |
| `paint` | Backend-independent draw commands and clip values | `geometry` |
| `software` | Deterministic RGBA software rasterizer | `geometry`, `paint` |
| `input` | Hit testing, focus, pointer capture and typed event routing | `core`, `geometry` |
| `text` | UTF-8 measurement, clusters and greedy line wrapping | Caller-provided metrics callback |
| `runtime` | Host-driven update phases, deadlines, wakeups and backpressure | Caller-provided host/hooks |
| `bitmap_font` | Deterministic built-in 5x7 pixel font for printable ASCII, with `?` fallback, measurement and clipped pixel drawing; no atlas or allocator | `geometry`, `paint`, `software` |
| `showcase` | Fixed-storage interactive demo composing scene, layout, input, text, paint, software rendering and bitmap text; not part of the core library | `core`, `geometry`, `input`, `layout`, `paint`, `software`, `text`, `bitmap_font` |
| `platform/macos` | macOS adapter and AppKit Objective-C shim: window lifecycle, native events, software RGBA presentation | `window.m`/`window.h` (Cocoa/CoreGraphics), Zig adapter selected by `build.zig` only for macOS targets |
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
caller glue. At present the application keeps its own association between
`core.NodeId` and layout node index, supplies committed rectangles as input
targets, translates layout/text results into commands for software rendering,
and maps its pending flags into runtime work. `text` does not bundle a font
engine; it takes caller metrics, while `bitmap_font` supplies pixel glyphs for
the example. `runtime` does not import `core`. This avoids hidden global
registries while the integration adapter surface is still small.

The macOS example is wired outside the default library build.
`src/examples/macos_window.zig` is the example entry point and `src/showcase.zig`
composes the demo scene. `macos_root.zig` is the build-root module glue that
re-exports the example entry point (so the example and adapter can keep their
imports inside `src/`) and includes the adapter tests. `build.zig` compiles the
example and `test-macos` modules only when the selected target OS is macOS,
adding `src` to the include path, compiling `src/platform/macos/window.m` with
`-fobjc-arc`, and linking libc plus the Cocoa and CoreGraphics frameworks. The
macOS adapter uses explicit `extern` declarations mirroring `window.h` rather
than `@cImport`. Platform-specific imports stay at the adapter boundary
(`src/platform/macos.zig` and the Objective-C shim); controls, scene and
headless modules do not branch on OS names. The default `ziv` module, headless
tests and reactive option remain independent of AppKit and Objective-C.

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
| UI library | Planned controls, themes and navigation | Use the public imperative API; declarative helpers are optional |
| Binding | Opt-in experiment for stable standalone `Node` values | Resolve the destination at use time; see [Reactive](Reactive.md) |
| Scene | `core`: identity, hierarchy and pending work kinds | Keep IDs valid across storage growth; see [Scene](Scene.md) |
| Input | `input`: hit test, route, capture and focus foundation | Use scene IDs and committed geometry; handle keyboard and IME |
| Layout | `layout`: constraints, box layout and geometry cache | Cache only while constraints, content and relevant metrics match |
| Text | `text`: UTF-8 clusters and greedy line wrapping | Share byte offsets between layout, drawing, caret and selection; shaping/font fallback still planned |
| Accessibility | Planned semantic tree and action routing | Support nonvisual interaction independently of paint |
| Paint | `paint`: backend-independent draw commands | Describe drawing and clipping without native window or GPU objects |
| Renderer | `software`: synchronous deterministic rasterizer | Queued/asynchronous backend completion and resource lifetime still planned |
| Host adapter | `runtime`: host update phases, wakeups and backpressure; `platform/macos`: initial AppKit window/event/presentation adapter, with `runtime` loop integration still planned | Let the application drive the [runtime](Runtime.md); native adapters beyond the initial macOS example still planned |

Data flows in both directions at the host boundary. Input and wakeups enter
through adapters; drawing and semantic updates leave through separate sinks.
The host may request a repaint without a state change. Conversely, a semantic
change need not produce a frame. Neither path requires a reactive runtime.

A future Zig OS should be able to supply storage, clocks, event delivery and
presentation without a mandatory libc, desktop toolkit or framework-owned
main loop. Freestanding execution is a design goal, not a verified backend.
