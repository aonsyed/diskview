//! The test root: every module whose tests must run. Referencing a file
//! here pulls its `test` blocks into the test binary — without this,
//! only the root module's own tests are collected, and a module's tests
//! can rot silently while `zig build test` stays green (which is exactly
//! what happened to config.zig's min-age expectations).

test {
    _ = @import("main.zig");
    _ = @import("config.zig");
    _ = @import("classify.zig");
    _ = @import("history.zig");
    _ = @import("probe.zig");
    _ = @import("removal.zig");
}
