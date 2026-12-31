# Host-driven runtime

`src/runtime.zig` implements the deterministic loop core below with a borrowed
host interface, explicit phase hooks, caller event scratch storage and no
allocation. It is driven by the host and is not a global scheduler. The macOS
example (`src/examples/macos_window.zig`) now drives its `app.App` through
`runtime.Runtime`: native input text is copied into fixed host event slots,
`poll_events` drains the queue, phase hooks deliver input (including text-input
editing/IME and virtual-list selection/scroll) and run layout/semantics/paint,
and `Host.present` presents the rendered frame. The
runtime remains decoupled from `core`, `app` and platform code and optional;
callers map core pending flags into runtime work at a host boundary. The
example does not use deadlines/timers or asynchronous presentation yet, and
host adapters beyond the initial macOS window remain planned.

## One update

The host supplies events, a monotonic time source and a way to request a
wakeup. The application can drive one update from its existing loop or a
platform callback. Headless tests supply explicit events and time.

1. Drain a bounded batch of ready input and messages. Normalize coordinates,
   scale and timestamps in the adapter. Keep text composition distinct from
   key events.
2. Resolve targets using committed geometry. Route keyboard and IME events
   through focus and pointer events through capture or hit testing. Keep the
   route stable while handlers run.
3. Commit deferred structural edits between dispatches. Revalidate IDs and
   refresh geometry before a later hit test that depends on changed layout.
4. Apply due animation and state updates. Run layout for invalid constraints
   or measurements. Publish semantic changes independently of drawing.
5. Generate commands only for pending visual work or host damage. Submit when
   the backend has capacity. Release storage according to [Memory](Memory.md).
6. Report remaining immediate work and the earliest optional wake deadline.
   With neither, let the host wait for an event.

Snapshot pending work per phase. Preserve requests made during processing for
the next applicable phase or update. Restore uncompleted work after failure;
do not spin on a blocked backend. A completion event can wake the host again.
Repeated requests can share one wakeup. Avoid losing an event between checking
the queue and entering the host wait.

## Execution and reentrancy

One execution context owns scene mutation, dispatch and binding delivery.
No thread is required. Optional workers send owned messages or explicitly
retained data through a host-provided synchronized channel. They must not
mutate nodes through borrowed pointers. Define queue capacity, overflow
behavior and shutdown before enabling a worker.

Do not recursively enter an update from a callback. Record new work instead.
Bound work per turn so self-scheduling callbacks cannot starve input.
Cancellation must prevent delivery to released contexts. A host that cannot
block can request its next callback using the same pending-work contract.

Verify idle behavior, input ordering, reentrant requests, resize and scale
changes, deadline handling, failed presentation and shutdown with a fake host.
Verify actual wakeups, IME and presentation on a real host.
