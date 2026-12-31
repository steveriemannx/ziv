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
wrapping, a bitmap pixel font, and a host-driven runtime loop with explicit
wakeups. These modules are composed by the caller today. The opt-in
configuration adds a signal and a single-node binding for stable standalone
`Node` addresses.

## Native macOS example

On a macOS host with Xcode Command Line Tools (or an Xcode SDK), build and run
the native example with:

```sh
zig build run-macos
```

This builds and installs `zig-out/bin/ziv-macos`, then opens an AppKit window.
The example composes a headless showcase from the retained scene, layout,
input, text, paint, software renderer and bitmap font modules, and presents
software-rendered RGBA frames in the window. Adapter conversion tests can be
run with `zig build test-macos`. The example is the first real host, not a
complete native host or framework: full IME/composition guarantees,
accessibility, GPU rendering and other platforms remain planned. The default
library build and headless tests do not require macOS, AppKit, Objective-C or
reactive code; the macOS example is only compiled when the selected target is
macOS, and `run-macos` and `test-macos` report unavailable on other targets.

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
