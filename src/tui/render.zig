//! Text for the detail views.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = Io.Writer;

/// An indented outline, like `kubectl describe`.
pub fn outline(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    writeOutline(&out.writer, value, 0) catch return error.OutOfMemory;
    return std.mem.trimEnd(u8, out.written(), "\n");
}

pub fn json(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2 });
}

fn writeOutline(w: *Writer, value: Value, depth: usize) Writer.Error!void {
    switch (value) {
        .object => |object| {
            // Line the values up, unless one long name would push them away.
            var column: usize = 0;
            for (object.keys(), object.values()) |key, field| {
                if (!isNested(field)) column = @max(column, @min(key.len, 28));
            }
            for (object.keys(), object.values()) |key, field| {
                try w.splatByteAll(' ', depth);
                try w.print("{s}:", .{key});
                if (isNested(field)) {
                    try w.writeByte('\n');
                    try writeOutline(w, field, depth + 2);
                } else {
                    try w.splatByteAll(' ', column -| key.len + 2);
                    try writeLeaf(w, field);
                    try w.writeByte('\n');
                }
            }
        },
        .array => |array| for (array.items, 1..) |item, n| {
            try w.splatByteAll(' ', depth);
            if (isNested(item)) {
                try w.print("[{d}]\n", .{n});
                try writeOutline(w, item, depth + 2);
            } else {
                try w.writeAll("- ");
                try writeLeaf(w, item);
                try w.writeByte('\n');
            }
        },
        else => {
            try writeLeaf(w, value);
            try w.writeByte('\n');
        },
    }
}

fn isNested(value: Value) bool {
    return switch (value) {
        .object => |object| object.count() > 0,
        .array => |array| array.items.len > 0,
        else => false,
    };
}

fn writeLeaf(w: *Writer, value: Value) Writer.Error!void {
    switch (value) {
        .null => try w.writeAll("-"),
        .bool => |b| try w.print("{}", .{b}),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |n| try w.print("{d}", .{n}),
        .number_string => |s| try w.writeAll(s),
        // One field stays one line.
        .string => |s| for (s) |c| try w.writeByte(if (c == '\n' or c == '\r') ' ' else c),
        .object, .array => try w.writeAll("(none)"),
    }
}

/// The payload of a JWT. The signature is not checked, so this is only for
/// showing.
pub fn claims(arena: Allocator, token: []const u8) !Value {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next();
    const payload = parts.next() orelse return error.NotAJwt;
    if (parts.next() == null or parts.next() != null) return error.NotAJwt;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const bytes = try arena.alloc(u8, decoder.calcSizeForSlice(payload) catch return error.NotAJwt);
    decoder.decode(bytes, payload) catch return error.NotAJwt;
    const value = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAJwt,
    };
    return if (value == .object) value else error.NotAJwt;
}

/// The claims with readable times. Leaves out `sid`, which identifies the
/// session.
pub fn claimsOutline(arena: Allocator, token: []const u8, now_seconds: i64) ![]const u8 {
    var value = try claims(arena, token);
    _ = value.object.orderedRemove("sid");
    for ([_][]const u8{ "iat", "nbf", "exp" }) |field| {
        const time = value.object.getPtr(field) orelse continue;
        if (time.* != .integer) continue;
        const seconds = time.integer;
        const expired = std.mem.eql(u8, field, "exp") and seconds <= now_seconds;
        var buffer: [32]u8 = undefined;
        time.* = .{ .string = try std.fmt.allocPrint(arena, "{s}{s}", .{
            formatTime(&buffer, seconds), if (expired) " (expired)" else "",
        }) };
    }
    return outline(arena, value);
}

/// Who the token says is signed in, for the header.
pub fn user(arena: Allocator, token: []const u8) ?[]const u8 {
    const value = claims(arena, token) catch return null;
    for ([_][]const u8{ "email", "name", "externalid", "sub" }) |field| {
        const found = value.object.get(field) orelse continue;
        if (found == .string and found.string.len > 0) return found.string;
    }
    return null;
}

/// Whether the token says it is no longer valid. Tokens that do not say are
/// left for the API to judge.
pub fn isExpired(arena: Allocator, token: []const u8, now_seconds: i64) bool {
    const value = claims(arena, token) catch return false;
    const exp = value.object.get("exp") orelse return false;
    return exp == .integer and exp.integer <= now_seconds;
}

/// UTC, as `2024-03-09T16:00:00Z`. Falls back to the number.
fn formatTime(buffer: *[32]u8, seconds: i64) []const u8 {
    const last = 253_402_300_799; // 9999-12-31T23:59:59Z
    if (seconds < 0 or seconds > last) return std.fmt.bufPrint(buffer, "{d}", .{seconds}) catch unreachable;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year.year,             month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    }) catch unreachable;
}

const testing = std.testing;

fn testToken(arena: Allocator, payload: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const encoded = encoder.encode(try arena.alloc(u8, encoder.calcSize(payload.len)), payload);
    return std.fmt.allocPrint(arena, "xx.{s}.sig", .{encoded});
}

test "an outline aligns fields and nests objects" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, arena,
        \\{"user":{"active":true,"displayName":"Jane\nDoe","addresses":[],"emails":[{"id":"u1","type":null}],"roles":["a","b"]},"code":200}
    , .{});
    try testing.expectEqualStrings(
        \\user:
        \\  active:       true
        \\  displayName:  Jane Doe
        \\  addresses:    (none)
        \\  emails:
        \\    [1]
        \\      id:    u1
        \\      type:  -
        \\  roles:
        \\    - a
        \\    - b
        \\code:  200
    , try outline(arena, value));
}

test "claims are readable and leave out the session id" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = try testToken(arena, "{\"sub\":\"u1\",\"sid\":\"SECRET\",\"iat\":1710000000,\"exp\":1710086400}");
    try testing.expectEqualStrings(
        \\sub:  u1
        \\iat:  2024-03-09T16:00:00Z
        \\exp:  2024-03-10T16:00:00Z (expired)
    , try claimsOutline(arena, token, 1_800_000_000));
    try testing.expectEqualStrings("u1", user(arena, token).?);
    try testing.expect(isExpired(arena, token, 1710086400));
    try testing.expect(!isExpired(arena, token, 1710086399));
    try testing.expect(!isExpired(arena, "opaque", 1710086400));
}

test "tokens that are not JWTs are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "", "opaque", "a.b", "a.!!.c", "a.e30.c.d", "a.MTI.c" }) |token|
        try testing.expectError(error.NotAJwt, claims(arena, token));
}

test "times outside the calendar stay numbers" {
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("-1", formatTime(&buffer, -1));
    try testing.expectEqualStrings("9223372036854775807", formatTime(&buffer, std.math.maxInt(i64)));
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", formatTime(&buffer, 0));
}
