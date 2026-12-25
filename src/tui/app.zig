//! The interface, modelled on k9s: a header with the current selection and
//! the keys, one resource table or detail view, and breadcrumbs. `:` switches
//! views, `/` filters, Enter goes deeper and Esc goes back.

const std = @import("std");
const zui = @import("zui");
const build_options = @import("build_options");
const api = @import("api.zig");
const commands = @import("commands.zig");
const http = @import("http.zig");
const render = @import("render.zig");
const session_mod = @import("session.zig");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const Login = @import("login.zig").Login;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Rect = zui.Rect;
const Style = zui.Style;
const Scope = session_mod.Scope;
const Session = session_mod.Session;
const Store = session_mod.Store;

const theme = struct {
    const accent: zui.Color = .rgbOf(177, 120, 214);
    const label: Style = Style.default.withFg(.yellow);
    const key: Style = Style.default.withFg(accent).withBold();
    const border: Style = Style.default.withFg(accent);
    const title: Style = Style.default.withFg(.cyan).withBold();
    const count: Style = Style.default.withFg(accent).withBold();
    const heading: Style = Style.default.withBold();
    const current: Style = Style.default.withFg(.green);
    const selected: Style = Style.default.withFg(.black).withBg(accent).withBold();
    const dim: Style = Style.default.withDim();
    const failed: Style = Style.default.withFg(.red);
};

const View = enum {
    organizations,
    tenants,
    projects,
    environments,
    whoami,
    status,
    describe,
    json,
    help,

    /// What choosing a row selects, for views that are tables.
    fn scope(self: View) ?Scope {
        return switch (self) {
            .organizations => .organization,
            .tenants => .tenant,
            .projects => .project,
            .environments => .environment,
            else => null,
        };
    }
};

/// One view on the stack. Lower ones keep their place for when the user
/// comes back.
const Page = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    view: View,
    /// Shown next to the view name, such as the parent resource.
    subject: []const u8 = "",
    query: ?api.Query = null,
    /// The newest query, while it runs.
    running: ?*api.Load = null,
    /// The answer on screen. Stays there while a refresh runs.
    shown: ?*api.Load = null,
    /// Choose this row once the table has loaded.
    choose: ?[]const u8 = null,

    selected: usize = 0,
    offset: usize = 0,
    filter: std.ArrayList(u8) = .empty,

    text: []const u8 = "",
    raw: bool = false,
    scroll: u16 = 0,

    fn create(gpa: Allocator, view: View, subject: []const u8) !*Page {
        const page = try gpa.create(Page);
        errdefer gpa.destroy(page);
        page.* = .{ .gpa = gpa, .arena = .init(gpa), .view = view };
        errdefer page.arena.deinit();
        page.subject = try page.arena.allocator().dupe(u8, subject);
        return page;
    }

    fn destroy(page: *Page) void {
        if (page.running) |load| load.destroy();
        if (page.shown) |load| load.destroy();
        page.filter.deinit(page.gpa);
        page.arena.deinit();
        page.gpa.destroy(page);
    }

    fn rows(page: *const Page) []const api.Row {
        const load = page.shown orelse return &.{};
        return switch (load.data) {
            .rows => |r| r,
            else => &.{},
        };
    }

    fn failure(page: *const Page) ?api.Failure {
        const load = page.shown orelse return null;
        return if (load.data == .failed) load.data.failed else null;
    }

    fn matches(page: *const Page, row: api.Row) bool {
        const filter = page.filter.items;
        for ([_][]const u8{ row.name, row.id, row.kind }) |text|
            if (std.ascii.indexOfIgnoreCase(text, filter) != null) return true;
        return false;
    }

    /// The rows passing the filter.
    fn visible(page: *const Page, arena: Allocator) ![]const api.Row {
        if (page.filter.items.len == 0) return page.rows();
        var list: std.ArrayList(api.Row) = .empty;
        for (page.rows()) |row| if (page.matches(row)) try list.append(arena, row);
        return list.items;
    }

    /// Prepares the text of a detail view that comes from the API.
    fn updateText(page: *Page) !void {
        const load = page.shown orelse return;
        if (load.data != .value) return;
        const arena = load.arena.allocator();
        page.text = if (page.raw) try render.json(arena, load.data.value) else try render.outline(arena, load.data.value);
    }
};

pub const App = struct {
    gpa: Allocator,
    io: Io,
    config: Config,
    /// The API to use when the session does not name one.
    default_api_origin: []const u8,
    store: Store,

    /// Holds `session` and `user`.
    session_arena: std.heap.ArenaAllocator,
    session: ?Session = null,
    user: []const u8 = "",
    /// Names of the selected resources, as far as they have been seen.
    names: std.EnumArray(Scope, ?Name) = .initFill(null),

    pages: std.ArrayList(*Page) = .empty,
    input: zui.TextInput,
    mode: enum { browse, command, filter } = .browse,
    login: ?*Login = null,
    logout: ?zui.Dialog = null,
    message: Message = .{},

    /// Reset on every frame.
    frame_arena: std.heap.ArenaAllocator,
    /// Rows of the body at the last frame, for paging.
    body_height: u16 = 10,
    /// Lines of the detail view that do not fit.
    max_scroll: u16 = 0,
    open_browser: bool = true,

    const Name = struct { id: []u8, name: []u8 };

    const Message = struct {
        buffer: [512]u8 = undefined,
        len: usize = 0,
        failed: bool = false,
        until: Io.Timestamp = .zero,
    };

    pub fn init(gpa: Allocator, io: Io, config: Config, store: Store) App {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .default_api_origin = config.api_origin,
            .store = store,
            .session_arena = .init(gpa),
            .input = .init(gpa),
            .frame_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *App) void {
        self.closeAll();
        self.pages.deinit(self.gpa);
        if (self.login) |login| login.destroy();
        for (&self.names.values) |*name| self.forgetName(name);
        self.input.deinit();
        self.session_arena.deinit();
        self.frame_arena.deinit();
    }

    /// Reads the saved session and opens the first view.
    pub fn start(self: *App) void {
        self.begin() catch |err| self.report(err);
    }

    fn begin(self: *App) !void {
        try self.reloadSession();
        if (self.session != null) try self.openRoot(.organizations);
    }

    // Events

    pub fn update(self: *App, event: zui.Event) zui.Cmd {
        self.collect() catch |err| self.report(err);
        switch (event) {
            .key => |key| return self.handleKey(key) catch |err| {
                self.report(err);
                return .none;
            },
            .resize, .tick => return .none,
        }
    }

    fn handleKey(self: *App, key: zui.Key) !zui.Cmd {
        if (key.matches('c', .{ .ctrl = true })) return .quit;
        if (self.login != null) {
            if (key.is(.escape)) {
                self.login.?.destroy();
                self.login = null;
                self.say("Sign-in canceled.", .{});
            }
            return .none;
        }
        if (self.logout) |*dialog| {
            switch (key.code) {
                .left, .right, .tab => dialog.selectNext(),
                .escape => self.logout = null,
                .enter => {
                    const confirmed = dialog.selected == 1;
                    self.logout = null;
                    if (confirmed) try self.signOut();
                },
                else => {},
            }
            return .none;
        }
        if (self.mode != .browse) return self.handlePromptKey(key);

        if (key.code == .char and key.mods == zui.Key.Mods{}) switch (key.code.char) {
            ':' => {
                self.input.clear();
                self.mode = .command;
                return .none;
            },
            '?' => {
                try self.openHelp();
                return .none;
            },
            else => {},
        };
        const page = self.top() orelse {
            if (key.is(.enter)) try self.startLogin();
            return .none;
        };
        if (key.is(.escape) or key.matches('q', .{})) {
            if (page.filter.items.len > 0) page.filter.clearRetainingCapacity() else if (self.pages.items.len > 1) self.closeTop() else self.say("Type :q or press ctrl-c to quit.", .{});
            return .none;
        }
        if (key.matches('r', .{ .ctrl = true })) {
            if (page.view == .status) try self.showStatus(page) else try self.refresh(page);
            return .none;
        }
        if (page.view.scope() != null) try self.handleTableKey(page, key) else try self.handleTextKey(page, key);
        return .none;
    }

    fn handlePromptKey(self: *App, key: zui.Key) !zui.Cmd {
        const page = self.top();
        switch (key.code) {
            .escape => {
                if (self.mode == .filter) if (page) |p| p.filter.clearRetainingCapacity();
                self.mode = .browse;
            },
            .enter => {
                const mode = self.mode;
                self.mode = .browse;
                if (mode == .command and std.mem.trim(u8, self.input.text(), " \t").len > 0) {
                    // An unfinished name runs as its suggestion.
                    const typed = self.input.text();
                    const line = commands.parse(typed) catch |err| retry: {
                        const whole = zui.Prompt.complete(typed, &commands.names) orelse break :retry err;
                        break :retry commands.parse(whole);
                    };
                    return self.run(line catch |err| {
                        self.fail("{s}: {s}. Type ? for help.", .{ typed, switch (err) {
                            error.UnknownCommand => "unknown command",
                            error.TooManyArguments => "too many arguments",
                        } });
                        return .none;
                    });
                }
            },
            .tab => if (self.mode == .command) {
                if (zui.Prompt.complete(self.input.text(), &commands.names)) |whole| try self.input.setText(whole);
            },
            else => {
                // Backspace on an empty line leaves, as in vim.
                if (key.is(.backspace) and self.input.text().len == 0) {
                    self.mode = .browse;
                    return .none;
                }
                _ = try self.input.handleKey(key);
                if (self.mode == .filter) if (page) |p| {
                    p.filter.clearRetainingCapacity();
                    try p.filter.appendSlice(self.gpa, self.input.text());
                    p.selected = 0;
                };
            },
        }
        return .none;
    }

    fn handleTableKey(self: *App, page: *Page, key: zui.Key) !void {
        _ = self.frame_arena.reset(.retain_capacity);
        const rows = try page.visible(self.frame_arena.allocator());
        const last = rows.len -| 1;
        page.selected = @min(page.selected, last);
        if (movement(key)) |move| {
            page.selected = switch (move) {
                .up => page.selected -| 1,
                .down => @min(page.selected + 1, last),
                .page_up => page.selected -| self.body_height,
                .page_down => @min(page.selected + self.body_height, last),
                .first => 0,
                .last => last,
            };
            return;
        }
        if (key.matches('/', .{})) {
            try self.input.setText(page.filter.items);
            self.mode = .filter;
            return;
        }
        if (rows.len == 0) return;
        const row = rows[page.selected];
        if (key.is(.enter)) return self.choose(page, row, true);
        if (key.matches('u', .{})) return self.choose(page, row, false);
        if (key.matches('d', .{})) return self.openDetail(.describe, row);
        if (key.matches('y', .{})) return self.openDetail(.json, row);
    }

    fn handleTextKey(self: *App, page: *Page, key: zui.Key) !void {
        if (movement(key)) |move| {
            page.scroll = switch (move) {
                .up => page.scroll -| 1,
                .down => page.scroll +| 1,
                .page_up => page.scroll -| self.body_height,
                .page_down => page.scroll +| self.body_height,
                .first => 0,
                .last => self.max_scroll,
            };
            page.scroll = @min(page.scroll, self.max_scroll);
        } else if (page.view == .whoami and key.matches('y', .{})) {
            page.raw = !page.raw;
            page.scroll = 0;
            try page.updateText();
        }
    }

    const Move = enum { up, down, page_up, page_down, first, last };

    fn movement(key: zui.Key) ?Move {
        return switch (key.code) {
            .up => .up,
            .down => .down,
            .page_up => .page_up,
            .page_down => .page_down,
            .home => .first,
            .end => .last,
            .char => |c| if (key.mods == zui.Key.Mods{ .ctrl = true }) switch (c) {
                'b' => .page_up,
                'f' => .page_down,
                else => null,
            } else switch (c) {
                'k' => .up,
                'j' => .down,
                'g' => .first,
                'G' => .last,
                else => null,
            },
            else => null,
        };
    }

    fn run(self: *App, line: commands.Line) !zui.Cmd {
        switch (line.command) {
            .quit => return .quit,
            .help => try self.openHelp(),
            .login => try self.startLogin(),
            .logout => if (self.session == null) self.say("You are not signed in.", .{}) else {
                self.logout = .{
                    .title = " Sign out ",
                    .message = "Delete the saved session from this computer?",
                    .buttons = &.{ "Cancel", "Sign out" },
                    .style = theme.border,
                    .message_style = .{},
                    .selected_button_style = theme.selected,
                };
            },
            else => {
                if (self.session == null) {
                    self.fail("You are not signed in. Run :login first.", .{});
                    return .none;
                }
                try self.open(line);
            },
        }
        return .none;
    }

    fn open(self: *App, line: commands.Line) !void {
        // Another terminal may have changed the selection.
        try self.reloadSession();
        const session = self.session orelse return error.SignedOut;
        switch (line.command) {
            .organizations => try self.openRoot(.organizations),
            .whoami => try self.openRoot(.whoami),
            .status => {
                const page = try self.push(.status, "");
                try self.showStatus(page);
            },
            .tenants => {
                if (std.ascii.eqlIgnoreCase(line.argument, "clear")) {
                    try self.select(.tenant, null, "");
                    self.say("No tenant is selected now.", .{});
                } else if (std.ascii.eqlIgnoreCase(line.argument, "all")) {
                    const page = try self.pushRoot(.tenants, "all");
                    try self.load(page, .{ .tenants = .{ .organization = null } });
                } else if (line.argument.len == 0) {
                    try self.openRoot(.tenants);
                } else if (commands.isUuid(line.argument)) {
                    try self.openRoot(.tenants);
                    const page = self.top().?;
                    page.choose = try page.arena.allocator().dupe(u8, line.argument);
                } else self.fail("\"{s}\" is not a tenant id.", .{line.argument});
            },
            .projects => if (session.get(.tenant) == null) {
                try self.openRoot(.tenants);
                self.say("Choose a tenant first.", .{});
            } else try self.openRoot(.projects),
            .environments => if (session.get(.tenant) == null) {
                try self.openRoot(.tenants);
                self.say("Choose a tenant first.", .{});
            } else if (session.get(.project) == null) {
                try self.openRoot(.projects);
                self.say("Choose a project first.", .{});
            } else try self.openRoot(.environments),
            .login, .logout, .help, .quit => unreachable,
        }
    }

    // Pages

    fn top(self: *App) ?*Page {
        return if (self.pages.items.len == 0) null else self.pages.items[self.pages.items.len - 1];
    }

    fn push(self: *App, what: View, subject: []const u8) !*Page {
        // Asking again for the open view replaces it.
        if (self.top()) |page| if (page.view == what) self.closeTop();
        try self.pages.ensureUnusedCapacity(self.gpa, 1);
        const page = try Page.create(self.gpa, what, subject);
        self.pages.appendAssumeCapacity(page);
        return page;
    }

    fn pushRoot(self: *App, what: View, subject: []const u8) !*Page {
        self.closeAll();
        return self.push(what, subject);
    }

    fn closeTop(self: *App) void {
        if (self.pages.pop()) |page| page.destroy();
    }

    fn closeAll(self: *App) void {
        while (self.pages.items.len > 0) self.closeTop();
    }

    fn openRoot(self: *App, what: View) !void {
        self.closeAll();
        try self.openTable(what);
    }

    /// Opens a view of the API for the current selection.
    fn openTable(self: *App, what: View) !void {
        const session = self.session orelse return error.SignedOut;
        const parent: ?Scope = switch (what) {
            .tenants => .organization,
            .projects => .tenant,
            .environments => .project,
            else => null,
        };
        const subject = if (parent) |scope| self.nameOf(scope) orelse "all" else "";
        const query: api.Query = switch (what) {
            .organizations => .organizations,
            .whoami => .identity,
            .tenants => .{ .tenants = .{ .organization = session.get(.organization) } },
            .projects => .{ .projects = .{ .tenant = session.get(.tenant).? } },
            .environments => .{ .environments = .{ .tenant = session.get(.tenant).?, .project = session.get(.project).? } },
            else => unreachable,
        };
        try self.load(try self.push(what, subject), query);
    }

    fn openDetail(self: *App, what: View, row: api.Row) !void {
        const page = try self.push(what, row.label());
        const arena = page.arena.allocator();
        page.text = if (what == .json) try render.json(arena, row.value) else try render.outline(arena, row.value);
    }

    fn openHelp(self: *App) !void {
        const page = try self.push(.help, "");
        var out: Io.Writer.Allocating = .init(page.arena.allocator());
        const w = &out.writer;
        writeHelp(w) catch return error.OutOfMemory;
        page.text = out.written();
    }

    fn showStatus(self: *App, page: *Page) !void {
        try self.reloadSession();
        const session = self.session orelse return error.SignedOut;
        const arena = page.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        try text.print(arena,
            \\Session file:   {s}
            \\Access token:   {d} characters
            \\Refresh token:  {d} characters
            \\Organization:   {s}
            \\Tenant:         {s}
            \\Project:        {s}
            \\Environment:    {s}
            \\
            \\Access token claims (the signature is not checked here):
            \\
            \\
        , .{
            try std.fs.path.join(arena, &.{ self.store.path, "credentials.json" }),
            session.access_token.len,
            session.refresh_token.len,
            session.get(.organization) orelse "-",
            session.get(.tenant) orelse "-",
            session.get(.project) orelse "-",
            session.get(.environment) orelse "-",
        });
        const now = Io.Clock.real.now(self.io).toSeconds();
        try text.appendSlice(arena, render.claimsOutline(arena, session.access_token, now) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => "The token is not a JWT.",
        });
        page.text = text.items;
    }

    fn load(self: *App, page: *Page, query: api.Query) !void {
        page.query = try query.dupe(page.arena.allocator());
        try self.refresh(page);
    }

    fn refresh(self: *App, page: *Page) !void {
        const query = page.query orelse return;
        const session = self.session orelse return error.SignedOut;
        const next = try api.Load.start(self.gpa, self.io, self.config, session.access_token, query);
        if (page.running) |old| old.destroy();
        page.running = next;
    }

    /// Takes in whatever has finished in the background.
    fn collect(self: *App) !void {
        if (self.login) |login| if (login.isDone()) {
            defer {
                login.destroy();
                self.login = null;
            }
            switch (login.outcome) {
                .failed => |message| self.fail("{s}", .{message}),
                .tokens => |tokens| try self.signedIn(tokens.access, tokens.refresh),
            }
            return;
        };
        for (self.pages.items) |page| {
            const done = page.running orelse continue;
            if (!done.isDone()) continue;
            page.running = null;
            // Handling an answer can close pages, so look again next time.
            return self.receive(page, done);
        }
    }

    fn receive(self: *App, page: *Page, done: *api.Load) !void {
        // A failed refresh does not take away what is already there.
        if (done.data == .failed and page.shown != null and page.failure() == null) {
            defer done.destroy();
            self.fail("Refresh failed. {s}", .{done.data.failed.message});
            return;
        }
        const kept: ?[]const u8 = if (page.selected < page.rows().len and page.filter.items.len == 0)
            try page.arena.allocator().dupe(u8, page.rows()[page.selected].id)
        else
            null;
        const first = page.shown == null;
        if (page.shown) |old| old.destroy();
        page.shown = done;

        switch (done.data) {
            .failed => {},
            .value => try page.updateText(),
            .rows => |rows| {
                const scope = page.view.scope().?;
                const current = self.session.?.get(scope);
                const target = if (first) current else kept;
                for (rows, 0..) |row, i| {
                    if (current) |id| if (std.mem.eql(u8, row.id, id)) try self.rememberName(scope, row);
                    if (target) |id| if (std.mem.eql(u8, row.id, id)) {
                        page.selected = i;
                    };
                }
                if (page.choose) |id| {
                    page.choose = null;
                    for (rows) |row| {
                        if (std.ascii.eqlIgnoreCase(row.id, id)) return self.choose(page, row, true);
                    }
                    self.fail("Tenant {s} is not in this list.", .{id});
                } else if (page.view == .organizations and rows.len == 0 and first and self.pages.items.len == 1) {
                    // Accounts without organizations start at their tenants.
                    // The saved selection stays, in case the answer is wrong.
                    const all = try self.pushRoot(.tenants, "all");
                    try self.load(all, .{ .tenants = .{ .organization = null } });
                    self.say("You have no organizations. These are all your tenants.", .{});
                }
            },
        }
    }

    // Selection

    /// Makes a row the current one and, with `deeper`, opens what it holds.
    fn choose(self: *App, page: *Page, row: api.Row, deeper: bool) !void {
        const scope = page.view.scope().?;
        if (scope == .tenant) try self.followOrganization(row);
        // `row` belongs to the page, which stays open below the next one.
        try self.select(scope, row.id, row.name);
        if (deeper) switch (scope) {
            .organization => return self.openTable(.tenants),
            .tenant => return self.openTable(.projects),
            .project => return self.openTable(.environments),
            .environment => {},
        };
        self.say("Using {s} {s}.", .{ @tagName(scope), row.label() });
    }

    /// A tenant picked from the full list can belong to an organization other
    /// than the current one.
    fn followOrganization(self: *App, row: api.Row) !void {
        const current = (self.session orelse return error.SignedOut).get(.organization) orelse return;
        for (row.organizations) |id| if (std.mem.eql(u8, id, current)) return;
        try self.select(.organization, if (row.organizations.len > 0) row.organizations[0] else null, "");
    }

    /// Saves a selection, starting from the file as it is now.
    fn select(self: *App, scope: Scope, id: ?[]const u8, name: []const u8) !void {
        try self.reloadSession();
        if (self.session == null) return error.SignedOut;
        self.session.?.select(scope, if (id) |text| try self.session_arena.allocator().dupe(u8, text) else null);
        try self.store.save(self.gpa, self.session.?);
        if (id) |text| if (name.len > 0) try self.rememberName(scope, .{ .id = text, .name = name, .value = .null });
    }

    fn rememberName(self: *App, scope: Scope, row: api.Row) !void {
        const id = try self.gpa.dupe(u8, row.id);
        errdefer self.gpa.free(id);
        const name = try self.gpa.dupe(u8, row.label());
        self.forgetName(self.names.getPtr(scope));
        self.names.set(scope, .{ .id = id, .name = name });
    }

    fn forgetName(self: *App, name: *?Name) void {
        if (name.*) |n| {
            self.gpa.free(n.id);
            self.gpa.free(n.name);
        }
        name.* = null;
    }

    /// The name of the current selection, or its id when the name is unknown.
    fn nameOf(self: *App, scope: Scope) ?[]const u8 {
        const id = (self.session orelse return null).get(scope) orelse return null;
        if (self.names.get(scope)) |known| if (std.mem.eql(u8, known.id, id)) return known.name;
        return id;
    }

    // Session

    fn reloadSession(self: *App) !void {
        self.session = null;
        self.user = "";
        self.config.api_origin = self.default_api_origin;
        _ = self.session_arena.reset(.free_all);
        const arena = self.session_arena.allocator();
        const session = try self.store.load(arena) orelse return;
        if (session.api_origin) |origin| self.config.api_origin = try config_mod.origin(origin);
        self.session = session;
        self.user = render.user(arena, session.access_token) orelse "";
    }

    fn startLogin(self: *App) !void {
        self.login = try .start(self.gpa, self.io, self.config, .{ .open_browser = self.open_browser });
    }

    fn signedIn(self: *App, access: []const u8, refresh_token: []const u8) !void {
        // A damaged file must not stop the user from replacing it.
        self.reloadSession() catch |err| if (err == error.OutOfMemory) return err;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const user = render.user(arena_state.allocator(), access) orelse "";

        var next: Session = .{
            .access_token = access,
            .refresh_token = refresh_token,
            .api_origin = self.default_api_origin,
        };
        // Someone else's selection would point at things they cannot see.
        if (self.session) |old| if (user.len > 0 and std.mem.eql(u8, user, self.user)) {
            next.current_organization_id = old.get(.organization);
            next.current_tenant_id = old.get(.tenant);
        };
        try self.store.save(self.gpa, next);
        try self.reloadSession();
        try self.openRoot(.organizations);
        self.say("Signed in.", .{});
    }

    fn signOut(self: *App) !void {
        try self.store.clear();
        self.closeAll();
        try self.reloadSession();
        for (&self.names.values) |*name| self.forgetName(name);
        self.say("Signed out.", .{});
    }

    // Messages

    fn say(self: *App, comptime format: []const u8, args: anytype) void {
        self.setMessage(false, 5, format, args);
    }

    fn fail(self: *App, comptime format: []const u8, args: anytype) void {
        self.setMessage(true, 12, format, args);
    }

    fn setMessage(self: *App, failed: bool, seconds: i64, comptime format: []const u8, args: anytype) void {
        var w: Io.Writer = .fixed(&self.message.buffer);
        // Too long a message is cut off, which is still worth showing.
        w.print(format, args) catch {};
        self.message.len = w.end;
        self.message.failed = failed;
        self.message.until = Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(seconds));
    }

    fn report(self: *App, err: anyerror) void {
        self.fail("{s}", .{switch (err) {
            error.InsecureOrigin => "The saved session names an API that is not https. Run :login again.",
            error.SignedOut => "You are not signed in. Run :login first.",
            error.InvalidCredentials => "The saved session is damaged. Run :login to replace it.",
            else => http.describe(err),
        }});
    }

    // Drawing

    pub fn view(self: *App, frame: *zui.Frame) void {
        self.collect() catch |err| self.report(err);
        _ = self.frame_arena.reset(.retain_capacity);
        self.draw(frame) catch {};
    }

    const header_height = 7;

    fn draw(self: *App, frame: *zui.Frame) !void {
        const buf = frame.buffer;
        var area = frame.area;
        if (area.height < 3 or area.width < 10) return;

        if (area.height >= header_height + 11) {
            try self.drawHeader(.init(area.x, area.y, area.width, header_height), buf);
            area.y += header_height;
            area.height -= header_height;
        }
        if (self.mode != .browse and area.height >= 6) {
            self.drawPrompt(.init(area.x, area.y, area.width, 3), frame);
            area.y += 3;
            area.height -= 3;
        }
        const body: Rect = .init(area.x, area.y, area.width, area.height - 2);
        try self.drawBody(body, buf);
        try self.drawCrumbs(.init(area.x, body.bottom(), area.width, 1), buf);
        self.drawMessage(.init(area.x, body.bottom() + 1, area.width, 1), buf);

        if (self.login) |login| try self.drawLogin(login, frame.area, buf);
        if (self.logout) |dialog| dialog.render(zui.centered(frame.area, 52, 7), buf);
    }

    fn drawHeader(self: *App, area: Rect, buf: *zui.Buffer) !void {
        const none = "-";
        const info: zui.KeyValues = .{
            .entries = &.{
                .{ .label = "API", .value = self.config.api_origin },
                .{ .label = "User", .value = if (self.user.len > 0) self.user else none },
                .{ .label = "Organization", .value = self.nameOf(.organization) orelse none },
                .{ .label = "Tenant", .value = self.nameOf(.tenant) orelse none },
                .{ .label = "Project", .value = self.nameOf(.project) orelse none },
                .{ .label = "Environment", .value = self.nameOf(.environment) orelse none },
                .{ .label = "Version", .value = build_options.version ++ " (" ++ build_options.git_sha ++ ")" },
            },
            .label_style = theme.label,
        };
        const info_width = @min(info.width(), 52, area.width -| 1);
        info.render(.init(area.x + 1, area.y, info_width, area.height), buf);

        const x = area.x + 1 + info_width + 3;
        if (x >= area.right()) return;
        const menu: zui.KeyMenu = .{ .hints = self.hints(), .key_style = theme.key };
        const rest: Rect = .init(x, area.y, area.right() - x, area.height);
        menu.render(rest, buf);

        const logo: zui.Paragraph = .{ .content = @embedFile("logo.txt"), .style = theme.border };
        const logo_width = 60;
        if (rest.width >= menu.width(area.height) + 3 + logo_width)
            logo.render(.init(area.right() - logo_width - 1, area.y, logo_width, 6), buf);
    }

    fn hints(self: *App) []const zui.Hint {
        const page = self.top() orelse return &.{
            .{ .key = "enter", .description = "Sign in" },
            .{ .key = ":", .description = "Command" },
            .{ .key = "?", .description = "Help" },
            .{ .key = "ctrl-c", .description = "Quit" },
        };
        return switch (page.view) {
            .organizations, .tenants, .projects => &.{
                .{ .key = "enter", .description = "Open" },
                .{ .key = "u", .description = "Use" },
                .{ .key = "d", .description = "Describe" },
                .{ .key = "y", .description = "JSON" },
                .{ .key = "/", .description = "Filter" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "ctrl-r", .description = "Refresh" },
                .{ .key = "?", .description = "Help" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .environments => &.{
                .{ .key = "enter", .description = "Use" },
                .{ .key = "d", .description = "Describe" },
                .{ .key = "y", .description = "JSON" },
                .{ .key = "/", .description = "Filter" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "ctrl-r", .description = "Refresh" },
                .{ .key = "?", .description = "Help" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .whoami => &.{
                .{ .key = "y", .description = "Toggle JSON" },
                .{ .key = "j/k", .description = "Scroll" },
                .{ .key = "ctrl-r", .description = "Refresh" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "?", .description = "Help" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            else => &.{
                .{ .key = "j/k", .description = "Scroll" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
        };
    }

    fn drawPrompt(self: *App, area: Rect, frame: *zui.Frame) void {
        const prompt: zui.Prompt = .{
            .input = &self.input,
            .icon = if (self.mode == .command) ":" else "/",
            .suggestion = if (self.mode == .command) zui.Prompt.complete(self.input.text(), &commands.names) else null,
            .style = theme.title,
            .icon_style = theme.key,
        };
        self.input.scrollToCursor(prompt.inputArea(area).width);
        prompt.render(area, frame.buffer);
        frame.setCursor(prompt.cursorPosition(area));
    }

    fn drawBody(self: *App, area: Rect, buf: *zui.Buffer) !void {
        const arena = self.frame_arena.allocator();
        const page = self.top() orelse {
            const block: zui.Block = .{ .style = theme.border };
            block.render(area, buf);
            const inner = block.innerArea(area);
            const text: zui.Paragraph = .{
                .content = "You are not signed in.\n\nPress enter to sign in with your browser.",
                .alignment = .center,
            };
            text.render(zui.centered(inner, inner.width, 3), buf);
            return;
        };

        const rows = try page.visible(arena);
        const is_table = page.view.scope() != null;
        var title: std.ArrayList(zui.Span) = .empty;
        try title.append(arena, .{ .text = try std.fmt.allocPrint(arena, " {s}", .{@tagName(page.view)}), .style = theme.title });
        if (page.subject.len > 0) try title.append(arena, .{ .text = try std.fmt.allocPrint(arena, "({s})", .{page.subject}), .style = theme.count });
        if (is_table and page.shown != null and page.failure() == null)
            try title.append(arena, .{ .text = try std.fmt.allocPrint(arena, "[{d}]", .{rows.len}), .style = theme.title });
        if (page.filter.items.len > 0) try title.append(arena, .{ .text = try std.fmt.allocPrint(arena, " </{s}>", .{page.filter.items}), .style = theme.current });
        if (page.running != null) try title.append(arena, .{ .text = " loading", .style = theme.dim });
        try title.append(arena, .{ .text = " " });
        const block: zui.Block = .{ .title_spans = title.items, .title_alignment = .center, .style = theme.border };
        block.render(area, buf);
        const inner = block.innerArea(area).inner(.{ .horizontal = 1 });
        if (inner.isEmpty()) return;

        if (page.failure()) |failure| {
            const message = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ failure.message, if (failure.unauthorized)
                "Your sign-in is no longer accepted. Run :login to sign in again."
            else
                "Press ctrl-r to try again." });
            (zui.Paragraph{ .content = message, .style = theme.failed, .wrap = true }).render(inner, buf);
        } else if (!is_table) {
            const text: zui.Paragraph = .{ .content = page.text, .wrap = true };
            self.body_height = inner.height;
            self.max_scroll = text.lineCount(inner.width) -| inner.height;
            page.scroll = @min(page.scroll, self.max_scroll);
            (zui.Paragraph{ .content = page.text, .wrap = true, .scroll = page.scroll }).render(inner, buf);
        } else if (page.shown != null and rows.len == 0) {
            (zui.Paragraph{
                .content = if (page.filter.items.len > 0) "Nothing matches the filter." else "Nothing here.",
                .style = theme.dim,
            }).render(inner, buf);
        } else if (page.shown != null) {
            try self.drawTable(page, rows, inner, buf);
        }
    }

    fn drawTable(self: *App, page: *Page, rows: []const api.Row, area: Rect, buf: *zui.Buffer) !void {
        const arena = self.frame_arena.allocator();
        const scope = page.view.scope().?;
        const current = if (self.session) |s| s.get(scope) else null;

        var id_width: u16 = 2;
        const cells = try arena.alloc([]const []const u8, rows.len);
        const styles = try arena.alloc(Style, rows.len);
        for (rows, cells, styles) |row, *line, *style| {
            id_width = @max(id_width, zui.text.width(row.id));
            const is_current = if (current) |id| std.mem.eql(u8, id, row.id) else false;
            style.* = if (is_current) theme.current else .{};
            const name = if (is_current) try std.fmt.allocPrint(arena, "{s} (*)", .{row.label()}) else row.label();
            line.* = try arena.dupe([]const u8, switch (scope) {
                .project => &.{ name, row.id, row.kind },
                .tenant => &.{ name, row.id, try std.mem.join(arena, ",", row.organizations) },
                else => &.{ name, row.id },
            });
        }
        id_width = @min(id_width, 40);
        var table: zui.Table = .{
            .header = switch (scope) {
                .project => &.{ "NAME", "ID", "TYPE" },
                .tenant => &.{ "NAME", "ID", "ORGANIZATIONS" },
                else => &.{ "NAME", "ID" },
            },
            .widths = switch (scope) {
                .project => &.{ .fill, .{ .length = id_width }, .{ .length = 16 } },
                .tenant => &.{ .fill, .{ .length = id_width }, .fill },
                else => &.{ .fill, .{ .length = id_width } },
            },
            .rows = cells,
            .row_styles = styles,
            .selected = @min(page.selected, rows.len - 1),
            .offset = page.offset,
            .header_style = theme.heading,
            .selected_style = theme.selected,
            .column_spacing = 2,
        };
        // After filtering, the old offset can leave blank lines at the end.
        self.body_height = area.height -| 1;
        table.offset = @min(table.offset, rows.len -| self.body_height);
        table.scrollToSelected(area.height);
        page.offset = table.offset;
        table.render(area, buf);
    }

    fn drawCrumbs(self: *App, area: Rect, buf: *zui.Buffer) !void {
        const items = try self.frame_arena.allocator().alloc([]const u8, self.pages.items.len);
        for (self.pages.items, items) |page, *item| item.* = @tagName(page.view);
        (zui.Breadcrumbs{ .items = items, .active_style = theme.selected }).render(area, buf);
    }

    fn drawMessage(self: *App, area: Rect, buf: *zui.Buffer) void {
        if (Io.Timestamp.now(self.io, .awake).nanoseconds >= self.message.until.nanoseconds) return;
        const text = self.message.buffer[0..self.message.len];
        _ = buf.setString(area.x + 1, area.y, text, area.width - 1, if (self.message.failed) theme.failed else theme.current);
    }

    fn drawLogin(self: *App, login: *Login, screen: Rect, buf: *zui.Buffer) !void {
        const text = try std.fmt.allocPrint(self.frame_arena.allocator(),
            \\Finish signing in with your browser.
            \\
            \\If it did not open, visit this address on this computer:
            \\
            \\{s}
            \\
            \\Press esc to cancel.
        , .{login.url});
        const paragraph: zui.Paragraph = .{ .content = text, .wrap = true };
        const width = @min(screen.width -| 4, 84);
        const area = zui.centered(screen, width, paragraph.lineCount(width -| 4) + 2);
        (zui.Clear{}).render(area, buf);
        const block: zui.Block = .{ .title = " Sign in ", .title_alignment = .center, .title_style = theme.title, .style = theme.border };
        block.render(area, buf);
        paragraph.render(block.innerArea(area).inner(.{ .horizontal = 1 }), buf);
    }
};

fn writeHelp(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("COMMANDS\n\n");
    for (commands.all) |info| {
        try w.print("  :{s}", .{info.names[0]});
        try w.splatByteAll(' ', 16 -| info.names[0].len);
        try w.writeAll(info.description);
        if (info.names.len > 1) {
            try w.writeAll(" (");
            for (info.names[1..], 0..) |name, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", name });
            try w.writeAll(")");
        }
        try w.writeByte('\n');
    }
    try w.writeAll(
        \\
        \\KEYS
        \\
        \\  enter            Select the row and open what it holds
        \\  u                Select the row and stay here
        \\  d                Describe the row
        \\  y                Show the row as JSON
        \\  /                Filter the table
        \\  :                Type a command, tab completes it
        \\  esc, q           Clear the filter, or go back
        \\  j, k, arrows     Move
        \\  g, G             First, last
        \\  ctrl-f, ctrl-b   Page down, page up
        \\  ctrl-r           Refresh
        \\  ctrl-c           Quit
        \\
        \\(*) marks what is selected now. The selection is saved with your session.
    );
}

const testing = std.testing;
const Harness = zui.testing.Harness(App);

const routes = [_]http.TestServer.Route{
    .{ .prefix = "GET /v1/organizations ", .body = "{\"organizations\":[{\"id\":\"o1\",\"name\":\"Acme\"},{\"id\":\"o2\",\"name\":\"Beta\"}]}" },
    .{ .prefix = "GET /v1/tenants?organization_id=o1&", .body = "{\"tenants\":[" ++
        "{\"id\":\"00000000-0000-4000-8000-000000000001\",\"name\":\"Prod\",\"organizationIds\":[\"o1\"]}," ++
        "{\"id\":\"t2\",\"name\":\"Staging\",\"organizationIds\":[\"o1\"]},{\"id\":\"t9\",\"name\":\"Foreign\",\"organizationIds\":[\"o2\"]}]}" },
    .{ .prefix = "GET /v1/tenants ", .body = "[{\"id\":\"t9\",\"name\":\"Foreign\",\"organizationIds\":[\"o2\"]}]" },
    .{ .prefix = "GET /v1/tenants/t2/projects ", .body = "{\"projects\":[{\"id\":\"p1\",\"name\":\"Shop\",\"type\":\"web\"}]}" },
    .{ .prefix = "GET /v1/tenants/t2/applications/p1/environments ", .body = "{\"environments\":[{\"id\":\"e2\",\"name\":\"live\",\"region\":\"eu\"},{\"id\":\"e1\",\"name\":\"dev\"}]}" },
    .{ .prefix = "GET /v1/tenants/t9/projects ", .status = "403 Forbidden", .body = "{\"error\":\"Failed\",\"detail\":\"no access\"}" },
    .{ .prefix = "GET /v1/userinfo ", .body = "{\"user\":{\"displayName\":\"Jane\"}}" },
};

const Fixture = struct {
    server: http.TestServer,
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    app: App,
    h: Harness,

    fn init(f: *Fixture, served: []const http.TestServer.Route, session: ?Session) !void {
        try f.server.start(served);
        errdefer f.server.stop();
        f.tmp = testing.tmpDir(.{});
        f.arena = .init(testing.allocator);
        const store: Store = .{
            .io = testing.io,
            .path = try std.fs.path.join(f.arena.allocator(), &.{ ".zig-cache", "tmp", &f.tmp.sub_path, "cfg" }),
        };
        if (session) |s| try store.save(testing.allocator, s);
        f.app = .init(testing.allocator, testing.io, .{ .api_origin = f.server.origin, .identity_origin = f.server.origin }, store);
        f.app.open_browser = false;
        f.h = try .init(testing.allocator, &f.app, 160, 30);
        f.app.start();
        try f.settle();
    }

    fn deinit(f: *Fixture) void {
        f.h.deinit();
        f.app.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
        f.server.stop();
    }

    /// Waits for the queries that are running.
    fn settle(f: *Fixture) !void {
        for (0..1000) |_| {
            _ = f.h.tick();
            const busy = for (f.app.pages.items) |page| {
                if (page.running != null) break true;
            } else false;
            if (!busy) return;
            try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NeverSettled;
    }

    fn send(f: *Fixture, keys: []const u8) !void {
        try f.h.send(keys);
        try f.settle();
    }

    fn saved(f: *Fixture) !Session {
        return (try f.app.store.load(f.arena.allocator())).?;
    }
};

const signed_in: Session = .{ .access_token = "tok", .refresh_token = "ref" };

test "going from organization to environment saves each choice" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    try f.h.expectVisible("organizations[2]");
    try f.send("\r");
    try f.h.expectVisible("tenants(Acme)[2]");
    try f.h.expectNotVisible("Foreign");
    try f.send("j\r");
    try f.h.expectVisible("projects(Staging)[1]");
    try f.send("\r");
    try f.h.expectVisible("environments(Shop)[2]");
    try f.send("j\r");
    try f.h.expectVisible("live (*)");
    try f.h.expectVisible("<organizations>   <tenants>   <projects>   <environments>");

    const s = try f.saved();
    try testing.expectEqualStrings("o1", s.get(.organization).?);
    try testing.expectEqualStrings("t2", s.get(.tenant).?);
    try testing.expectEqualStrings("p1", s.get(.project).?);
    try testing.expectEqualStrings("e2", s.get(.environment).?);

    // Going back keeps the place in the table above.
    try f.send("\x1b");
    try f.send("\x1b");
    try f.h.expectVisible("tenants(Acme)[2]");
    try testing.expectEqual(1, f.app.top().?.selected);
}

test "describe and JSON show the row under the cursor" {
    var f: Fixture = undefined;
    var session = signed_in;
    session.current_tenant_id = "t2";
    session.current_application_id = "p1";
    try f.init(&routes, session);
    defer f.deinit();
    try f.send(":env\r");
    // Sorted by name, unlike the answer.
    try f.send("jd");
    try f.h.expectVisible("describe(live)");
    try f.h.expectVisible("region:  eu");
    try f.send("\x1b");
    try f.send("y");
    try f.h.expectVisible("\"region\": \"eu\"");
}

test "filtering narrows the table and esc undoes it" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    try f.send("/BET\r");
    try f.h.expectVisible("organizations[1] </BET>");
    try f.h.expectNotVisible("Acme");
    try f.send("u");
    try testing.expectEqualStrings("o2", (try f.saved()).get(.organization).?);
    try f.send("\x1b");
    try f.h.expectVisible("organizations[2]");
    try f.send("/zzz\r\r");
    try f.h.expectVisible("Nothing matches the filter.");
}

test "commands complete, and need what they depend on" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    try f.send(":who\r");
    try f.h.expectVisible("displayName:  Jane");
    try f.send("y");
    try f.h.expectVisible("\"displayName\": \"Jane\"");
    try f.send(":projects\r");
    try f.h.expectVisible("Choose a tenant first.");
    try f.send(":nope\r");
    try f.h.expectVisible("nope: unknown command");
    try f.send(":status\r");
    try f.h.expectVisible("Access token:   3 characters");
    try f.h.expectVisible("The token is not a JWT.");
    try f.h.send(":q\r");
    try f.h.expectQuit();
}

test "a tenant id is only accepted when it is in the list" {
    var f: Fixture = undefined;
    var session = signed_in;
    session.current_organization_id = "o1";
    try f.init(&routes, session);
    defer f.deinit();
    try f.send(":tenant 00000000-0000-4000-8000-000000000002\r");
    try f.h.expectVisible("is not in this list");
    try testing.expectEqual(null, (try f.saved()).get(.tenant));
    try f.send(":tenant 00000000-0000-4000-8000-000000000001\r");
    try testing.expectEqualStrings("00000000-0000-4000-8000-000000000001", (try f.saved()).get(.tenant).?);
    try f.send(":tenant clear\r");
    try testing.expectEqual(null, (try f.saved()).get(.tenant));
    try f.send(":tenant junk\r");
    try f.h.expectVisible("is not a tenant id");
}

test "a tenant of another organization brings its organization along" {
    var f: Fixture = undefined;
    var session = signed_in;
    session.current_organization_id = "o1";
    try f.init(&routes, session);
    defer f.deinit();
    try f.send(":tenants all\r");
    try f.send("\r");
    const s = try f.saved();
    try testing.expectEqualStrings("o2", s.get(.organization).?);
    try testing.expectEqualStrings("t9", s.get(.tenant).?);
    // What the API answers is shown in place.
    try f.h.expectVisible("403 Forbidden: Failed: no access");
}

test "an account without organizations starts at its tenants" {
    var f: Fixture = undefined;
    try f.init(&.{
        .{ .prefix = "GET /v1/organizations ", .body = "[]" },
        .{ .prefix = "GET /v1/tenants ", .body = "[{\"id\":\"t1\",\"name\":\"Solo\"}]" },
    }, signed_in);
    defer f.deinit();
    try f.h.expectVisible("tenants(all)[1]");
    try f.h.expectVisible("Solo");
}

test "an expired session says how to fix it" {
    var f: Fixture = undefined;
    try f.init(&.{.{ .prefix = "GET", .status = "401 Unauthorized" }}, signed_in);
    defer f.deinit();
    try f.h.expectVisible("401 Unauthorized");
    try f.h.expectVisible("Run :login to sign in again.");
}

test "an expired token is not mistaken for an empty account" {
    var f: Fixture = undefined;
    // {"exp":1}
    try f.init(&.{.{ .prefix = "GET", .body = "{\"organizations\":[],\"tenants\":[]}" }}, .{
        .access_token = "x.eyJleHAiOjF9.s",
        .refresh_token = "r",
        .current_organization_id = "o1",
    });
    defer f.deinit();
    try f.h.expectVisible("Your session has expired.");
    try testing.expectEqual(0, f.server.last().len);
}

test "an empty answer does not undo the saved selection" {
    var f: Fixture = undefined;
    try f.init(&.{.{ .prefix = "GET", .body = "[]" }}, .{ .access_token = "tok", .refresh_token = "r", .current_organization_id = "o1", .current_tenant_id = "t2" });
    defer f.deinit();
    try f.h.expectVisible("tenants(all)[0]");
    try testing.expectEqualStrings("o1", (try f.saved()).get(.organization).?);
    try testing.expectEqualStrings("t2", (try f.saved()).get(.tenant).?);
}

test "tokens only go to the API that issued them" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    var issuer: http.TestServer = undefined;
    try issuer.start(&routes);
    defer issuer.stop();
    try f.app.store.save(testing.allocator, .{ .access_token = "other", .refresh_token = "r", .api_origin = issuer.origin });
    try f.app.reloadSession();
    try f.send("\x12");
    try testing.expect(std.mem.indexOf(u8, issuer.last(), "Bearer other") != null);
    try testing.expect(std.mem.indexOf(u8, f.server.last(), "Bearer other") == null);
    // Choosing something keeps the rest of the file.
    try f.send("u");
    try testing.expectEqualStrings(issuer.origin, (try f.saved()).api_origin.?);
}

test "secret fields are not shown" {
    var f: Fixture = undefined;
    try f.init(&.{.{ .prefix = "GET", .body = "{\"organizations\":[{\"id\":\"o1\",\"name\":\"Acme\",\"clientSecret\":\"hunter2\"}]}" }}, signed_in);
    defer f.deinit();
    for ([_][]const u8{ "y", "\x1b", "d" }) |key| {
        try f.send(key);
        try f.h.expectNotVisible("hunter2");
    }
    try f.h.expectVisible("***");
}

test "signing out asks first" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    try f.send(":logout\r");
    try f.h.expectVisible("Delete the saved session");
    try f.send("\r");
    _ = try f.saved();
    try f.send(":logout\r\t\r");
    try f.h.expectVisible("You are not signed in.");
    try testing.expectEqual(null, try f.app.store.load(f.arena.allocator()));
    try f.send(":tenants\r");
    try f.h.expectVisible("Run :login first.");
}

test "the sign-in dialog shows the address and can be canceled" {
    var f: Fixture = undefined;
    try f.init(&routes, null);
    defer f.deinit();
    try f.h.expectVisible("Press enter to sign in");
    try f.send("\r");
    try f.h.expectVisible("/signin/");
    try f.send("\x1b");
    try f.h.expectVisible("Sign-in canceled.");
}

test "a new sign-in keeps the selection only for the same user" {
    var f: Fixture = undefined;
    const jane = "x." ++ "eyJzdWIiOiJqYW5lIn0" ++ ".s";
    const joe = "x." ++ "eyJzdWIiOiJqb2UifQ" ++ ".s";
    try f.init(&routes, .{ .access_token = jane, .refresh_token = "r", .current_organization_id = "o1", .current_tenant_id = "t2", .current_application_id = "p1" });
    defer f.deinit();
    try f.app.signedIn(jane, "r2");
    try f.settle();
    try testing.expectEqualStrings("t2", (try f.saved()).get(.tenant).?);
    try testing.expectEqual(null, (try f.saved()).get(.project));
    try f.app.signedIn(joe, "r3");
    try f.settle();
    try testing.expectEqual(null, (try f.saved()).get(.tenant));
}

test "every size draws without trouble" {
    var f: Fixture = undefined;
    try f.init(&routes, signed_in);
    defer f.deinit();
    for ([_][]const u8{ "", ":", "\x1b?", "\x1b:login\r", "\x1b:logout\r" }) |keys| {
        try f.send(keys);
        for (0..45) |i| {
            const n: u16 = @intCast(i);
            _ = try f.h.resize(1 + n * 4, 1 + n);
            f.h.render();
        }
    }
}
