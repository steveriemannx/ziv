# Ziv — Zig Interface & View

Ziv is an independent Zig GUI project inspired by [Euv](https://github.com/euv-dev/euv).
Applications keep a scene alive across frames and can edit it directly.
The current focus is the retained imperative API. [Declarative construction](docs/Declarative.md)
and further [reactive development](docs/Reactive.md) are deferred. The two
extensions are independent; only a small opt-in binding experiment exists today.
Neither a WebView nor a virtual DOM is part of the design.

## Getting started

Use Zig 0.17.1. No sibling checkout, Rust toolchain or system GUI SDK is needed
for the initial headless tests.

```sh
zig build test
zig build test -Dreactive=true
```

The `ziv` module provides retained nodes, fixed or growable scene storage,
generation-checked `NodeId` handles, parent/child links and scoped subtree
destruction with independent paint, layout and semantic requests. Headless
modules provide a retained box layout, draw commands, a deterministic software
rasterizer, hit testing/focus/pointer capture, UTF-8 text measurement and
wrapping, and a host-driven runtime loop with explicit wakeups. These modules
are composed by the caller today. The opt-in configuration adds a signal and a
single-node binding for stable standalone `Node` addresses. There is no native
window host, control library or automatic Scene-to-layout adapter yet.

## Design guide

Start with the [Zig design principles](docs/DesignPrinciples.md) and
[architecture](docs/Architecture.md). The architecture distinguishes the
working slice from the [scene contract](docs/Scene.md),
[memory model](docs/Memory.md), [host loop](docs/Runtime.md) and
[optional bindings](docs/Reactive.md). See the [roadmap](docs/Roadmap.md)
for acceptance criteria and the [platform matrix](docs/Platforms.md) for
deployment targets.

## License

Ziv is licensed under the [MIT License](LICENSE).
