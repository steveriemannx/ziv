# Declarative construction (deferred)

There is no declarative API today. Revisit this option only after real
imperative control trees demonstrate repeated construction work. A builder
would describe how to create a retained subtree once, without taking control
of subsequent updates.

## Use Zig values and functions

- Start with typed options structs, default fields, enums and ordinary
  functions for reusable components. Use `union(enum)` for a closed set of
  alternatives when it makes handling clearer.
- Consider tuples for fixed heterogeneous children. Keep runtime-sized lists
  expressible with slices or ordinary loops. Use `comptime` for static type
  checks, not to require data, text, dimensions or child counts at build time.
- Accept the same scene and storage policy as imperative construction.
  Forward to the same creation, parenting and property APIs. Expose ordinary
  [scene IDs](Scene.md) for nodes the caller needs to update.
- A temporary description may expire after construction. Copy or explicitly
  borrow retained text and callback contexts under the [memory contract](Memory.md).
  Unwind partial creation on failure before returning an error.

## No separate update model

For example, a builder could create a counter label and return its ID. A
button handler could then update that label through a setter. Alternatively,
the application could attach a binding to the same ID after construction.
The builder needs no knowledge of signals, and a binding needs no knowledge
of how its target was created.

Initial properties are ordinary writes, not persistent rules. Attaching a
binding synchronizes the current source value. See [Reactive](Reactive.md)
for later writes and detachment. Neither an input event nor a notification
implicitly reruns construction. No virtual tree, diff pass, custom parser,
preprocessor or global build context is required.

Before adopting a builder, compare equivalent imperative and declarative
trees for child order, properties, event behavior, invalidation and cleanup
after failed construction. Verify the builder works with reactive imports
excluded. If both extensions exist, also verify that attaching and detaching
the same binding works identically for either construction path.
