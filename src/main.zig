const std = @import("std");
const workspace = @import("workspace_check");
const Text = []const u8;
const usage =
    \\zig-workspace-check capture LAYOUT.json [--map NAME=PATH]...
    \\zig-workspace-check check MANIFEST.json [--map NAME=PATH]... [--historical] [--json]
    \\
    \\Capture writes a manifest to stdout. Check requires clean pinned checkouts
    \\unless --historical is selected. Repository paths start at the current directory.
    \\Exit codes are 0 for success, 1 for verification failure and 2 for input or run errors.
    \\
;

fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn emit(a: std.mem.Allocator, io: std.Io, value: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 });
    try std.Io.File.stdout().writeStreamingAll(io, json);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}

fn execute(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(a);
    if (argv.len == 2 and (eq(argv[1], "--help") or eq(argv[1], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }
    if (argv.len < 3) return error.InvalidArguments;
    const capturing = eq(argv[1], "capture");
    if (!capturing and !eq(argv[1], "check")) return error.InvalidArguments;
    var mappings: std.ArrayList(workspace.Mapping) = .empty;
    var mode: workspace.Mode = .checkout;
    var json = false;
    var i: usize = 3;
    while (i < argv.len) : (i += 1) {
        if (eq(argv[i], "--map")) {
            i += 1;
            if (i == argv.len) return error.InvalidArguments;
            const split = std.mem.indexOfScalar(u8, argv[i], '=') orelse return error.InvalidArguments;
            try mappings.append(a, .{ .repository = argv[i][0..split], .path = argv[i][split + 1 ..] });
        } else if (!capturing and eq(argv[i], "--historical")) {
            mode = .historical;
        } else if (!capturing and eq(argv[i], "--json")) {
            json = true;
        } else return error.InvalidArguments;
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, argv[2], a, .limited(8 * 1024 * 1024));
    if (capturing) {
        const layout = try workspace.parseLayout(a, bytes);
        try emit(a, io, try workspace.capture(a, io, layout, mappings.items));
        return 0;
    }
    const manifest = try workspace.parseManifest(a, bytes);
    const report = try workspace.verify(a, io, manifest, .{ .mode = mode, .mappings = mappings.items });
    const hash = workspace.digest(bytes);
    if (json) {
        try emit(a, io, .{
            .schema_version = report.schema_version,
            .manifest_sha256 = hash[0..hash.len],
            .mode = report.mode,
            .passed = report.passed,
            .repositories = report.repositories,
        });
    } else {
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{s} check of {s}\n", .{ @tagName(mode), argv[2] });
        for (report.repositories) |repo| {
            try out.writer.print("{s}  {s}  {s}", .{ repo.failure orelse "OK", repo.repository, repo.recorded_revision });
            if (repo.failed_entry) |path| try out.writer.print("  {s}", .{path});
            if (repo.observed_head) |head| if (!eq(head, repo.recorded_revision))
                try out.writer.print("  HEAD {s}", .{head});
            try out.writer.writeByte('\n');
        }
        try std.Io.File.stdout().writeStreamingAll(io, out.written());
    }
    return if (report.passed) 0 else 1;
}

pub fn main(init: std.process.Init) void {
    const code = execute(init) catch |err| {
        std.debug.print("zig-workspace-check: {s}\n", .{@errorName(err)});
        if (err == error.InvalidArguments) std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    if (code != 0) std.process.exit(code);
}
