# Roadmap and verification

The current slice covers retained visibility and independent paint/layout/
semantic requests, fixed and growable scene storage, generation-checked node
IDs, hierarchy mutations and subtree destruction. Headless building blocks now
include retained box layout with caching, paint commands, a deterministic
software rasterizer, input hit testing/focus/capture, UTF-8 text measurement and
wrapping, and a host-driven runtime loop. An initial macOS AppKit window and
software-presented showcase example now run on the local arm64 host; other
native hosts and full interactive/IME/accessibility acceptance remain pending.
An optional single-listener binding remains available for standalone nodes. The
following are proposed milestones, not release claims. Prioritize the retained
imperative path. Declarative construction and further reactive work are
deferred and do not gate any milestone below.

| Milestone | Acceptance evidence |
| --- | --- |
| Scene storage and ownership (core implemented) | Fixed and growable storage handle exhaustion, stale IDs, failed edits and teardown; scene-backed bindings remain deferred, and the current binding explicitly accepts only stable standalone `Node` addresses |
| Invalidation, layout and host updates (headless modules implemented) | Deterministic tests cover constraints, cache invalidation, scaling events, independent semantic requests, coalescing and idle waits; automatic Scene-to-layout-to-runtime glue and native presentation remain planned |
| Headless drawing (synchronous software path implemented) | Paint commands and the software renderer verify clipping, ordering, alpha blending and reproducible output; damage tracking and asynchronous resource lifetime remain planned |
| First native host (macOS window launch implemented) | A recorded launch on macOS 27.2.1 arm64 opened the `ziv-macos` window with software presentation and idle CPU; full interactive resize, scale, input, multilingual text, IME and shutdown acceptance remains to be recorded, and other native hosts remain planned; see [Platforms](Platforms.md) |
| First controls | Keyboard, focus, pointer capture and text foundations exist; controls, text selection and accessibility actions remain planned through public imperative APIs |
| Additional backends | Each backend documents capabilities, resource completion and [target-specific evidence](Platforms.md) |
| Higher-level UI | Themes and routing work through imperative APIs outside the foundation |

Reconsider [declarative construction](Declarative.md) if real applications
repeat substantial setup, and [reactive bindings](Reactive.md) if applications
need repeated state synchronization. Evaluate each independently against its
implementation and maintenance costs. Neither requires adopting the other.

Plan text, focus, semantic identity and constrained storage when designing
the first scene APIs. The milestones indicate when to demonstrate behavior,
not when to start considering it.

## Evidence for each change

From the repository root run `zig fmt --check build.zig build.zig.zon src`,
`zig build test` and `zig build test -Dreactive=true`. Use deterministic inputs,
controlled clocks and allocation-failure tests for shared logic. Record real
host observations separately; name checks that could not be run.

For performance-sensitive changes, compare the same workload before and after
on the same target, Zig version, optimization mode and backend. Record node
count, update pattern, warmup and measurement interval. Separate setup from
steady state. Count idle wakeups and submitted frames, allocations and bytes,
and time the affected phases. Report missing measurements as unmeasured.
The goals are no idle redraws and no steady-state allocations for a stable
workload. Set numeric budgets from measured baselines.
