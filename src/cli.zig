//! Conventional process-level CLI.

const std = @import("std");
const login = @import("login.zig");
const session = @import("session.zig");
const globals = @import("globals.zig");
const out = @import("out.zig");
const commands = @import("commands.zig");
const agent = @import("agent.zig");
const device = @import("device.zig");
const api_cmd = @import("api_cmd.zig");
const auth_session = @import("auth_session.zig");
const tui = @import("tui.zig");

pub const OutputFormat = globals.OutputFormat;

pub const Command = union(enum) {
    tui,
    login,
    logout,
    status,
    whoami,
    link: commands.LinkOptions,
    unlink,
    init: commands.InitOptions,
    config_pull,
    config_diff,
    config_patch: commands.ConfigPatchOptions,
    webhooks_verify: commands.WebhooksVerifyOptions,
    webhooks_listen: commands.WebhooksListenOptions,
    impersonate: commands.ImpersonateOptions,
    deploy_status,
    doctor: commands.DoctorOptions,
    mcp: commands.McpCommand,
    agent_doctor: agent.DoctorOptions,
    agent_prove: agent.ProveOptions,
    agent_rp_init: agent.RpInitOptions,
    agent_wait: agent.WaitOptions,
    agent_onboard: agent.OnboardOptions,
    device_authorize: device.AuthorizeOptions,
    api: api_cmd.Request,
};

pub const Invocation = union(enum) {
    help,
    version,
    missing: globals.GlobalOptions,
    bad: []const u8,
    run: struct {
        globals: globals.GlobalOptions,
        command: Command,
    },
};

pub fn run(init: std.process.Init) !u8 {
    const allocator = init.arena.allocator();
    const io = init.io;

    var args_buf: [128][]const u8 = undefined;
    const args = try collectArgs(allocator, init.minimal.args, &args_buf);

    switch (try parse(allocator, init.environ_map, args)) {
        .help => {
            try out.writeAll(io, std.Io.File.stdout(), help_text);
            return 0;
        },
        .version => {
            try out.print(io, std.Io.File.stdout(), "authdog {s}\n", .{@import("build_options").version});
            return 0;
        },
        .missing => |opts| {
            if (tui.isInteractive(io, opts)) {
                dispatch(allocator, io, init.environ_map, opts, .tui) catch |err| switch (err) {
                    error.Reported => return 2,
                    else => return err,
                };
                return 0;
            }
            try out.writeAll(io, std.Io.File.stdout(), help_text);
            return 0;
        },
        .bad => |message| {
            try out.print(io, std.Io.File.stderr(), "error: {s}\n", .{message});
            return 2;
        },
        .run => |parsed| {
            dispatch(allocator, io, init.environ_map, parsed.globals, parsed.command) catch |err| switch (err) {
                error.Reported => return 2,
                error.SessionExpired => return 3,
                error.ApiFailed => return 4,
                error.AuthRequired => {
                    try out.errPrint(io, allocator, "not logged in; run `authdog login`", .{});
                    return 3;
                },
                else => return err,
            };
            return 0;
        },
    }
}

pub fn helpText() []const u8 {
    return help_text;
}

pub fn executeCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *std.process.Environ.Map,
    opts: globals.GlobalOptions,
    command: Command,
) !void {
    try dispatch(allocator, io, environ, opts, command);
}

fn dispatch(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *std.process.Environ.Map,
    opts: globals.GlobalOptions,
    command: Command,
) !void {
    switch (command) {
        .tui => try tui.run(allocator, io, environ, opts),
        .login => {
            const cfg = try login.AuthConfig.fromEnv(allocator, environ);
            try login.runBrowserLogin(allocator, io, environ, cfg);
            try emitStatus(allocator, io, opts.format, "Logged in to Authdog.", true);
        },
        .logout => {
            try session.clearSession(allocator, io, environ);
            try emitStatus(allocator, io, opts.format, "Logged out. Local credentials removed.", false);
        },
        .status => {
            const loaded = try session.loadSession(allocator, io, environ);
            defer if (loaded) |value| {
                allocator.free(value.access_token);
                allocator.free(value.refresh_token);
                if (value.api_origin) |origin| allocator.free(origin);
            };
            const path = try session.credentialsPath(allocator, io, environ);
            const logged_in = loaded != null;
            const text = try std.fmt.allocPrint(allocator, "Logged in: {s}\nCredentials: {s}", .{
                if (logged_in) "yes" else "no",
                path,
            });
            defer allocator.free(text);
            try emitStatusEx(allocator, io, opts.format, text, logged_in, path);
        },
        .whoami => try commands.runWhoami(allocator, io, environ, opts),
        .link => |link| try commands.runLink(allocator, io, environ, opts, link),
        .unlink => try commands.runUnlink(allocator, io, opts),
        .init => |init_opts| try commands.runInit(allocator, io, environ, opts, init_opts),
        .config_pull => try commands.runConfigPull(allocator, io, environ, opts),
        .config_diff => try commands.runConfigDiff(allocator, io, environ, opts),
        .config_patch => |patch| try commands.runConfigPatch(allocator, io, environ, opts, patch),
        .webhooks_verify => |verify| try commands.runWebhooksVerify(allocator, io, opts, verify),
        .webhooks_listen => |listen| try commands.runWebhooksListen(allocator, io, environ, opts, listen),
        .impersonate => |imp| try commands.runImpersonate(allocator, io, environ, opts, imp),
        .deploy_status => try commands.runDeployStatus(allocator, io, environ, opts),
        .doctor => |doc| try commands.runDoctor(allocator, io, environ, opts, doc),
        .mcp => |sub| try commands.runMcp(allocator, io, environ, opts, sub),
        .agent_doctor => |doc| try agent.runDoctor(allocator, io, environ, opts, doc),
        .agent_prove => |prove| try agent.runProve(allocator, io, environ, opts, prove),
        .agent_rp_init => |rp| try agent.runRpInit(allocator, io, environ, opts, rp),
        .agent_wait => |wait| try agent.runWait(allocator, io, environ, opts, wait),
        .agent_onboard => |onboard| try agent.runOnboard(allocator, io, environ, opts, onboard),
        .device_authorize => |auth| try device.runAuthorize(allocator, io, environ, opts, auth),
        .api => |request| try api_cmd.run(allocator, io, environ, opts, request),
    }
}

fn emitStatus(allocator: std.mem.Allocator, io: std.Io, format: OutputFormat, text: []const u8, logged_in: bool) !void {
    try out.emit(allocator, io, format, text, .{ .logged_in = logged_in });
}

fn emitStatusEx(allocator: std.mem.Allocator, io: std.Io, format: OutputFormat, text: []const u8, logged_in: bool, path: []const u8) !void {
    try out.emit(allocator, io, format, text, .{
        .logged_in = logged_in,
        .credentials_path = path,
    });
}

const help_text =
    \\Usage: authdog [OPTIONS] <COMMAND>
    \\
    \\Authdog CLI — authenticate and manage projects from the terminal.
    \\
    \\Without a command, a terminal gets the terminal UI and anything else this help.
    \\
    \\Commands:
    \\  tui                   Browse organizations, tenants, projects, environments
    \\  login                 Sign in through the hosted browser flow
    \\  logout                Delete locally stored credentials
    \\  status                Show local login status
    \\  whoami                Show the authenticated user (API userinfo)
    \\  link                  Link this directory to a tenant/project/environment
    \\  unlink                Remove .authdog/project.json
    \\  init                  Detect framework, link, and write SDK env vars
    \\  config pull           Pull environment config to .authdog/config.json
    \\  config diff           Compare local config sections to the live environment
    \\  webhooks listen       Poll deliveries (--forward, or --tunnel --channel-id --restore-url --yes)
    \\  webhooks verify       Verify an X-Authdog-Signature offline
    \\  impersonate           Mint a sign-in URL (revoke --grant-id)
    \\  deploy status         Security posture and vanity domain snapshot
    \\  doctor                Connectivity and auth diagnostics (--agent-sign-in)
    \\  agent doctor          Preflight agent key + issuer (Agent Sign-In)
    \\  agent prove           Sign waiting-page token and POST …/agents/approve
    \\  agent rp-init         Register agent_sign_in OIDC client (management GraphQL)
    \\  agent wait            Poll agents/wait?poll=1 until redirect/code issued
    \\  agent onboard         Create or reuse an agent (prints secret once)
    \\  device authorize      RFC 8628 device flow (--poll, --issuer, client env)
    \\  api METHOD PATH       Call one /v1 route (GET POST PUT PATCH DELETE, --data)
    \\  mcp install           Register Authdog MCP (default: Cursor; --client, --all)
    \\  mcp list              Show Cursor, Claude, VS Code, and Codex config paths
    \\  mcp uninstall         Remove only the Authdog MCP entry (--client, --all)
    \\
    \\  auth login|logout|status   Aliases for login, logout, status
    \\
    \\Options:
    \\  -o, --output <OUTPUT>       Output format [text, json]
    \\      --json                    Shorthand for --output json
    \\      --api-origin <URL>        API base (default https://api.authdog.com)
    \\      --project-file <PATH>     Link manifest (default .authdog/project.json)
    \\      --non-interactive         Fail instead of prompting
    \\      --yes                     Accept defaults in wizards
    \\  -h, --help                    Print help
    \\  -V, --version                 Print version
    \\
;

pub fn parse(allocator: std.mem.Allocator, environ: *std.process.Environ.Map, args: []const []const u8) !Invocation {
    var opts = globals.GlobalOptions{
        .api_origin = globals.apiOriginFromEnv(environ),
        .project_file = globals.default_project_file,
    };

    var command_args: std.ArrayList([]const u8) = .empty;
    defer command_args.deinit(allocator);

    var index: usize = 0;
    while (index < args.len) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .help;
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) return .version;
        if (parseGlobalFlag(allocator, arg, args, &index, &opts)) |handled| {
            if (handled) {
                index += 1;
                continue;
            }
        } else |err| switch (err) {
            error.MissingFlagValue => return .{ .bad = "missing flag value" },
            error.InvalidOutputFormat => return .{ .bad = try std.fmt.allocPrint(allocator, "invalid output format in '{s}'", .{arg}) },
        }
        try command_args.append(allocator, arg);
        index += 1;
    }

    if (command_args.items.len == 0) return .{ .missing = opts };

    var cmd_index: usize = 0;
    const command = parseCommand(allocator, command_args.items, &cmd_index) catch |err| switch (err) {
        error.UnrecognizedCommand => return .{ .bad = try std.fmt.allocPrint(allocator, "unrecognized command '{s}'", .{command_args.items[0]}) },
        error.MissingSubcommand => return .{ .bad = "missing subcommand" },
        error.MissingFlagValue => return .{ .bad = "missing required flag or value" },
        error.InvalidMcpClient => return .{ .bad = "invalid mcp client; expected cursor, claude, vscode, or codex" },
        error.McpFlagConflict => return .{ .bad = "--client and --all cannot be combined" },
        error.UnrecognizedMcpFlag => return .{ .bad = "unrecognized mcp flag" },
        error.UnrecognizedWebhookFlag => return .{ .bad = "unrecognized webhooks flag" },
        error.UnrecognizedApiFlag => return .{ .bad = "unrecognized api flag" },
        error.UnrecognizedAgentFlag => return .{ .bad = "unrecognized agent flag" },
        error.TooManyFlagValues => return .{ .bad = "too many --scope or --tool values (max 32)" },
    };
    return .{ .run = .{ .globals = opts, .command = command } };
}

const GlobalFlagError = error{
    MissingFlagValue,
    InvalidOutputFormat,
};

fn parseGlobalFlag(_: std.mem.Allocator, arg: []const u8, args: []const []const u8, index: *usize, opts: *globals.GlobalOptions) GlobalFlagError!bool {
    if (std.mem.eql(u8, arg, "--json")) {
        opts.format = .json;
        return true;
    }
    if (std.mem.eql(u8, arg, "--non-interactive")) {
        opts.non_interactive = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--yes")) {
        opts.yes = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--output") or std.mem.eql(u8, arg, "-o")) {
        index.* += 1;
        if (index.* >= args.len) return error.MissingFlagValue;
        opts.format = parseFormat(args[index.*]) orelse return error.InvalidOutputFormat;
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--output=")) {
        const value = arg["--output=".len..];
        opts.format = parseFormat(value) orelse return error.InvalidOutputFormat;
        return true;
    }
    if (std.mem.eql(u8, arg, "--api-origin")) {
        index.* += 1;
        if (index.* >= args.len) return error.MissingFlagValue;
        opts.api_origin = login.trimTrailingSlashes(args[index.*]);
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--api-origin=")) {
        opts.api_origin = login.trimTrailingSlashes(arg["--api-origin=".len..]);
        return true;
    }
    if (std.mem.eql(u8, arg, "--project-file")) {
        index.* += 1;
        if (index.* >= args.len) return error.MissingFlagValue;
        opts.project_file = args[index.*];
        return true;
    }
    if (std.mem.startsWith(u8, arg, "--project-file=")) {
        opts.project_file = arg["--project-file=".len..];
        return true;
    }
    return false;
}

const ParseCommandError = error{
    UnrecognizedCommand,
    MissingSubcommand,
    MissingFlagValue,
    InvalidMcpClient,
    McpFlagConflict,
    UnrecognizedMcpFlag,
    UnrecognizedWebhookFlag,
    UnrecognizedApiFlag,
    UnrecognizedAgentFlag,
    TooManyFlagValues,
};

fn parseCommand(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    const head = args[index.*];
    if (std.mem.eql(u8, head, "tui")) return .tui;
    if (std.mem.eql(u8, head, "login")) return .login;
    if (std.mem.eql(u8, head, "logout")) return .logout;
    if (std.mem.eql(u8, head, "status")) return .status;
    if (std.mem.eql(u8, head, "whoami")) return .whoami;
    if (std.mem.eql(u8, head, "unlink")) return .unlink;
    if (std.mem.eql(u8, head, "link")) return try parseLink(allocator, args, index);
    if (std.mem.eql(u8, head, "init")) return try parseInit(allocator, args, index);
    if (std.mem.eql(u8, head, "config")) return try parseConfig(args, index);
    if (std.mem.eql(u8, head, "webhooks")) return try parseWebhooks(allocator, args, index);
    if (std.mem.eql(u8, head, "impersonate") or std.mem.eql(u8, head, "imp")) return try parseImpersonate(allocator, args, index);
    if (std.mem.eql(u8, head, "deploy")) return try parseDeploy(args, index);
    if (std.mem.eql(u8, head, "doctor")) return try parseDoctor(args, index);
    if (std.mem.eql(u8, head, "agent")) return try parseAgent(allocator, args, index);
    if (std.mem.eql(u8, head, "device")) return try parseDevice(allocator, args, index);
    if (std.mem.eql(u8, head, "api")) return try parseApi(args, index);
    if (std.mem.eql(u8, head, "mcp")) return try parseMcp(args, index);
    if (std.mem.eql(u8, head, "auth")) return try parseAuth(args, index);
    return error.UnrecognizedCommand;
}

fn parseApi(args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const method = args[index.*];
    index.* += 1;
    if (index.* >= args.len) return error.MissingFlagValue;
    var request = api_cmd.Request{ .method = method, .path = args[index.*] };
    index.* += 1;
    while (index.* < args.len) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--data")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            request.data = args[index.*];
            index.* += 1;
            continue;
        }
        return error.UnrecognizedApiFlag;
    }
    return .{ .api = request };
}

fn parseAuth(args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    if (std.mem.eql(u8, sub, "login")) return .login;
    if (std.mem.eql(u8, sub, "logout")) return .logout;
    if (std.mem.eql(u8, sub, "status")) return .status;
    return error.MissingSubcommand;
}

fn parseLink(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    var link: commands.LinkOptions = .{};
    index.* += 1;
    while (index.* + 1 < args.len) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--tenant-id")) {
            index.* += 1;
            link.tenant_id = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--application-id")) {
            index.* += 1;
            link.application_id = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--environment-id")) {
            index.* += 1;
            link.environment_id = args[index.*];
            index.* += 1;
            continue;
        }
        break;
    }
    _ = allocator;
    return .{ .link = link };
}

fn parseInit(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    var init_opts: commands.InitOptions = .{};
    index.* += 1;
    while (index.* < args.len and std.mem.startsWith(u8, args[index.*], "--")) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--dry-run")) {
            init_opts.dry_run = true;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--skip-install")) {
            init_opts.skip_install = true;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--framework")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            init_opts.framework = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--env-file")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            init_opts.env_file = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--pm")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            init_opts.pm = args[index.*];
            index.* += 1;
            continue;
        }
        break;
    }
    _ = allocator;
    return .{ .init = init_opts };
}

fn parseConfig(args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    if (std.mem.eql(u8, sub, "pull")) return .config_pull;
    if (std.mem.eql(u8, sub, "diff")) return .config_diff;
    if (std.mem.eql(u8, sub, "patch")) {
        var patch: commands.ConfigPatchOptions = .{};
        index.* += 1;
        while (index.* < args.len and std.mem.eql(u8, args[index.*], "--dry-run")) {
            patch.dry_run = true;
            index.* += 1;
        }
        return .{ .config_patch = patch };
    }
    return error.MissingSubcommand;
}

fn parseWebhooks(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    if (std.mem.eql(u8, sub, "listen")) {
        var listen: commands.WebhooksListenOptions = .{};
        index.* += 1;
        while (index.* < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--forward")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.forward = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--interval-ms")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.interval_ms = std.fmt.parseInt(u32, args[index.*], 10) catch return error.MissingFlagValue;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--max-polls")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.max_polls = std.fmt.parseInt(u32, args[index.*], 10) catch return error.MissingFlagValue;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--tunnel")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.tunnel = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--channel-id")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.channel_id = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--restore-url")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                listen.restore_url = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.startsWith(u8, flag, "--")) return error.UnrecognizedWebhookFlag;
            break;
        }
        return .{ .webhooks_listen = listen };
    }
    if (std.mem.eql(u8, sub, "verify")) {
        var verify: commands.WebhooksVerifyOptions = .{ .secret = "", .signature = "", .body = "" };
        index.* += 1;
        while (index.* + 1 < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--secret")) {
                index.* += 1;
                verify.secret = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--signature")) {
                index.* += 1;
                verify.signature = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--body")) {
                index.* += 1;
                verify.body = args[index.*];
                index.* += 1;
                continue;
            }
            break;
        }
        if (verify.secret.len == 0 or verify.signature.len == 0 or verify.body.len == 0) {
            _ = allocator;
            return error.MissingFlagValue;
        }
        return .{ .webhooks_verify = verify };
    }
    return error.MissingSubcommand;
}

fn parseImpersonate(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    var imp: commands.ImpersonateOptions = .{};
    index.* += 1;
    if (index.* < args.len and std.mem.eql(u8, args[index.*], "revoke")) {
        imp.revoke = true;
        imp.create_grant = false;
        index.* += 1;
    }
    while (index.* < args.len) {
        const flag = args[index.*];
        if (!std.mem.startsWith(u8, flag, "--")) break;
        if (std.mem.eql(u8, flag, "--user-id")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            imp.user_id = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--duration-minutes")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            imp.duration_minutes = std.fmt.parseInt(u32, args[index.*], 10) catch return error.MissingFlagValue;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--reason")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            imp.reason = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--grant-id")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            imp.grant_id = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--no-create-grant")) {
            imp.create_grant = false;
            index.* += 1;
            continue;
        }
        break;
    }
    _ = allocator;
    return .{ .impersonate = imp };
}

fn parseDeploy(args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    if (std.mem.eql(u8, args[index.*], "status")) return .deploy_status;
    return error.MissingSubcommand;
}

fn parseDevice(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    if (!std.mem.eql(u8, sub, "authorize")) return error.MissingSubcommand;
    var auth: device.AuthorizeOptions = .{};
    index.* += 1;
    while (index.* < args.len) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--poll")) {
            auth.poll = true;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--no-poll")) {
            auth.poll = false;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--client-id")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            auth.client_id = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--client-secret")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            auth.client_secret = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--issuer")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            auth.issuer = args[index.*];
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--scope")) {
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            auth.scope = args[index.*];
            index.* += 1;
            continue;
        }
        break;
    }
    _ = allocator;
    return .{ .device_authorize = auth };
}

fn parseAgent(allocator: std.mem.Allocator, args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    if (std.mem.eql(u8, sub, "doctor")) {
        index.* += 1;
        return .{ .agent_doctor = .{} };
    }
    if (std.mem.eql(u8, sub, "rp-init")) {
        var rp: agent.RpInitOptions = .{};
        index.* += 1;
        while (index.* < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--name")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                rp.client_name = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--redirect-uri")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                if (rp.redirect_count >= rp.redirect_storage.len) return error.MissingFlagValue;
                rp.redirect_storage[rp.redirect_count] = args[index.*];
                rp.redirect_count += 1;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--no-manifest")) {
                rp.write_manifest = false;
                index.* += 1;
                continue;
            }
            break;
        }
        _ = allocator;
        return .{ .agent_rp_init = rp };
    }
    if (std.mem.eql(u8, sub, "wait")) {
        var wait: agent.WaitOptions = .{};
        index.* += 1;
        while (index.* < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--poll")) {
                wait.poll = true;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--no-poll")) {
                wait.poll = false;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--auth-token")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                wait.auth_token = args[index.*];
                index.* += 1;
                continue;
            }
            break;
        }
        return .{ .agent_wait = wait };
    }
    if (std.mem.eql(u8, sub, "prove")) {
        var prove: agent.ProveOptions = .{};
        index.* += 1;
        while (index.* < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--accept-disclosure")) {
                prove.accept_disclosure = true;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--key")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                prove.key_path = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--kid")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                prove.kid = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--auth-token")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                prove.auth_token = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--identity-host")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                prove.identity_host = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--environment-id")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                prove.environment_id = args[index.*];
                index.* += 1;
                continue;
            }
            break;
        }
        return .{ .agent_prove = prove };
    }
    if (std.mem.eql(u8, sub, "onboard")) {
        var onboard: agent.OnboardOptions = .{};
        index.* += 1;
        while (index.* < args.len) {
            const flag = args[index.*];
            if (std.mem.eql(u8, flag, "--name")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                onboard.name = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--description")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                onboard.description = args[index.*];
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--scope")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                if (onboard.scope_count >= onboard.scope_storage.len) return error.TooManyFlagValues;
                onboard.scope_storage[onboard.scope_count] = args[index.*];
                onboard.scope_count += 1;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--tool")) {
                index.* += 1;
                if (index.* >= args.len) return error.MissingFlagValue;
                if (onboard.tool_count >= onboard.tool_storage.len) return error.TooManyFlagValues;
                onboard.tool_storage[onboard.tool_count] = args[index.*];
                onboard.tool_count += 1;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--delegation")) {
                onboard.delegation = true;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--identity-assertion")) {
                onboard.identity_assertion = true;
                index.* += 1;
                continue;
            }
            if (std.mem.eql(u8, flag, "--verify")) {
                onboard.verify = true;
                index.* += 1;
                continue;
            }
            if (std.mem.startsWith(u8, flag, "--")) return error.UnrecognizedAgentFlag;
            break;
        }
        _ = allocator;
        return .{ .agent_onboard = onboard };
    }
    return error.MissingSubcommand;
}

fn parseDoctor(args: []const []const u8, index: *usize) ParseCommandError!Command {
    var doc: commands.DoctorOptions = .{};
    index.* += 1;
    while (index.* < args.len and std.mem.startsWith(u8, args[index.*], "--")) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--mcp")) {
            doc.check_mcp = true;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--agent-sign-in")) {
            doc.check_agent_sign_in = true;
            index.* += 1;
            continue;
        }
        break;
    }
    return .{ .doctor = doc };
}

fn parseMcp(args: []const []const u8, index: *usize) ParseCommandError!Command {
    index.* += 1;
    if (index.* >= args.len) return error.MissingSubcommand;
    const sub = args[index.*];
    var command = commands.McpCommand{};
    if (std.mem.eql(u8, sub, "install")) {
        command.action = .install;
    } else if (std.mem.eql(u8, sub, "list")) {
        command.action = .list;
    } else if (std.mem.eql(u8, sub, "uninstall")) {
        command.action = .uninstall;
    } else return error.MissingSubcommand;
    index.* += 1;
    while (index.* < args.len) {
        const flag = args[index.*];
        if (std.mem.eql(u8, flag, "--all")) {
            if (command.client != null) return error.McpFlagConflict;
            command.all = true;
            index.* += 1;
            continue;
        }
        if (std.mem.eql(u8, flag, "--client")) {
            if (command.all) return error.McpFlagConflict;
            index.* += 1;
            if (index.* >= args.len) return error.MissingFlagValue;
            command.client = commands.parseMcpClient(args[index.*]) orelse return error.InvalidMcpClient;
            index.* += 1;
            continue;
        }
        return error.UnrecognizedMcpFlag;
    }
    return .{ .mcp = command };
}

fn parseFormat(value: []const u8) ?OutputFormat {
    if (std.mem.eql(u8, value, "text")) return .text;
    if (std.mem.eql(u8, value, "json")) return .json;
    return null;
}

fn collectArgs(allocator: std.mem.Allocator, args: std.process.Args, buf: [][]const u8) ![]const []const u8 {
    var iterator = try std.process.Args.Iterator.initAllocator(args, allocator);
    defer iterator.deinit();
    _ = iterator.next();
    var len: usize = 0;
    while (iterator.next()) |arg| {
        if (len >= buf.len) return error.TooManyArgs;
        buf[len] = try allocator.dupe(u8, arg);
        len += 1;
    }
    return buf[0..len];
}

test "parses login command" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{"login"});
    try std.testing.expect(parsed == .run);
    try std.testing.expect(parsed.run.command == .login);
}

test "parses tui, and no command at all" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{"tui"});
    try std.testing.expect(parsed.run.command == .tui);
    const bare = try parse(std.testing.allocator, &env, &.{"--non-interactive"});
    try std.testing.expect(bare.missing.non_interactive);
}

test "parses auth status" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{ "auth", "status" });
    try std.testing.expect(parsed.run.command == .status);
}

test "parses whoami" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{"whoami"});
    try std.testing.expect(parsed.run.command == .whoami);
}

test "help describes diff and uninstall" {
    try std.testing.expect(std.mem.indexOf(u8, helpText(), "Compare local config (stub)") == null);
    try std.testing.expect(std.mem.indexOf(u8, helpText(), "Reserved (does not delete shared config)") == null);
    try std.testing.expect(std.mem.indexOf(u8, helpText(), "Compare local config sections") != null);
    try std.testing.expect(std.mem.indexOf(u8, helpText(), "Remove only the Authdog MCP entry") != null);
}

test "parses init package manager" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{ "init", "--pm", "bun", "--dry-run" });
    try std.testing.expectEqualStrings("bun", parsed.run.command.init.pm.?);
    try std.testing.expect(parsed.run.command.init.dry_run);
}

test "parses api request" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{ "api", "POST", "/v1/userinfo", "--data", "{}" });
    try std.testing.expectEqualStrings("POST", parsed.run.command.api.method);
    try std.testing.expectEqualStrings("/v1/userinfo", parsed.run.command.api.path);
    try std.testing.expectEqualStrings("{}", parsed.run.command.api.data.?);
    const bad = try parse(std.testing.allocator, &env, &.{ "api", "GET", "/v1/userinfo", "--body", "{}" });
    try std.testing.expect(bad == .bad);
}

test "parses webhook tunnel flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{
        "--yes",        "webhooks", "listen",        "--tunnel",                 "https://tunnel.example/hook",
        "--channel-id", "chan_1",   "--restore-url", "https://app.example/hook",
    });
    try std.testing.expect(parsed.run.globals.yes);
    try std.testing.expectEqualStrings("https://tunnel.example/hook", parsed.run.command.webhooks_listen.tunnel.?);
    try std.testing.expectEqualStrings("chan_1", parsed.run.command.webhooks_listen.channel_id.?);
    try std.testing.expectEqualStrings("https://app.example/hook", parsed.run.command.webhooks_listen.restore_url.?);
}

test "parses mcp client flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{ "mcp", "install", "--client", "claude" });
    try std.testing.expect(parsed.run.command.mcp.action == .install);
    try std.testing.expect(parsed.run.command.mcp.client.? == .claude);
    try std.testing.expect(!parsed.run.command.mcp.all);

    const all = try parse(std.testing.allocator, &env, &.{ "mcp", "uninstall", "--all" });
    try std.testing.expect(all.run.command.mcp.all);
    try std.testing.expect(all.run.command.mcp.client == null);

    const bad = try parse(std.testing.allocator, &env, &.{ "mcp", "install", "--client", "slack" });
    try std.testing.expect(bad == .bad);

    const conflict = try parse(std.testing.allocator, &env, &.{ "mcp", "install", "--all", "--client", "cursor" });
    try std.testing.expect(conflict == .bad);
}

test "parses impersonate revoke" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{ "impersonate", "revoke", "--grant-id", "grant-1" });
    try std.testing.expect(parsed.run.command.impersonate.revoke);
    try std.testing.expectEqualStrings("grant-1", parsed.run.command.impersonate.grant_id.?);
}

test "parses agent prove flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{
        "agent", "prove", "--accept-disclosure", "--kid", "kid-1",
    });
    try std.testing.expect(parsed.run.command == .agent_prove);
    try std.testing.expect(parsed.run.command.agent_prove.accept_disclosure);
    try std.testing.expectEqualStrings("kid-1", parsed.run.command.agent_prove.kid.?);
}

test "parses agent onboard flags" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const parsed = try parse(std.testing.allocator, &env, &.{
        "agent",         "onboard",              "--name",   "billing",
        "--description", "bills",                "--scope",  "mcp:invoke",
        "--scope",       "openid",               "--tool",   "checkout",
        "--delegation",  "--identity-assertion", "--verify",
    });
    try std.testing.expect(parsed.run.command == .agent_onboard);
    const onboard = parsed.run.command.agent_onboard;
    try std.testing.expectEqualStrings("billing", onboard.name.?);
    try std.testing.expectEqualStrings("bills", onboard.description.?);
    try std.testing.expectEqualStrings("mcp:invoke", onboard.scopes()[0]);
    try std.testing.expectEqualStrings("openid", onboard.scopes()[1]);
    try std.testing.expectEqualStrings("checkout", onboard.tools()[0]);
    try std.testing.expect(onboard.delegation);
    try std.testing.expect(onboard.identity_assertion);
    try std.testing.expect(onboard.verify);

    const unknown = try parse(std.testing.allocator, &env, &.{ "agent", "onboard", "--name", "billing", "--nope" });
    try std.testing.expect(unknown == .bad);
}

test {
    _ = tui;
    _ = agent;
    _ = commands;
    _ = @import("detect.zig");
    _ = @import("api/client.zig");
    _ = @import("mcp_config.zig");
    _ = @import("webhook_rewrite.zig");
    _ = @import("api_cmd.zig");
}
