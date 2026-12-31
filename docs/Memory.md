# Memory and ownership

A standalone `Node` and `Signal(bool)` are caller-owned values. The visibility
binding borrows both and performs no allocation. See [Reactive](Reactive.md)
for the exact address and detach requirements.

A `Scene` either borrows a caller-provided `[]Scene.Slot` through `initFixed`
or stores a caller allocator through `initGrowable`. Fixed capacity reports
`error.SceneFull` instead of allocating. Growable capacity belongs to the
scene and is released by `deinit`; slot pointers may move on growth, so use
`NodeId` rather than retaining addresses. The scene must remain at a stable
address while any `NodeId` exists. Layout owns either caller storage or its
caller-provided allocator; command lists and text layout also accept caller
storage or an explicit allocator. The software renderer borrows its pixel
surface and clip scratch storage and allocates nothing. `runtime` owns no
memory. The following contracts apply to this storage, rendering and host
integration code.

## Storage by lifetime

| Lifetime | Owner | Release point |
| --- | --- | --- |
| Application | Caller owns allocator state and host services | After all users, including deferred releases, have stopped |
| Scene | Scene manages slots in its fixed slice or allocator-backed growth | Reuse removed slots after invalidation; `deinit` frees only owned buffers |
| Binding | Application or binding scope owns subscriptions and contexts | Detach before either endpoint or callback context becomes invalid |
| Scratch | Operation borrows a slice or temporary allocator | End of operation; no returned or queued reference may escape |
| Frame | Command producer owns command and payload storage | After the last consumer completes, including asynchronous submission |
| Resource | Resource owner manages fonts, images and backend objects | After logical removal and the last in-flight use |

Use caller-provided slices for fixed capacity. For growable containers, pass
an allocator at the point of allocation or store it in the documented owner.
The allocator's backing state must outlive all uses. Free with the originating
allocator. Never free a caller's slice or fall back to a hidden heap when full.
An arena is useful for data reclaimed together; it cannot reclaim an individual
long-lived node on removal.

## Public API contract

- State whether inputs are consumed during the call, copied, borrowed until
  a named boundary or transferred on success. A `[]const u8` restricts writes
  through that slice; it does not keep bytes alive. Copy transient host text
  before queuing it, or require storage that survives delivery.
- Name operations that can relocate storage. Do not retain pointers into a
  growable buffer across those operations. Avoid self-pointers in values
  returned by value; establish address-sensitive registrations in final storage.
- Give each owning value one cleanup authority. Use `defer` for scoped
  cleanup and `errdefer` to unwind partial initialization in reverse order.
  Copying an owning struct is not a deep clone.
- Report fixed-capacity exhaustion and allocator failure explicitly. Reserve
  fallible storage before publishing links or callbacks. On failure leave a
  valid prior state or document exactly what was committed and how to retry.

## Headless app integration and font engines

`app.App` stores its fixed-capacity scene, layout, record, hit-target, semantic,
command and clip storage inline and allocates nothing. Initialize it in place
and keep it at that address while any `core.NodeId`, borrowed input validator
or callback context refers to it; `deinit` is idempotent at the same address.
Scene slots and record slots are reusable after `destroy`, but layout slots are
not recycled, so the total number of layout nodes ever created (including the
root) is bounded by `max_nodes`. `create` reports `error.SceneFull`,
`error.LayoutFull` or `error.OutOfMemory` without publishing partial records;
failed layout or scene creation unwinds through `errdefer`.

Label/button text slices passed to controls and `App.create`/`setText` are
borrowed until overwritten, destroyed or deinitialized; callers must keep their
bytes alive and must not rely on copies. Text-input initial text and `setText`
bytes are copied into fixed per-record buffers (`max_text_bytes`, reporting
`error.TextTooLong` when they do not fit); composition previews are copied into
`max_composition_bytes` via composition events, and editing clamps invalid
cursor/selection offsets and rejects text beyond capacity without partial
mutation. Scroll-list item slices and label bytes remain borrowed from the
caller until `setItems`, `destroy` or `deinit`. App clipboard hooks are borrowed
callbacks: `write` receives a slice valid only for the call, and `read` returns
bytes that `App` copies immediately into its scratch/input buffer. `font.Engine` is a borrowed vtable value whose context
must outlive every measure/draw call; `text` slices and target surfaces are
borrowed for one call only and the engine must not be re-entered or have the
surface mutated through another path during a draw. `BitmapEngine` retains no
state. `platform/coretext.Engine` owns one native handle and a reusable
coverage-mask buffer grown with `realloc` and freed by `deinit`; it is
main-thread only, not reentrant, and must outlive every `font.Engine` borrowed
from it. The example initializes it before `app.App` and deinitializes the app
before the CoreText engine.

Callbacks invoked by `App.activate`/pointer/key dispatch (including text-input
Enter actions and list activation) run synchronously after state updates and
invalidation. They may call non-reentrant mutations such as `setText`,
`setVisible` or `destroy` on the same app, but must not re-enter `render`,
`deinit`, pointer or key handlers. Semantic slices and names are borrowed until
the next `refreshSemantics`, `destroy`, text overwrite or `deinit`.

## Native macOS adapter and window

The macOS shim owns the native window and its backing pixel storage. All native
window calls run on the main thread. `EventSink` is caller-owned storage whose
address the native window retains as callback context; it must outlive the
window and every callback. Callback code may call `stop`, `frame`, `present`
and `setTitle` on the owning window, but must not call `create`, `run` or
`destroy` reentrantly or move the window value. Destroy the window before the
adapter context it borrows stops existing. The example's runtime host copies
native text/composition bytes into fixed event slots before queuing them so the
runtime-retained batch does not borrow callback-lifetime storage.

`ziv_mac_window_frame` returns a writable RGBA8888 buffer owned by the shim:
the caller borrows it for the duration of a frame write and must not retain the
pointer across resize, backing-scale change or destroy. The shim replaces or
frees that buffer on resize, backing-scale change or destroy.

Each native event passes a borrowed `ZivMacEvent` to the callback. Its `text`
slice is valid only for the duration of that callback; copy UTF-8 text before
retaining, queuing or using it after the callback returns. Event slices and
the frame buffer are never owned or freed by the Zig adapter or example.

## Completion and shutdown

For synchronous rendering, consumption may finish before the draw call
returns. For queued rendering, submission is not completion. Retain referenced
commands, text and resources until the backend acknowledges completion or
confirms cancellation. Bound the number of in-flight frames; when full,
preserve pending work and wait for capacity.

Stop new delivery, cancel or drain queued callbacks, detach bindings and
retire outstanding submissions before freeing their dependencies. Release
backend resources while their device is still valid. Destroy the allocator
state last. Test construction failure at each allocation, capacity exhaustion,
cancellation and teardown with work outstanding.
