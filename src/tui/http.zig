//! JSON over HTTP, with a time limit.

const std = @import("std");
const build_options = @import("build_options");
const Config = @import("config.zig").Config;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Client = std.http.Client;

const max_body = 8 * 1024 * 1024;

pub const Request = struct {
    url: []const u8,
    token: ?[]const u8 = null,
    /// Sent as a POST when set.
    json: ?[]const u8 = null,
    timeout: Io.Duration = .fromSeconds(15),
};

pub const Response = struct {
    status: std.http.Status,
    body: []const u8,
};

/// Sends a request and reads the response into `arena`. Redirects are not
/// followed, so the token only ever goes to the host in `url`.
pub fn send(gpa: Allocator, arena: Allocator, io: Io, config: Config, request: Request) !Response {
    var task: Task = .{ .gpa = gpa, .arena = arena, .io = io, .config = config, .request = request };
    var future = try io.concurrent(Task.run, .{&task});
    // Also stops the exchange when this call is itself canceled.
    defer future.cancel(io);
    task.finished.waitTimeout(io, .{ .duration = .{ .raw = request.timeout, .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => return error.Timeout,
        error.Canceled => return error.Canceled,
    };
    return task.outcome;
}

const Task = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    config: Config,
    request: Request,
    outcome: anyerror!Response = error.Canceled,
    finished: Io.Event = .unset,

    fn run(task: *Task) void {
        task.outcome = task.exchange();
        task.finished.set(task.io);
    }

    fn exchange(task: *Task) !Response {
        const request = task.request;
        const arena = task.arena;
        var client: Client = .{ .allocator = task.gpa, .io = task.io };
        defer client.deinit();
        if (task.config.env) |env| try client.initDefaultProxies(arena, env);

        // A line break here would let the token add headers of its own.
        if (request.token) |token| for (token) |c| {
            if (c <= ' ' or c >= 0x7f) return error.InvalidToken;
        };

        var req = try client.request(if (request.json == null) .GET else .POST, try std.Uri.parse(request.url), .{
            .keep_alive = false,
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = "authdog/" ++ build_options.version },
                .authorization = if (request.token) |token|
                    .{ .override = try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) }
                else
                    .omit,
                .content_type = if (request.json == null) .omit else .{ .override = "application/json" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json" }},
        });
        defer {
            // Otherwise `deinit` reads whatever is left of the body.
            if (req.connection) |c| c.closing = true;
            req.deinit();
        }

        if (request.json) |json| {
            req.transfer_encoding = .{ .content_length = json.len };
            var body = try req.sendBodyUnflushed(&.{});
            try body.writer.writeAll(json);
            try body.end();
            try req.connection.?.flush();
        } else {
            try req.sendBodiless();
        }

        var response = try req.receiveHead(&.{});
        const status = response.head.status;
        const window = try arena.alloc(u8, switch (response.head.content_encoding) {
            .identity => 0,
            .deflate, .gzip => std.compress.flate.max_window_len,
            .zstd => std.compress.zstd.default_window_len,
            .compress => return error.HttpContentEncodingUnsupported,
        });
        var transfer_buffer: [4096]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, window);
        const body = reader.allocRemaining(arena, .limited(max_body)) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => return err,
        };
        return .{ .status = status, .body = body };
    }
};

/// A sentence for the user. Unlisted errors fall back to their name.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.Timeout => "The server took too long to answer.",
        error.ConnectionRefused => "Connection refused.",
        error.UnknownHostName, error.NoAddressReturned, error.NameServerFailure => "Host not found. Check your network.",
        error.NetworkUnreachable, error.HostUnreachable => "Host unreachable. Check your network.",
        error.ConnectionResetByPeer, error.HttpConnectionClosing => "The server closed the connection.",
        error.TlsInitializationFailed => "TLS handshake failed. The certificate may not be trusted.",
        error.CertificateBundleLoadFailure => "Could not load the system certificates.",
        error.StreamTooLong => "The response is too large.",
        error.InvalidToken => "The saved token is damaged. Sign in again.",
        error.OutOfMemory => "Out of memory.",
        else => @errorName(err),
    };
}

/// Percent-encodes everything but unreserved characters, so the text stays
/// one path segment or query value.
pub fn encode(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null)
            try w.writeByte(c)
        else
            try w.print("%{X:0>2}", .{c});
    }
}

const testing = std.testing;

/// Answers requests on this machine from a list of canned replies.
pub const TestServer = struct {
    pub const Route = struct {
        /// Matched against the start of the request line and headers.
        prefix: []const u8,
        status: []const u8 = "200 OK",
        body: []const u8 = "",
        /// Accept the request and never answer.
        hang: bool = false,
    };

    server: Io.net.Server,
    future: Io.Future(void),
    routes: []const Route,
    origin_buffer: [32]u8,
    origin: []const u8,
    /// The last request.
    seen: [8192]u8,
    seen_len: usize,

    pub fn start(self: *TestServer, routes: []const Route) !void {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        self.server = try address.listen(testing.io, .{});
        self.routes = routes;
        self.seen_len = 0;
        self.origin = try std.fmt.bufPrint(&self.origin_buffer, "http://127.0.0.1:{d}", .{self.server.socket.address.getPort()});
        self.future = try testing.io.concurrent(serve, .{self});
    }

    pub fn stop(self: *TestServer) void {
        self.future.cancel(testing.io);
        self.server.deinit(testing.io);
    }

    pub fn last(self: *const TestServer) []const u8 {
        return self.seen[0..self.seen_len];
    }

    fn serve(self: *TestServer) void {
        while (true) self.answer() catch |err| switch (err) {
            error.Canceled => return,
            else => {},
        };
    }

    fn answer(self: *TestServer) !void {
        const io = testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buffer: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var len: usize = 0;
        while (std.mem.indexOf(u8, self.seen[0..len], "\r\n\r\n") == null) : (len += 1)
            self.seen[len] = try reader.interface.takeByte();
        if (std.mem.indexOf(u8, self.seen[0..len], "content-length: ")) |at| {
            const rest = self.seen[at + "content-length: ".len .. len];
            const n = try std.fmt.parseInt(usize, rest[0..std.mem.indexOf(u8, rest, "\r\n").?], 10);
            try reader.interface.readSliceAll(self.seen[len..][0..n]);
            len += n;
        }
        self.seen_len = len;

        const route: Route = for (self.routes) |route| {
            if (std.mem.startsWith(u8, self.last(), route.prefix)) break route;
        } else .{ .prefix = "", .status = "404 Not Found" };
        if (route.hang) return io.sleep(.fromSeconds(60), .awake);
        var writer = stream.writer(io, &.{});
        try writer.interface.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ route.status, route.body.len, route.body });
        try writer.interface.flush();
    }
};

fn testSend(arena: *std.heap.ArenaAllocator, server: *TestServer, request: Request) !Response {
    var r = request;
    r.url = try std.fmt.allocPrint(arena.allocator(), "{s}{s}", .{ server.origin, request.url });
    return send(testing.allocator, arena.allocator(), testing.io, .{}, r);
}

test "a GET carries the token and returns the body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start(&.{.{ .prefix = "GET /x ", .body = "{}" }});
    defer server.stop();
    const r = try testSend(&arena, &server, .{ .url = "/x", .token = "tok" });
    try testing.expectEqual(.ok, r.status);
    try testing.expectEqualStrings("{}", r.body);
    try testing.expect(std.mem.indexOf(u8, server.last(), "authorization: Bearer tok\r\n") != null);
}

test "redirects are not followed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start(&.{.{ .prefix = "GET /x ", .status = "302 Found\r\nLocation: http://127.0.0.1:1/" }});
    defer server.stop();
    try testing.expectEqual(.found, (try testSend(&arena, &server, .{ .url = "/x", .token = "tok" })).status);
}

test "a server that never answers times out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var server: TestServer = undefined;
    try server.start(&.{.{ .prefix = "GET", .hang = true }});
    defer server.stop();
    try testing.expectError(error.Timeout, testSend(&arena, &server, .{ .url = "/", .timeout = .fromMilliseconds(50) }));
}

test "a token cannot smuggle headers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidToken, send(testing.allocator, arena.allocator(), testing.io, .{}, .{
        .url = "http://127.0.0.1:1/",
        .token = "a\r\nX-Evil: 1",
    }));
}

test "encoding keeps text inside one path segment" {
    var buffer: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try encode(&w, "../a?b=c d-1");
    try testing.expectEqualStrings("..%2Fa%3Fb%3Dc%20d-1", w.buffered());
}
