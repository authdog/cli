//! The signed-in session in `credentials.json`, which `../session.zig` also
//! reads and writes, plus what is selected in the terminal UI.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const file_name = "credentials.json";
const max_file = 1024 * 1024;

pub const Session = struct {
    access_token: []const u8,
    refresh_token: []const u8,
    /// The API that issued the session. Its tokens go nowhere else.
    api_origin: ?[]const u8 = null,
    current_organization_id: ?[]const u8 = null,
    current_tenant_id: ?[]const u8 = null,
    current_application_id: ?[]const u8 = null,
    current_environment_id: ?[]const u8 = null,

    /// The selected id at one level, or null when nothing is selected.
    pub fn get(self: Session, scope: Scope) ?[]const u8 {
        const id = std.mem.trim(u8, switch (scope) {
            .organization => self.current_organization_id,
            .tenant => self.current_tenant_id,
            .project => self.current_application_id,
            .environment => self.current_environment_id,
        } orelse return null, " \t\r\n");
        return if (id.len == 0) null else id;
    }

    /// Selects an id. Narrower selections belong to the old one, so they are
    /// cleared when it changes.
    pub fn select(self: *Session, scope: Scope, id: ?[]const u8) void {
        const old = self.get(scope);
        const same = if (old) |a| (if (id) |b| std.mem.eql(u8, a, b) else false) else id == null;
        switch (scope) {
            .organization => self.current_organization_id = id,
            .tenant => self.current_tenant_id = id,
            .project => self.current_application_id = id,
            .environment => self.current_environment_id = id,
        }
        if (same) return;
        const level = @intFromEnum(scope);
        if (level < @intFromEnum(Scope.tenant)) self.current_tenant_id = null;
        if (level < @intFromEnum(Scope.project)) self.current_application_id = null;
        if (level < @intFromEnum(Scope.environment)) self.current_environment_id = null;
    }
};

/// Widest first.
pub const Scope = enum { organization, tenant, project, environment };

pub const Store = struct {
    io: Io,
    /// Created on the first save.
    path: []const u8,

    /// Null when signed out. The session lives in `arena`.
    pub fn load(self: Store, arena: Allocator) !?Session {
        var dir = Io.Dir.cwd().openDir(self.io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(self.io);
        const bytes = dir.readFileAlloc(self.io, file_name, arena, .limited(max_file)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return std.json.parseFromSliceLeaky(Session, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => err,
            else => error.InvalidCredentials,
        };
    }

    /// Replaces the file in one step, so a crash cannot leave half a session.
    pub fn save(self: Store, gpa: Allocator, session: Session) !void {
        const json = try std.json.Stringify.valueAlloc(gpa, session, .{
            .whitespace = .indent_2,
            .emit_null_optional_fields = false,
        });
        defer {
            std.crypto.secureZero(u8, json);
            gpa.free(json);
        }
        var dir = try Io.Dir.cwd().createDirPathOpen(self.io, self.path, .{ .permissions = owner_dir });
        defer dir.close(self.io);
        // Only the owner may read it, from the moment it exists.
        var file = try dir.createFileAtomic(self.io, file_name, .{ .permissions = owner_file, .replace = true });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, json);
        try file.file.sync(self.io);
        try file.replace(self.io);
    }

    pub fn clear(self: Store) !void {
        var dir = Io.Dir.cwd().openDir(self.io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(self.io);
        dir.deleteFile(self.io, file_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

// On Windows the file inherits the access rules of the user's profile.
const owner_file: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
const owner_dir: Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

const testing = std.testing;

fn testStore(arena: Allocator, tmp: *std.testing.TmpDir) !Store {
    return .{ .io = testing.io, .path = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "a", "b" }) };
}

test "a session is saved, read back and cleared" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(arena, &tmp);

    try testing.expectEqual(null, try store.load(arena));
    try store.clear();
    try store.save(testing.allocator, .{ .access_token = "a", .refresh_token = "r", .current_tenant_id = "t" });
    // Saving over an existing file works too.
    try store.save(testing.allocator, .{ .access_token = "a2", .refresh_token = "r", .current_tenant_id = "t" });
    const back = (try store.load(arena)).?;
    try testing.expectEqualStrings("a2", back.access_token);
    try testing.expectEqualStrings("t", back.get(.tenant).?);
    try testing.expectEqual(null, back.get(.organization));

    if (builtin.os.tag != .windows) {
        var dir = try Io.Dir.cwd().openDir(testing.io, store.path, .{});
        defer dir.close(testing.io);
        const stat = try dir.statFile(testing.io, file_name, .{});
        try testing.expectEqual(0o600, @intFromEnum(stat.permissions) & 0o777);
    }

    try store.clear();
    try testing.expectEqual(null, try store.load(arena));
}

test "a damaged file is an error, not a sign-out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try testStore(arena, &tmp);
    var dir = try Io.Dir.cwd().createDirPathOpen(testing.io, store.path, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "{" });
    try testing.expectError(error.InvalidCredentials, store.load(arena));
}

test "changing a selection clears the narrower ones" {
    var s: Session = .{
        .access_token = "",
        .refresh_token = "",
        .current_organization_id = "o",
        .current_tenant_id = " t ",
        .current_application_id = "p",
        .current_environment_id = "e",
    };
    s.select(.tenant, "t");
    try testing.expectEqualStrings("e", s.get(.environment).?);
    s.select(.project, "p2");
    try testing.expectEqual(null, s.get(.environment));
    try testing.expectEqualStrings("t", s.get(.tenant).?);
    s.select(.organization, null);
    try testing.expectEqual(null, s.get(.tenant));
    try testing.expectEqual(null, s.get(.project));
}
