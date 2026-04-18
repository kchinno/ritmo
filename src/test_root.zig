// Test entry point for the data/format layer. Skips `main.zig` so these
// modules compile and test without dragging in the I/O layer.
comptime {
    _ = @import("cli.zig");
    _ = @import("http.zig");
    _ = @import("request.zig");
    _ = @import("body_source.zig");
    _ = @import("units.zig");
    _ = @import("stats.zig");
    _ = @import("report.zig");
}
