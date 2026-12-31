# Optional reactivity

`reactive` knows about values and listeners. `core` knows about nodes and
setters. Only `binding` connects the two. A default build must remain usable
without importing the optional modules.

Further reactive development is deferred. The existing opt-in experiment
remains available for testing. New core and UI work must be usable through
imperative APIs alone. A future binding must work independently of
[declarative construction](Declarative.md). Scene-backed bindings are also
deferred: today `VisibilityBinding` requires a stable standalone `Node`
address and does not accept a `NodeId`.

## Current contract

- `Signal(T)` stores a value and one listener. Subscription installs the
  listener and calls it synchronously with the current value **before**
  returning the token. A second listener gets `error.AlreadyBound`.
- `set` uses `std.meta.eql` to suppress equivalent writes. It stores a
  changed value before calling the listener synchronously. Direct field
  writes bypass notification. There is no batching or cycle detection.
- `VisibilityBinding` borrows a `Signal(bool)` and a `Node`. Establish both
  at stable addresses before attaching. Detach before moving or destroying
  either. Keep the listener context alive through any active callback.
- A token contains a signal pointer and generation. An old token cannot
  detach a newer subscription on the same live signal. Even a repeated
  `detach` dereferences that pointer: never use a token after the signal
  moves or dies. Do not copy a live signal to relocate it.
- Use one execution context. Avoid recursive writes to a notifying signal.
  The current implementation supplies neither synchronization nor a recursion
  guard. A callback must already be ready when subscription begins.

## Who controls a bound property?

The visibility experiment uses one-way synchronization. Attach writes the
current signal value immediately, replacing any initial node value. A direct
setter changes the node only; it neither updates the signal nor detaches the
listener. The next **notification** writes the source value again. Setting
the signal to its already stored value sends no notification, even if the
node now differs. Detaching leaves the last node value in place.

For predictable ownership, update the source while bound, or detach before
taking permanent manual control. This convention is independent of how the
node was created. The current one-listener limit is per signal, not per node
property. Before generalizing bindings, define how competing sources for one
property are rejected or explicitly replaced.

## Extension criteria

Keep the boolean path simple. Before relying on more complex `T`, specify
copying, ownership and equality. Assigning a slice copies its descriptor,
not its bytes. In-place edits can leave both old and new values pointing to
the same data. Choose an explicit comparison policy, immutable snapshots or
an explicit change notification where ordinary equality is insufficient.
Define floating-point and expensive comparison behavior for their use cases.

Before supporting multiple listeners, define delivery order, cancellation
during delivery, initial notification during dispatch and recursive writes.
Test these rules with callbacks that mutate subscriptions. A scope can own
tokens and release them deterministically; it must not outlive their sources.
Any queued delivery must revalidate the subscription and destination.

Before binding relocatable scene storage, replace long-lived node pointers
with a stable scene access path and checked [node IDs](Scene.md). On each
delivery resolve the destination and call the same setter as imperative code.
Teardown must also handle failure during partial attachment.

Add memos, effects or automatic dependency tracking only for a demonstrated
use case with explicit cost, cycle behavior and cleanup. None may become a
prerequisite for event handling, layout or rendering.
