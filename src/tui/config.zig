//! Where the Authdog services are.

const std = @import("std");
const globals = @import("../globals.zig");
const login = @import("../login.zig");
const EnvMap = std.process.Environ.Map;

pub const Config = struct {
    /// Neither origin ends with a slash.
    api_origin: []const u8 = globals.default_api_origin,
    identity_origin: []const u8 = login.default_identity_origin,
    environment_id: []const u8 = login.default_console_environment_id,
    /// Consulted for proxy settings.
    env: ?*const EnvMap = null,

    /// Fails when an origin would send tokens unencrypted.
    pub fn init(env: *const EnvMap, api_origin: []const u8) error{InsecureOrigin}!Config {
        return .{
            .api_origin = try origin(api_origin),
            .identity_origin = try origin(env.get("AUTHDOG_IDENTITY_ORIGIN") orelse login.default_identity_origin),
            .environment_id = env.get("AUTHDOG_CONSOLE_ENVIRONMENT_ID") orelse login.default_console_environment_id,
            .env = env,
        };
    }
};

/// Bearer tokens go to these, so only https is accepted, or http to this
/// machine for development.
pub fn origin(text: []const u8) error{InsecureOrigin}![]const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "/");
    const uri = std.Uri.parse(trimmed) catch return error.InsecureOrigin;
    const host = uri.host orelse return error.InsecureOrigin;
    if (host.isEmpty() or uri.user != null or uri.query != null or uri.fragment != null) return error.InsecureOrigin;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return trimmed;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InsecureOrigin;
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |local| {
        if (std.ascii.eqlIgnoreCase(host.percent_encoded, local)) return trimmed;
    }
    return error.InsecureOrigin;
}

const testing = std.testing;

test "origins lose their trailing slash" {
    var env: EnvMap = .init(testing.allocator);
    defer env.deinit();
    const config: Config = try .init(&env, "https://api.example.com/");
    try testing.expectEqualStrings("https://api.example.com", config.api_origin);
    try testing.expectEqualStrings(login.default_identity_origin, config.identity_origin);
}

test "tokens are only sent over https or to this machine" {
    for ([_][]const u8{ "https://a.example", "http://localhost:8787", "http://127.0.0.1:1", "http://[::1]:1" }) |ok|
        _ = try origin(ok);
    for ([_][]const u8{
        "http://api.authdog.com",       "http://localhost.evil.com", "http://127.0.0.1.evil.com",
        "http://localhost@evil.com",    "ftp://localhost",           "api.authdog.com",
        "https://",                     "",                          "https://user:pw@a.example",
        "https://a.example/?redirect=",
    }) |bad| try testing.expectError(error.InsecureOrigin, origin(bad));
}
