//! Build-root module glue for the macOS example and adapter tests.
//!
//! Zig restricts imports to the module root directory. Keeping this module root
//! at the repository root lets `src/examples/macos_window.zig` and
//! `src/platform/macos.zig` use their `../` imports inside `src/`, while the
//! headless `ziv` module remains untouched and the macOS files are only compiled
//! when the build target is macOS.

const example = @import("src/examples/macos_window.zig");

pub const main = example.main;

test {
    _ = @import("src/platform/macos.zig");
    _ = @import("src/platform/coretext.zig");
    _ = @import("src/showcase.zig");
    _ = @import("src/examples/macos_window.zig");
}
