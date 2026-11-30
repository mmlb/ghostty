//! `ghostty +new-tab` and `ghostty +new-window` on macOS.
//!
//! The CLI asks the running app for the tab or window with AppleScript,
//! which the macOS app supports (see macos/Ghostty.sdef). osascript starts
//! Ghostty first if it isn't running. A new tab goes into the frontmost
//! window, or into a new window if there is none.
//!
//! The script names the front window for a new tab. The app's `new tab`
//! without a window creates the tab but then fails to return it, with
//! "Can't continue new tab" (-1708).
//!
//! The values go to osascript as arguments, never into the script's text,
//! so they need no AppleScript quoting.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const apprt = @import("../../apprt.zig");
const build_config = @import("../../build_config.zig");
const global = @import("../../global.zig");

const log = std.log.scoped(.ipc);

pub const Kind = enum { tab, window };

/// The bundle ID of the app to send the request to. Debug builds of the
/// macOS app use a different one.
const bundle_id = if (builtin.mode == .debug)
    build_config.bundle_id ++ ".debug"
else
    build_config.bundle_id;

/// Open a new tab or window in the running Ghostty, with the overrides
/// `ghostty +new-tab` or `ghostty +new-window` collected.
pub fn newSurface(
    alloc_gpa: Allocator,
    target: apprt.ipc.Target,
    kind: Kind,
    arguments: ?[]const [:0]const u8,
) (Allocator.Error || apprt.ipc.Errors)!bool {
    if (comptime builtin.os.tag != .macos) return false;

    var arena: std.heap.ArenaAllocator = .init(alloc_gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    var buffer: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(global.io(), &buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    switch (target) {
        .class => stderr.print("--class is not supported on macOS, ignoring it.\n", .{}) catch {},
        .detect => {},
    }

    const request = try Request.parse(alloc, arguments orelse &.{});
    for (request.ignored) |arg| {
        stderr.print("{s} is not supported on macOS, ignoring it.\n", .{arg}) catch {};
    }

    // The app's own PATH is the minimal one macOS gives apps, so pass ours
    // on. Otherwise the command couldn't find programs the caller can.
    var env = global.environMap() catch |err| {
        log.warn("unable to read the environment err={}", .{err});
        return error.IPCFailed;
    };
    defer env.deinit();
    const path = env.get("PATH");

    const argv = try osascriptArgv(alloc, kind, request, path);
    const result = std.process.run(alloc, global.io(), .{ .argv = argv }) catch |err| {
        stderr.print("Unable to run osascript: {}\n", .{err}) catch {};
        return error.IPCFailed;
    };
    switch (result.term) {
        .exited => |code| if (code == 0) return true,
        else => {},
    }
    stderr.print("Unable to open a new {t} in Ghostty: {s}\n", .{ kind, result.stderr }) catch {};
    return error.IPCFailed;
}

/// What the new surface gets, from the arguments `ghostty +new-tab` collected.
const Request = struct {
    /// A shell command, since that's what the macOS app runs.
    command: ?[]const u8 = null,
    working_directory: ?[]const u8 = null,
    /// Arguments that macOS can't apply.
    ignored: []const []const u8 = &.{},

    fn parse(alloc: Allocator, arguments: []const [:0]const u8) Allocator.Error!Request {
        var result: Request = .{};
        var ignored: std.ArrayList([]const u8) = .empty;

        for (arguments, 0..) |arg, i| {
            if (std.mem.eql(u8, arg, "-e")) {
                result.command = try shellJoin(alloc, arguments[i + 1 ..]);
                break;
            }
            if (std.mem.cutPrefix(u8, arg, "--command=")) |rest| {
                result.command = rest;
                continue;
            }
            if (std.mem.cutPrefix(u8, arg, "--working-directory=")) |rest| {
                // "home" and "inherit" leave it to the app's own config.
                if (!std.mem.eql(u8, rest, "home") and !std.mem.eql(u8, rest, "inherit")) {
                    result.working_directory = rest;
                }
                continue;
            }
            try ignored.append(alloc, arg);
        }

        result.ignored = ignored.items;
        return result;
    }
};

/// Join arguments into one shell command, quoting each one so the shell
/// passes it on unchanged.
fn shellJoin(alloc: Allocator, args: []const [:0]const u8) Allocator.Error![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (args, 0..) |arg, i| {
        if (i > 0) try result.append(alloc, ' ');
        try result.append(alloc, '\'');
        for (arg) |c| {
            if (c == '\'') {
                try result.appendSlice(alloc, "'\\''");
            } else {
                try result.append(alloc, c);
            }
        }
        try result.append(alloc, '\'');
    }
    return result.items;
}

/// The osascript command line that opens the tab or window. Each value is an
/// argument to the script's run handler, and the script refers to it by its
/// position.
fn osascriptArgv(
    alloc: Allocator,
    kind: Kind,
    request: Request,
    path: ?[]const u8,
) Allocator.Error![]const []const u8 {
    var fields: std.ArrayList(u8) = .empty;
    var values: std.ArrayList([]const u8) = .empty;

    if (request.command) |command| {
        try values.append(alloc, command);
        try fields.print(alloc, "command:item {d} of argv", .{values.items.len});
    }
    if (request.working_directory) |wd| {
        try values.append(alloc, wd);
        if (fields.items.len > 0) try fields.appendSlice(alloc, ", ");
        try fields.print(alloc, "initial working directory:item {d} of argv", .{values.items.len});
    }
    if (path) |p| {
        try values.append(alloc, try std.fmt.allocPrint(alloc, "PATH={s}", .{p}));
        if (fields.items.len > 0) try fields.appendSlice(alloc, ", ");
        try fields.print(alloc, "environment variables:{{item {d} of argv}}", .{values.items.len});
    }

    const config = if (fields.items.len == 0)
        ""
    else
        try std.fmt.allocPrint(alloc, " with configuration {{{s}}}", .{fields.items});
    const new_window = try std.fmt.allocPrint(alloc, "new window{s}", .{config});

    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(alloc, &.{
        "on run argv",
        try std.fmt.allocPrint(alloc, "tell application id \"{s}\"", .{bundle_id}),
    });
    switch (kind) {
        .tab => try lines.appendSlice(alloc, &.{
            "if (count of windows) > 0 then",
            try std.fmt.allocPrint(alloc, "new tab in front window{s}", .{config}),
            "else",
            new_window,
            "end if",
        }),
        .window => try lines.append(alloc, new_window),
    }
    try lines.appendSlice(alloc, &.{ "end tell", "end run" });

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(alloc, "/usr/bin/osascript");
    for (lines.items) |line| try argv.appendSlice(alloc, &.{ "-e", line });
    try argv.appendSlice(alloc, values.items);
    return argv.items;
}

test "shellJoin quotes every argument" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try testing.expectEqualStrings("'zesh' 'tab' 'host'", try shellJoin(alloc, &.{ "zesh", "tab", "host" }));
    try testing.expectEqualStrings("'a b' '$HOME' 'it'\\''s' ''", try shellJoin(alloc, &.{ "a b", "$HOME", "it's", "" }));
}

test "Request.parse" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    {
        const r = try Request.parse(alloc, &.{ "--working-directory=/srv", "--title=x", "-e", "zesh", "tab", "-C", "/tmp" });
        try testing.expectEqualStrings("'zesh' 'tab' '-C' '/tmp'", r.command.?);
        try testing.expectEqualStrings("/srv", r.working_directory.?);
        try testing.expectEqual(1, r.ignored.len);
        try testing.expectEqualStrings("--title=x", r.ignored[0]);
    }
    {
        const r = try Request.parse(alloc, &.{ "--command=htop", "--working-directory=home" });
        try testing.expectEqualStrings("htop", r.command.?);
        try testing.expect(r.working_directory == null);
    }
    {
        const r = try Request.parse(alloc, &.{});
        try testing.expect(r.command == null);
        try testing.expect(r.working_directory == null);
    }
}

test "osascriptArgv" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    {
        const argv = try osascriptArgv(alloc, .tab, .{ .command = "'zesh'", .working_directory = "/srv" }, "/bin");
        const config = " with configuration " ++
            "{command:item 1 of argv, initial working directory:item 2 of argv, environment variables:{item 3 of argv}}";
        const script = [_][]const u8{
            "on run argv",
            "tell application id \"" ++ bundle_id ++ "\"",
            "if (count of windows) > 0 then",
            "new tab in front window" ++ config,
            "else",
            "new window" ++ config,
            "end if",
            "end tell",
            "end run",
        };
        try testing.expectEqual(1 + 2 * script.len + 3, argv.len);
        for (script, 0..) |line, i| {
            try testing.expectEqualStrings("-e", argv[1 + 2 * i]);
            try testing.expectEqualStrings(line, argv[2 + 2 * i]);
        }
        try testing.expectEqualStrings("'zesh'", argv[argv.len - 3]);
        try testing.expectEqualStrings("/srv", argv[argv.len - 2]);
        try testing.expectEqualStrings("PATH=/bin", argv[argv.len - 1]);
    }
    {
        const argv = try osascriptArgv(alloc, .window, .{}, null);
        try testing.expectEqual(11, argv.len);
        try testing.expectEqualStrings("new window", argv[6]);
    }
}
