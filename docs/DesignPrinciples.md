# Zig design principles

Use Euv to identify useful behavior. Choose the simplest Zig representation
that preserves that behavior, exposes its cost and works in a headless test.
These are review criteria for new work, not a list of shipped features.

## Choose a representation by what varies

| Decision | Starting point | When to change it |
| --- | --- | --- |
| Known data and behavior | Structs, ordinary functions and composition | Split storage when measured access patterns justify it |
| Closed set of alternatives | `enum` or `union(enum)` with exhaustive `switch` | Use an open interface when callers must supply new implementations |
| Choice known at build time | Zig build options, typed `comptime` parameters and direct calls | Keep values that change during execution as runtime data |
| Runtime-selected implementation | Small function table and explicit borrowed context | Use only at a real boundary, such as a replaceable host service |
| Absence or recoverable failure | Optional for ordinary absence, error union for failure | Distinguish invalid input, exhausted storage and unavailable capabilities when callers can recover differently |
| Data passed across a call | Values for small records, slices for spans, pointers for temporary access | Copy into owned storage or retain a checked ID when data must escape |

For example, a build can omit reactive imports entirely. A window's scale can
change while it is open, so scale belongs in runtime state. A closed event
union allows exhaustive handling without allocating a polymorphic event.
Keep casts from `*anyopaque` in typed adapters that establish alignment,
concrete type and lifetime. Do not spread erased pointers through scene data.

## Costs and control

- Keep the imperative path complete. Optional features use the same mutations
  and must not add a scheduler, per-node fields or initialization to a build
  that excludes them.
- Prefer caller storage, explicit allocators and deterministic cleanup.
  Zig assignment does not transfer ownership automatically or invalidate
  copies. Document which value owns cleanup and when addresses must be stable.
- Use `comptime` for static choices with a clear benefit. Avoid generating a
  distinct implementation for every runtime configuration. Check build time
  and binary size when adding broad specialization.
- Start with compact records and contiguous storage where useful. Measure
  traversal time, allocation count and memory per live node before choosing
  pools, split arrays, sparse side tables or a different layout.
- Keep the foundation usable without a framework-owned main loop, worker
  threads, global allocator, libc, GPU or desktop toolkit. Individual adapters
  can require these and must state their requirements.

## Non-goals

Ziv does not need a borrow checker emulation, automatic object graph management,
an inheritance tree, a macro language, a virtual DOM or per-frame reconstruction.
Do not make reference counting, garbage collection, thread synchronization,
implicit dependency tracking or a global context prerequisites for a node.
Use a local mechanism when a specific boundary needs it and document its cost.

Before accepting a public abstraction, identify its owner, allocation sites,
failure behavior, invalidation points and smallest useful test. If a plain
function already answers those questions, keep it.
