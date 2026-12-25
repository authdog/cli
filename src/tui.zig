//! The terminal UI: `authdog tui`, or `authdog` alone in a terminal.

const std = @import("std");
const zui = @import("zui");
const globals = @import("globals.zig");
const out = @import("out.zig");
const session = @import("session.zig");
const App = @import("tui/app.zig").App;
const Config = @import("tui/config.zig").Config;

/// Whether someone is there to use it.
pub fn isInteractive(io: std.Io, opts: globals.GlobalOptions) bool {
    if (opts.non_interactive or opts.format == .json) return false;
    const in = std.Io.File.stdin().isTty(io) catch false;
    return in and (std.Io.File.stdout().isTty(io) catch false);
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    opts: globals.GlobalOptions,
) !void {
    if (!isInteractive(io, opts)) try out.fail(allocator, io, opts.format, "tui needs an interactive terminal");
    const config = Config.init(environ, opts.api_origin) catch
        try out.fail(allocator, io, opts.format, "the API and identity origins must be https URLs, or http on localhost");
    const dir = try session.configDir(allocator, io, environ);

    // Views come and go for as long as it runs, so memory has to be reused.
    const gpa = std.heap.smp_allocator;
    var app: App = .init(gpa, io, config, .{ .io = io, .path = dir });
    defer app.deinit();
    app.start();
    try zui.run(App, &app, .{ .allocator = gpa, .io = io });
}

test {
    _ = @import("tui/app.zig");
    _ = @import("tui/api.zig");
    _ = @import("tui/commands.zig");
    _ = @import("tui/config.zig");
    _ = @import("tui/http.zig");
    _ = @import("tui/login.zig");
    _ = @import("tui/render.zig");
    _ = @import("tui/session.zig");
}
