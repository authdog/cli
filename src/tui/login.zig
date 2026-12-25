//! Browser sign-in that runs next to the interface. `../login.zig` is the one
//! for the command line.
//!
//! The CLI listens on 127.0.0.1 and opens Identity's sign-in page. After
//! signing in, Identity sends the browser back here with a one-time grant,
//! which the CLI redeems for tokens.
//!
//! The address the browser returns to has a random part. Without it, any web
//! page could guess the port and hand this CLI a grant for someone else's
//! account.

const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");
const Config = @import("config.zig").Config;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const callback_path = "/oauth/callback/";
const nonce_len = 32;
const grant_len = 64;
/// Identity forgets the sign-in after this long.
const browser_timeout: Io.Duration = .fromSeconds(8 * 60);
const redeem_attempts = 5;

pub const Tokens = struct { access: []const u8, refresh: []const u8 };

pub const Options = struct {
    open_browser: bool = true,
};

/// A sign-in running on another thread. Poll `isDone`, then read `outcome`.
pub const Login = struct {
    gpa: Allocator,
    io: Io,
    config: Config,
    arena: std.heap.ArenaAllocator,
    server: Io.net.Server,
    nonce: [nonce_len]u8,
    /// Where to sign in, for users whose browser did not open.
    url: []const u8,
    options: Options,
    future: Io.Future(void),

    grant: [grant_len]u8 = undefined,
    grant_taken: std.atomic.Value(bool) = .init(false),
    /// Set when there is a grant, or none can come any more.
    settled: Io.Event = .unset,

    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .{ .failed = "" },

    pub const Outcome = union(enum) {
        tokens: Tokens,
        failed: []const u8,
    };

    pub fn start(gpa: Allocator, io: Io, config: Config, options: Options) !*Login {
        const login = try gpa.create(Login);
        errdefer gpa.destroy(login);
        login.* = .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .arena = .init(gpa),
            .server = undefined,
            .nonce = undefined,
            .url = undefined,
            .options = options,
            .future = undefined,
        };
        errdefer login.arena.deinit();

        var random: [nonce_len / 2]u8 = undefined;
        try io.randomSecure(&random);
        login.nonce = std.fmt.bytesToHex(random, .lower);
        var session: [16]u8 = undefined;
        try io.randomSecure(&session);

        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        login.server = try address.listen(io, .{});
        errdefer login.server.deinit(io);
        login.url = try signinUrl(login.arena.allocator(), config, session, login.server.socket.address.getPort(), &login.nonce);
        login.future = try io.concurrent(run, .{login});
        return login;
    }

    pub fn isDone(login: *const Login) bool {
        return login.done.load(.acquire);
    }

    /// Stops waiting if still running and frees everything, including the
    /// tokens.
    pub fn destroy(login: *Login) void {
        login.future.cancel(login.io);
        login.server.deinit(login.io);
        login.arena.deinit();
        login.gpa.destroy(login);
    }

    fn run(login: *Login) void {
        login.outcome = login.signIn() catch |err| .{ .failed = switch (err) {
            error.BrowserTimeout => "Nobody signed in within 8 minutes.",
            else => http.describe(err),
        } };
        login.done.store(true, .release);
    }

    fn signIn(login: *Login) !Outcome {
        {
            // Stops the listener as soon as there is a grant.
            var listener = try login.io.concurrent(listen, .{login});
            defer listener.cancel(login.io);
            // Some openers only return when the browser is closed.
            var opener: ?Io.Future(void) = if (login.options.open_browser) try login.io.concurrent(openBrowser, .{login}) else null;
            defer if (opener) |*future| future.cancel(login.io);

            login.settled.waitTimeout(login.io, .{ .duration = .{ .raw = browser_timeout, .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => return error.BrowserTimeout,
                error.Canceled => return error.Canceled,
            };
        }
        if (!login.grant_taken.load(.acquire)) return .{ .failed = "Could not wait for the browser on 127.0.0.1." };
        return login.redeem();
    }

    fn listen(login: *Login) void {
        const io = login.io;
        // Browsers open spare connections they may never use, so each one is
        // read on its own.
        var connections: Io.Group = .init;
        defer connections.cancel(io);
        while (true) {
            const stream = login.server.accept(io) catch |err| switch (err) {
                error.Canceled => return,
                error.ConnectionAborted => continue,
                else => break,
            };
            connections.concurrent(io, serve, .{ login, stream }) catch stream.close(io);
        }
        login.settled.set(io);
    }

    fn serve(login: *Login, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(login.io);
        // Whatever goes wrong on one connection, the next may be the real one.
        login.answer(stream) catch |err| if (err == error.Canceled) return error.Canceled;
    }

    fn answer(login: *Login, stream: Io.net.Stream) !void {
        const io = login.io;
        var read_buffer: [16 * 1024]u8 = undefined;
        var write_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &write_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();

        const grant = parseGrant(request.head.target, &login.nonce);
        if (request.head.method != .GET or grant == null) {
            return request.respond("Not found.\n", .{ .status = .not_found, .keep_alive = false });
        }
        const page = @import("callback_page").html;
        try request.respond(page, .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Cache-Control", .value = "no-store" },
                // The address holds the grant.
                .{ .name = "Referrer-Policy", .value = "no-referrer" },
            },
        });
        if (login.grant_taken.swap(true, .acq_rel)) return;
        login.grant = grant.?;
        login.settled.set(io);
    }

    fn openBrowser(login: *Login) void {
        // The URL is one argument and never passes through a shell.
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", login.url },
            .macos => &.{ "open", login.url },
            else => &.{ "xdg-open", login.url },
        };
        // The sign-in dialog shows the URL, so a failure is not fatal.
        var child = std.process.spawn(login.io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return;
        _ = child.wait(login.io) catch {};
    }

    fn redeem(login: *Login) !Outcome {
        const arena = login.arena.allocator();
        const url = try std.fmt.allocPrint(arena, "{s}/api/v1/cli/oauth/redeem", .{login.config.identity_origin});
        const body = try std.fmt.allocPrint(arena, "{{\"grant\":\"{s}\"}}", .{&login.grant});
        var attempt: u32 = 1;
        while (true) : (attempt += 1) {
            const step: anyerror!Step = if (http.send(login.gpa, arena, login.io, login.config, .{
                .url = url,
                .json = body,
                .timeout = .fromSeconds(45),
            })) |response| try readRedeem(arena, response) else |err| err;
            if (step) |s| switch (s) {
                .outcome => |outcome| return outcome,
                .retry => |message| if (attempt == redeem_attempts) return .{ .failed = message },
            } else |err| {
                if (err == error.Canceled or attempt == redeem_attempts) return err;
            }
            try login.io.sleep(.fromMilliseconds(750), .awake);
        }
    }
};

fn signinUrl(arena: Allocator, config: Config, random: [16]u8, port: u16, nonce: []const u8) ![]const u8 {
    // Identity only accepts a version 4 UUID.
    var id = random;
    id[6] = (id[6] & 0x0f) | 0x40;
    id[8] = (id[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(id, .lower);

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("{s}/signin/", .{config.identity_origin});
    try http.encode(w, config.environment_id);
    try w.print("?cli_sess={s}-{s}-{s}-{s}-{s}&cli_redirect=", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
    try http.encode(w, try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}{s}{s}", .{ port, callback_path, nonce }));
    return out.written();
}

/// The grant in a request for this sign-in's callback address.
fn parseGrant(target: []const u8, nonce: *const [nonce_len]u8) ?[grant_len]u8 {
    const query_start = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    const path = target[0..query_start];
    if (path.len != callback_path.len + nonce_len or !std.mem.startsWith(u8, path, callback_path)) return null;
    if (!std.crypto.timing_safe.eql([nonce_len]u8, path[callback_path.len..][0..nonce_len].*, nonce.*)) return null;

    var pairs = std.mem.splitScalar(u8, target[query_start + 1 ..], '&');
    while (pairs.next()) |pair| {
        const value = std.mem.cutPrefix(u8, pair, "grant=") orelse continue;
        if (value.len != grant_len) return null;
        for (value) |c| if (!std.ascii.isHex(c)) return null;
        return value[0..grant_len].*;
    }
    return null;
}

const Step = union(enum) {
    outcome: Login.Outcome,
    /// Holds the message for when there are no attempts left.
    retry: []const u8,
};

fn readRedeem(arena: Allocator, response: http.Response) Allocator.Error!Step {
    const Body = struct {
        status: []const u8 = "",
        access_token: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    };
    const code = @intFromEnum(response.status);
    const body: Body = std.json.parseFromSliceLeaky(Body, arena, response.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .{},
    };
    // The body may hold tokens, so it is never quoted.
    const message = try std.fmt.allocPrint(arena, "Identity refused the sign-in: {d} {s}", .{ code, body.@"error" orelse "" });
    if (code >= 500 or code == 429 or code == 408) return .{ .retry = message };
    if (code == 410) return .{ .outcome = .{ .failed = "The sign-in expired. Run :login again." } };
    if (response.status.class() != .success or std.mem.eql(u8, body.status, "error")) return .{ .outcome = .{ .failed = message } };
    if (!std.mem.eql(u8, body.status, "complete")) return .{ .retry = "Identity did not finish the sign-in." };

    const access = body.access_token orelse "";
    const refresh = body.refresh_token orelse "";
    if (access.len == 0 or refresh.len == 0) return .{ .outcome = .{ .failed = "Identity answered without tokens." } };
    return .{ .outcome = .{ .tokens = .{ .access = access, .refresh = refresh } } };
}

const testing = std.testing;
const test_nonce: [nonce_len]u8 = @splat('a');
const test_grant: [grant_len]u8 = @splat('1');

test "the sign-in URL has a UUID and the random callback address" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const url = try signinUrl(arena_state.allocator(), .{ .environment_id = "env-id" }, @splat(0xff), 42424, &test_nonce);
    try testing.expectEqualStrings("https://identity.authdog.com/signin/env-id?cli_sess=ffffffff-ffff-4fff-bfff-ffffffffffff" ++
        "&cli_redirect=http%3A%2F%2F127.0.0.1%3A42424%2Foauth%2Fcallback%2F" ++ test_nonce, url);
}

test "only this sign-in's address can deliver a grant" {
    const good = callback_path ++ test_nonce;
    try testing.expectEqualStrings(&test_grant, &parseGrant(good ++ "?a=b&grant=" ++ test_grant, &test_nonce).?);
    for ([_][]const u8{
        "/oauth/callback?grant=" ++ test_grant,
        callback_path ++ "b" ** nonce_len ++ "?grant=" ++ test_grant,
        good ++ "/?grant=" ++ test_grant,
        good,
        good ++ "?grant=nothex",
        good ++ "?grant=" ++ "z" ** grant_len,
        good ++ "?grant=" ++ test_grant ++ "1",
        "",
    }) |target| try testing.expectEqual(null, parseGrant(target, &test_nonce));
}

test "redeem answers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ok = try readRedeem(arena, .{ .status = .ok, .body = "{\"status\":\"complete\",\"access_token\":\"a\",\"refresh_token\":\"b\"}" });
    try testing.expectEqualStrings("a", ok.outcome.tokens.access);
    try testing.expect((try readRedeem(arena, .{ .status = .ok, .body = "{\"status\":\"pending\"}" })) == .retry);
    try testing.expect((try readRedeem(arena, .{ .status = .bad_gateway, .body = "<html>" })) == .retry);
    for ([_]http.Response{
        .{ .status = .ok, .body = "{\"status\":\"complete\",\"access_token\":\"\",\"refresh_token\":\"b\"}" },
        .{ .status = .ok, .body = "{\"status\":\"error\",\"error\":\"oops\"}" },
        .{ .status = .not_found, .body = "{\"status\":\"error\",\"error\":\"invalid_grant\"}" },
        .{ .status = .gone, .body = "{}" },
    }) |response| try testing.expect((try readRedeem(arena, response)).outcome == .failed);
}

/// Plays the browser: one GET, returning the status line.
fn browse(login: *Login, target: []const u8, buffer: []u8) ![]const u8 {
    const io = testing.io;
    const stream = try login.server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{target});
    try writer.interface.flush();
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const line = try reader.interface.takeDelimiterExclusive('\r');
    @memcpy(buffer[0..line.len], line);
    return buffer[0..line.len];
}

test "a whole sign-in, with idle and hostile connections in the way" {
    var identity: http.TestServer = undefined;
    try identity.start(&.{.{
        .prefix = "POST /api/v1/cli/oauth/redeem ",
        .body = "{\"status\":\"complete\",\"access_token\":\"acc\",\"refresh_token\":\"ref\"}",
    }});
    defer identity.stop();
    const login = try Login.start(testing.allocator, testing.io, .{ .identity_origin = identity.origin }, .{ .open_browser = false });
    defer login.destroy();

    const idle = try login.server.socket.address.connect(testing.io, .{ .mode = .stream });
    defer idle.close(testing.io);
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 404 Not Found", try browse(login, "/oauth/callback?grant=" ++ "2" ** grant_len, &buffer));
    try testing.expect(!login.isDone());

    var target: [256]u8 = undefined;
    try testing.expectEqualStrings("HTTP/1.1 200 OK", try browse(login, try std.fmt.bufPrint(&target, "{s}{s}?grant={s}", .{
        callback_path, &login.nonce, &test_grant,
    }), &buffer));
    var waited: u32 = 0;
    while (!login.isDone() and waited < 500) : (waited += 1) try testing.io.sleep(.fromMilliseconds(10), .awake);
    try testing.expect(login.isDone());
    try testing.expectEqualStrings("acc", login.outcome.tokens.access);
    try testing.expect(std.mem.endsWith(u8, identity.last(), "{\"grant\":\"" ++ test_grant ++ "\"}"));
}

test "a sign-in can be abandoned" {
    const login = try Login.start(testing.allocator, testing.io, .{}, .{ .open_browser = false });
    login.destroy();
}
