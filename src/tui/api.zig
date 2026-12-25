//! The REST API: what can be asked, and turning answers into table rows.

const std = @import("std");
const http = @import("http.zig");
const render = @import("render.zig");
const redactValue = @import("../api_cmd.zig").redactValue;
const Config = @import("config.zig").Config;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Query = union(enum) {
    organizations,
    tenants: struct { organization: ?[]const u8 },
    projects: struct { tenant: []const u8 },
    environments: struct { tenant: []const u8, project: []const u8 },
    identity,

    pub fn dupe(self: Query, arena: Allocator) Allocator.Error!Query {
        return switch (self) {
            .organizations, .identity => self,
            .tenants => |q| .{ .tenants = .{ .organization = if (q.organization) |id| try arena.dupe(u8, id) else null } },
            .projects => |q| .{ .projects = .{ .tenant = try arena.dupe(u8, q.tenant) } },
            .environments => |q| .{ .environments = .{
                .tenant = try arena.dupe(u8, q.tenant),
                .project = try arena.dupe(u8, q.project),
            } },
        };
    }

    pub fn url(self: Query, arena: Allocator, origin: []const u8) Allocator.Error![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        self.writeUrl(&out.writer, origin) catch return error.OutOfMemory;
        return out.written();
    }

    fn writeUrl(self: Query, w: *Io.Writer, origin: []const u8) Io.Writer.Error!void {
        try w.print("{s}/v1/", .{origin});
        switch (self) {
            .organizations => try w.writeAll("organizations"),
            .identity => try w.writeAll("userinfo"),
            .tenants => |q| {
                try w.writeAll("tenants");
                if (q.organization) |id| {
                    // Gateways differ in which spelling they pass on.
                    try w.writeAll("?organization_id=");
                    try http.encode(w, id);
                    try w.writeAll("&organizationId=");
                    try http.encode(w, id);
                }
            },
            .projects => |q| {
                try w.writeAll("tenants/");
                try http.encode(w, q.tenant);
                try w.writeAll("/projects");
            },
            .environments => |q| {
                try w.writeAll("tenants/");
                try http.encode(w, q.tenant);
                try w.writeAll("/applications/");
                try http.encode(w, q.project);
                try w.writeAll("/environments");
            },
        }
    }

    /// The field holding the array, in answers that are objects.
    fn listField(self: Query) []const u8 {
        return switch (self) {
            .identity => unreachable,
            inline else => |_, tag| @tagName(tag),
        };
    }
};

pub const Row = struct {
    id: []const u8,
    /// Empty when the API has none.
    name: []const u8 = "",
    kind: []const u8 = "",
    /// Organizations a tenant belongs to.
    organizations: []const []const u8 = &.{},
    /// The whole object, for the detail views.
    value: Value,

    pub fn label(self: Row) []const u8 {
        return if (self.name.len > 0) self.name else self.id;
    }
};

pub const Data = union(enum) {
    rows: []const Row,
    value: Value,
    failed: Failure,
};

pub const Failure = struct {
    message: []const u8,
    /// The API did not accept the token.
    unauthorized: bool = false,
};

/// A query running on another thread. Poll `isDone`, then read `data`.
pub const Load = struct {
    gpa: Allocator,
    io: Io,
    config: Config,
    arena: std.heap.ArenaAllocator,
    query: Query,
    token: []const u8,
    future: Io.Future(void),
    done: std.atomic.Value(bool) = .init(false),
    data: Data = .{ .failed = .{ .message = "" } },

    pub fn start(gpa: Allocator, io: Io, config: Config, token: []const u8, query: Query) !*Load {
        const load = try gpa.create(Load);
        errdefer gpa.destroy(load);
        load.* = .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .arena = .init(gpa),
            .query = undefined,
            .token = undefined,
            .future = undefined,
        };
        errdefer load.arena.deinit();
        // The session it comes from can be reloaded while this runs.
        load.config.api_origin = try load.arena.allocator().dupe(u8, config.api_origin);
        load.query = try query.dupe(load.arena.allocator());
        load.token = try load.arena.allocator().dupe(u8, token);
        load.future = try io.concurrent(run, .{load});
        return load;
    }

    fn run(load: *Load) void {
        load.data = fetch(load) catch |err| .{ .failed = .{ .message = http.describe(err) } };
        load.done.store(true, .release);
    }

    pub fn isDone(load: *const Load) bool {
        return load.done.load(.acquire);
    }

    /// Cancels the query if it is still running and frees everything,
    /// including `data`.
    pub fn destroy(load: *Load) void {
        load.future.cancel(load.io);
        load.arena.deinit();
        load.gpa.destroy(load);
    }
};

fn fetch(load: *Load) !Data {
    const arena = load.arena.allocator();
    // The API answers an expired token with empty lists, which would look
    // like an account that has nothing.
    if (render.isExpired(arena, load.token, Io.Clock.real.now(load.io).toSeconds()))
        return .{ .failed = .{ .message = "Your session has expired.", .unauthorized = true } };
    const response = try http.send(load.gpa, arena, load.io, load.config, .{
        .url = try load.query.url(arena, load.config.api_origin),
        .token = load.token,
    });
    if (response.status.class() != .success) return .{ .failed = .{
        .message = try failureMessage(arena, response),
        .unauthorized = response.status == .unauthorized,
    } };
    var value = std.json.parseFromSliceLeaky(Value, arena, response.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .failed = .{ .message = "The API did not answer with valid JSON." } },
    };
    // Detail views show every field.
    redactValue(&value);
    if (load.query == .identity) return .{ .value = value };
    const rows = try parseRows(arena, load.query.listField(), value);
    switch (load.query) {
        .tenants => |q| if (q.organization) |id| return inOrganization(arena, rows, id),
        else => {},
    }
    return .{ .rows = rows };
}

/// Includes the `error` and `detail` the API sends with a failure.
fn failureMessage(arena: Allocator, response: http.Response) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d} {s}", .{ @intFromEnum(response.status), response.status.phrase() orelse "" });
    const value: Value = std.json.parseFromSliceLeaky(Value, arena, response.body, .{}) catch .null;
    const summary = string(value, "error") orelse "";
    const detail = string(value, "detail") orelse "";
    if (summary.len > 0) try out.print(arena, ": {s}", .{summary});
    if (detail.len > 0) try out.print(arena, ": {s}", .{detail});
    if (summary.len + detail.len == 0 and response.body.len > 0) {
        var cut = @min(response.body.len, 500);
        while (cut > 0 and cut < response.body.len and response.body[cut] & 0xc0 == 0x80) cut -= 1;
        try out.print(arena, ": {s}", .{response.body[0..cut]});
    }
    if (std.mem.indexOf(u8, out.items, "error code: 1003") != null) try out.appendSlice(arena,
        \\
        \\
        \\Hint for operators: Cloudflare 1003 means the API Worker reached Management by IP address. Set MANAGEMENT_ENDPOINT to https://mgt.authdog.com/graphql.
    );
    return out.items;
}

/// A trimmed, non-empty string field.
fn string(value: Value, field: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(field) orelse return null;
    if (found != .string) return null;
    const text = std.mem.trim(u8, found.string, " \t\r\n");
    return if (text.len == 0) null else text;
}

fn firstString(value: Value, fields: []const []const u8) ?[]const u8 {
    for (fields) |field| if (string(value, field)) |text| return text;
    return null;
}

/// Reads the array in `field`, or the answer itself when it is an array.
/// Sorted by name, without duplicates.
fn parseRows(arena: Allocator, field: []const u8, value: Value) Allocator.Error![]Row {
    const items: []const Value = switch (value) {
        .array => |array| array.items,
        .object => |object| if (object.get(field)) |found| switch (found) {
            .array => |array| array.items,
            else => &.{},
        } else &.{},
        else => &.{},
    };
    var rows: std.ArrayList(Row) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (items) |item| {
        const id = string(item, "id") orelse continue;
        // These would change the path of the requests built from them.
        if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) continue;
        if ((try seen.getOrPut(arena, id)).found_existing) continue;
        try rows.append(arena, .{
            .id = id,
            .name = firstString(item, &.{ "name", "title", "displayName", "display_name" }) orelse "",
            .kind = string(item, "type") orelse "",
            .organizations = try organizationIds(arena, item),
            .value = item,
        });
    }
    std.mem.sort(Row, rows.items, {}, struct {
        fn lessThan(_: void, a: Row, b: Row) bool {
            return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.id, b.id),
            };
        }
    }.lessThan);
    return rows.items;
}

/// The API has used several spellings for a tenant's organizations.
fn organizationIds(arena: Allocator, item: Value) Allocator.Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    if (item != .object) return ids.items;
    for ([_][]const u8{ "organizationIds", "organization_ids" }) |field| {
        const list = item.object.get(field) orelse continue;
        if (list != .array) continue;
        for (list.array.items) |entry| {
            if (entry != .string) continue;
            const id = std.mem.trim(u8, entry.string, " \t\r\n");
            if (id.len > 0) try ids.append(arena, id);
        }
        break;
    }
    const single = firstString(item, &.{ "organization_id", "organizationId", "org_id", "organizationUUID", "organizationUuid" }) orelse
        if (item.object.get("organization")) |nested| string(nested, "id") else null;
    if (single) |id| {
        for (ids.items) |known| {
            if (std.mem.eql(u8, known, id)) break;
        } else try ids.append(arena, id);
    }
    return ids.items;
}

/// Keeps the tenants of one organization. The API may ignore the filter it
/// is sent, and must not make another organization's tenants look like ours.
fn inOrganization(arena: Allocator, rows: []const Row, id: []const u8) Allocator.Error!Data {
    var kept: std.ArrayList(Row) = .empty;
    var linked = false;
    for (rows) |row| {
        linked = linked or row.organizations.len > 0;
        for (row.organizations) |organization| {
            if (!std.mem.eql(u8, organization, id)) continue;
            try kept.append(arena, row);
            break;
        }
    }
    if (rows.len > 0 and !linked) return .{ .failed = .{
        .message = "The API returned tenants without saying which organization they belong to, so they cannot be listed for this one. Try again, or run :tenants all.",
    } };
    return .{ .rows = kept.items };
}

const testing = std.testing;

fn testRows(arena: Allocator, field: []const u8, json: []const u8) ![]Row {
    return parseRows(arena, field, try std.json.parseFromSliceLeaky(Value, arena, json, .{}));
}

test "rows are sorted by name, trimmed and unique" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rows = try testRows(arena_state.allocator(), "projects",
        \\{"projects":[{"id":"p2","name":"zeta"},{"id":" p1 ","name":"App","type":"web"},{"id":"p3"},
        \\{"id":"p2","name":"again"},{"id":""},{"id":".."},{"name":"no id"},7]}
    );
    try testing.expectEqual(3, rows.len);
    try testing.expectEqualStrings("p3", rows[0].label());
    try testing.expectEqualStrings("p1", rows[1].id);
    try testing.expectEqualStrings("web", rows[1].kind);
    try testing.expectEqualStrings("zeta", rows[2].label());
}

test "an answer can be a bare array, and odd shapes are empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(1, (try testRows(arena, "tenants", "[{\"id\":\"a\"}]")).len);
    for ([_][]const u8{ "{}", "null", "{\"tenants\":3}", "\"x\"" }) |json|
        try testing.expectEqual(0, (try testRows(arena, "tenants", json)).len);
}

test "every spelling of a tenant's organization is read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"id\":\"t\",\"organizationIds\":[\"o\"]}",
        "{\"id\":\"t\",\"organization_ids\":[\"o\"],\"organizationId\":\"o\"}",
        "{\"id\":\"t\",\"organizationId\":\" o \"}",
        "{\"id\":\"t\",\"org_id\":\"o\"}",
        "{\"id\":\"t\",\"organization\":{\"id\":\"o\"}}",
    }) |json| {
        const rows = try testRows(arena, "", try std.fmt.allocPrint(arena, "[{s}]", .{json}));
        try testing.expectEqual(1, rows[0].organizations.len);
        try testing.expectEqualStrings("o", rows[0].organizations[0]);
    }
}

test "tenants of other organizations are left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = try testRows(arena, "tenants",
        \\{"tenants":[{"id":"ours","organizationIds":["x"]},{"id":"theirs","organizationIds":["y"]},{"id":"granted","organizationIds":[]}]}
    );
    const ours = try inOrganization(arena, rows, "x");
    try testing.expectEqual(1, ours.rows.len);
    try testing.expectEqualStrings("ours", ours.rows[0].id);
    try testing.expectEqual(0, (try inOrganization(arena, rows, "z")).rows.len);

    // Without any links it is unknown, which is not the same as none.
    const unlinked = try testRows(arena, "tenants", "[{\"id\":\"a\"},{\"id\":\"b\",\"organizationIds\":[]}]");
    try testing.expect(try inOrganization(arena, unlinked, "x") == .failed);
    try testing.expectEqual(0, (try inOrganization(arena, &.{}, "x")).rows.len);
}

test "ids are encoded into URLs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const o = "https://api.example.com";
    try testing.expectEqualStrings(o ++ "/v1/tenants", try (Query{ .tenants = .{ .organization = null } }).url(arena, o));
    try testing.expectEqualStrings(
        o ++ "/v1/tenants?organization_id=a%26b&organizationId=a%26b",
        try (Query{ .tenants = .{ .organization = "a&b" } }).url(arena, o),
    );
    try testing.expectEqualStrings(
        o ++ "/v1/tenants/t%2F1/applications/p/environments",
        try (Query{ .environments = .{ .tenant = "t/1", .project = "p" } }).url(arena, o),
    );
}

test "failures show what the API said" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("403 Forbidden: Failed: upstream", try failureMessage(arena, .{
        .status = .forbidden,
        .body = "{\"error\":\"Failed\",\"detail\":\"upstream\"}",
    }));
    try testing.expectEqualStrings("502 Bad Gateway: <html>", try failureMessage(arena, .{ .status = .bad_gateway, .body = "<html>" }));
    const hinted = try failureMessage(arena, .{ .status = .forbidden, .body = "{\"detail\":\"error code: 1003\"}" });
    try testing.expect(std.mem.indexOf(u8, hinted, "MANAGEMENT_ENDPOINT") != null);
}
