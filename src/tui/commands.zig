//! What can be typed after `:`.

const std = @import("std");

pub const Command = enum {
    organizations,
    tenants,
    projects,
    environments,
    whoami,
    status,
    login,
    logout,
    help,
    quit,
};

pub const Info = struct {
    command: Command,
    /// The first one is the full name.
    names: []const []const u8,
    description: []const u8,
};

pub const all = [_]Info{
    .{ .command = .organizations, .names = &.{ "organizations", "orgs", "org", "o", "browse" }, .description = "List organizations" },
    .{ .command = .tenants, .names = &.{ "tenants", "tenant", "t" }, .description = "List tenants. Also: all, clear, or a tenant id" },
    .{ .command = .projects, .names = &.{ "projects", "project", "p" }, .description = "List the current tenant's projects" },
    .{ .command = .environments, .names = &.{ "environments", "envs", "env", "e" }, .description = "List the current project's environments" },
    .{ .command = .whoami, .names = &.{ "whoami", "me" }, .description = "Show who the API says you are" },
    .{ .command = .status, .names = &.{ "status", "session" }, .description = "Show the saved session" },
    .{ .command = .login, .names = &.{"login"}, .description = "Sign in with the browser" },
    .{ .command = .logout, .names = &.{"logout"}, .description = "Delete the saved session" },
    .{ .command = .help, .names = &.{ "help", "h", "?" }, .description = "Show commands and keys" },
    .{ .command = .quit, .names = &.{ "quit", "q", "exit" }, .description = "Leave" },
};

/// Full names, for completion.
pub const names = blk: {
    var list: [all.len][]const u8 = undefined;
    for (all, &list) |info, *name| name.* = info.names[0];
    break :blk list;
};

pub const Line = struct {
    command: Command,
    /// Empty when there is none.
    argument: []const u8 = "",
};

pub fn parse(text: []const u8) error{ UnknownCommand, TooManyArguments }!Line {
    var words = std.mem.tokenizeAny(u8, text, " \t");
    const typed = words.next() orelse return error.UnknownCommand;
    const argument = words.next() orelse "";
    const command = blk: for (all) |info| {
        for (info.names) |name| if (std.ascii.eqlIgnoreCase(name, typed)) break :blk info.command;
    } else return error.UnknownCommand;
    if (words.next() != null or (argument.len > 0 and command != .tenants)) return error.TooManyArguments;
    return .{ .command = command, .argument = argument };
}

pub fn isUuid(text: []const u8) bool {
    if (text.len != 36) return false;
    for (text, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => if (c != '-') return false,
        else => if (!std.ascii.isHex(c)) return false,
    };
    return true;
}

const testing = std.testing;

test "names, short names and arguments" {
    try testing.expectEqual(.organizations, (try parse(" ORGS ")).command);
    const line = try parse("tenant abc");
    try testing.expectEqual(.tenants, line.command);
    try testing.expectEqualStrings("abc", line.argument);
    try testing.expectError(error.UnknownCommand, parse("nope"));
    try testing.expectError(error.UnknownCommand, parse(""));
    try testing.expectError(error.TooManyArguments, parse("logout now"));
    try testing.expectError(error.TooManyArguments, parse("tenant a b"));
}

test "no name is used twice" {
    for (all, 0..) |a, i| for (a.names) |name| {
        for (all[i + 1 ..]) |b| for (b.names) |other| try testing.expect(!std.mem.eql(u8, name, other));
    };
}

test "uuids" {
    try testing.expect(isUuid("00000000-0000-4000-8000-00000000000A"));
    try testing.expect(!isUuid("00000000-0000-4000-8000-00000000000"));
    try testing.expect(!isUuid("00000000x0000-4000-8000-000000000001"));
}
