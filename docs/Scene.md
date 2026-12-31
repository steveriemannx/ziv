# Scene and identity

`core` provides `Node`, `Scene` and `NodeId`. A scene owns node identity,
parent/child links and paint invalidation while the caller chooses storage.

## Storage and lifetime

- Fixed storage uses `Scene.FixedStorage(capacity)` or a caller-provided slice
  of `Scene.Slot`, initialized with `scene.initFixed(slots)`. Creation reports
  `error.SceneFull` when no reusable slot remains.
- Growable storage uses `scene.initGrowable(allocator)`. It allocates lazily,
  grows by reallocating its slots and reports `error.OutOfMemory` on failure.
  `scene.deinit()` frees owned slots; fixed storage stays with the caller.
- A scene is initialized in place at its final address and must not move or be
  reused while any of its `NodeId` values exist. Initialize `Scene` with
  `undefined` only immediately before `initFixed` or `initGrowable`.
- `NodeId` contains the issuing scene, slot index and generation. It is not an
  address or an owning reference. Passing an ID from another scene returns
  `error.ForeignNode`; expired index or generation returns `error.StaleNode`.
- Resolving checks scene identity, bounds, occupancy and generation before
  access. Destroying a node increments its slot generation before reuse. A slot
  whose generation reaches the maximum is retired rather than wrapped, so an
  old ID never resolves to a replacement.
- Do not retain pointers into scene storage across `create`, because growth may
  relocate slots. Mutate through `setVisible`, `appendChild`, `detach` and
  `destroy` rather than accessing a `Scene.Slot` directly.

## Structural changes

`appendChild(parent, child)` preserves sibling order. Each child has at most
one parent; moving a child removes it from its previous parent and appends it
to the new one. Appending an existing direct child is a no-op, so it does not
reorder siblings. All IDs and the cycle check are validated before links
change; invalid, foreign, stale or cyclic requests leave the original hierarchy
intact. The linked-ID representation needs no storage allocation for
reparenting.

`detach(id)` unlinks a live node with its subtree intact and clears its parent
and sibling links. `destroy(id)` unlinks and destroys the whole subtree without
recursion: every descendant ID becomes stale before a slot is reused. Traversal
helpers currently expose `parent`, `firstChild` and `nextSibling`.

During input dispatch (see `input.zig`), structural edits must be deferred until
the route is no longer in use. The application or binding scope detaches
subscriptions before destruction; the scene never imports `reactive`. Clear
focus, capture and pending references to removed descendants, invalidate
affected ancestors and old painted bounds, then invalidate IDs before reusing
storage. A queued action resolves its target again at delivery and discards a
stale target.

## Invalidation

Mutate through scene setters. Repeating an equivalent value creates no new
work. Paint, layout and semantic requests have independent pending flags:
consuming one clears only that kind, not node state or the others. A node
starts with all three pending. `setVisible` and `requestPaint` currently request
paint only; layout and semantic setters are explicit. Structural edits request
paint, layout and semantic work from the affected parent and ancestors;
destroying or detaching a subtree invalidates its former ancestors. Coalesce
requests by kind.

| Change | Work to consider |
| --- | --- |
| Color only | Repaint affected bounds |
| Text or font metrics | Remeasure, propagate changed geometry, repaint and update semantics |
| Position or clipping | Refresh hit testing, old and new painted bounds and semantic geometry |
| Accessible label only | Update semantics without requiring paint |
| Subtree removal | Repair focus and capture, layout, old pixels and semantic membership |

Visibility changes request paint only; `app.App` additionally requests paint
and semantics for hidden or shown controls and prunes focus, capture and hit
targets. Structural edits request paint, layout and semantics from the affected
ancestors. Before changing hidden-node layout policy, specify separately whether
hidden nodes reserve space, receive input or appear in the semantic tree. Do not
infer those policies from a paint flag.

Tests cover fixed exhaustion, growable relocation, allocation failure, slot
reuse, generation exhaustion, cross-scene misuse, failed reparenting and
teardown. Removal during input and scene-backed bound paths remain future work.
