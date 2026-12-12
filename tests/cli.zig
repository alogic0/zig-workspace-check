//! Isolated caller tests. Run the installed interface from disposable working
//! directories without consulting any checkout outside the test.
const std = @import("std");
const workspace = @import("workspace_check");
const cli = @import("test_options").cli;
const t = std.testing;
const io = t.io;
const Text = []const u8;

const Fixture = struct {
    a: std.mem.Allocator,
    dir: std.Io.Dir,

    fn command(f: Fixture, expected: u8, args: []const Text) !Text {
        var environment = std.process.Environ.Map.init(f.a);
        defer environment.deinit();
        try environment.put("GIT_CONFIG_NOSYSTEM", "1");
        try environment.put("GIT_CONFIG_GLOBAL", "/dev/null");
        // Poison inherited Git selection for the CLI, leaving setup untouched.
        if (std.mem.eql(u8, args[0], cli))
            try environment.put("GIT_DIR", "missing-parent.git");
        const result = try std.process.run(f.a, io, .{
            .argv = args,
            .environ_map = &environment,
            .cwd = .{ .dir = f.dir },
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(16 * 1024),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } },
        });
        if (result.term != .exited or result.term.exited != expected) {
            std.debug.print("command failed {s}: {s} {s}\n", .{ args[1], result.stdout, result.stderr });
            return error.UnexpectedCommandStatus;
        }
        if (expected == 2) try t.expectEqualStrings("", result.stdout);
        return result.stdout;
    }

    fn write(f: Fixture, path: Text, bytes: Text) !void {
        try f.dir.writeFile(io, .{ .sub_path = path, .data = bytes });
    }

    fn initRepo(f: Fixture, path: Text, format: Text) !void {
        _ = try f.command(0, &.{ "git", "init", "--quiet", "--template=", format, path });
    }

    fn commit(f: Fixture, root: Text, name: Text, data: Text) !Text {
        try f.write(try std.fs.path.join(f.a, &.{ root, name }), data);
        _ = try f.command(0, &.{ "git", "-C", root, "add", "--", name });
        try f.write("message", "Record a synthetic fixture\n");
        var buf: [4096]u8 = undefined;
        const message = buf[0..try f.dir.realPathFile(io, "message", &buf)];
        _ = try f.command(0, &.{ "git", "-C", root, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-F", message });
        try f.dir.deleteFile(io, "message");
        return std.mem.trimEnd(u8, try f.command(0, &.{ "git", "-C", root, "rev-parse", "HEAD" }), "\n");
    }
};

const Receipt = struct {
    schema_version: u32,
    manifest_sha256: Text,
    mode: workspace.Mode,
    passed: bool,
    repositories: []const workspace.Observation,
};

test "capture and relocate two repositories, reject live drift, verify historical pins and file contents" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = Fixture{ .a = a, .dir = tmp.dir };
    try f.initRepo("app", "--object-format=sha1");
    const app = try f.commit("app", "input file", "hello\n");
    try f.initRepo("second", "--object-format=sha256");
    const lib = try f.commit("second", "other", "second");
    try f.write("layout.json",
        \\{"schema_version":1,"repositories":[
        \\  {"repository":"app","path":"app","files":["input file"]},
        \\  {"repository":"lib","path":"lib"}
        \\]}
    );
    const lock = try f.command(0, &.{ cli, "capture", "layout.json", "--map", "lib=second" });
    try f.write("lock.json", lock);
    const pins = try workspace.parseManifest(a, lock);
    try t.expectEqualStrings(app, pins.repositories[0].revision);
    try t.expectEqualStrings(lib, pins.repositories[1].revision);
    try t.expectEqualStrings("lib", pins.repositories[1].path);
    try t.expectEqualStrings("5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03", pins.repositories[0].files[0].sha256);
    const mapped = &[_]Text{ cli, "check", "lock.json", "--map", "lib=second", "--json" };
    const first = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(0, mapped), .{});
    try t.expect(first.passed and first.mode == .checkout and first.repositories.len == 2);
    try t.expect(first.repositories[1].observed_clean.?);
    try t.expectEqualStrings(lib, first.repositories[1].observed_head.?);
    try t.expectEqualStrings(&workspace.digest(lock), first.manifest_sha256);
    _ = try f.command(2, &.{ cli, "check", "lock.json" });
    _ = try f.command(2, &.{ cli, "check", "lock.json", "--map", "unknown=second" });
    _ = try f.command(2, &.{ cli, "check", "lock.json", "--map", "lib=second", "--map", "lib=second" });
    _ = try f.command(2, &.{ cli, "check", "lock.json", "--map", "lib=./app" });
    // A local config cannot hide untracked files.
    _ = try f.command(0, &.{ "git", "-C", "app", "config", "status.showUntrackedFiles", "no" });
    try f.write("app/extra", "untracked");
    _ = try f.command(2, &.{ cli, "capture", "layout.json", "--map", "lib=second" });
    const dirty = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(1, mapped), .{});
    try t.expect(!dirty.passed and !dirty.repositories[0].observed_clean.?);
    try t.expectEqualStrings("SourceWorktreeDirty", dirty.repositories[0].failure.?);
    try tmp.dir.deleteFile(io, "app/extra");
    _ = try f.commit("app", "input file", "changed");
    const stale = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(1, mapped), .{});
    try t.expectEqualStrings("SourceRevisionDrift", stale.repositories[0].failure.?);
    try f.write("app/.git/HEAD", "ref: refs/heads/unborn\n");
    const history = &[_]Text{ cli, "check", "lock.json", "--map", "lib=second", "--json", "--historical" };
    const old = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(0, history), .{});
    try t.expect(old.passed and old.mode == .historical and old.repositories[0].observed_head == null);
    var changed = pins.repositories[0];
    changed.files = &.{.{ .path = "input file", .sha256 = &workspace.digest("changed") }};
    try f.write("lock.json", try std.json.Stringify.valueAlloc(a, workspace.Manifest{
        .schema_version = 1,
        .repositories = &.{ changed, pins.repositories[1] },
    }, .{}));
    const corrupt = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(1, history), .{});
    try t.expectEqualStrings("FileDigestDrift", corrupt.repositories[0].failure.?);
    try t.expectEqualStrings("input file", corrupt.repositories[0].failed_entry.?);
    changed.revision = &@as([40]u8, @splat('0'));
    try f.write("lock.json", try std.json.Stringify.valueAlloc(a, workspace.Manifest{
        .schema_version = 1,
        .repositories = &.{ changed, pins.repositories[1] },
    }, .{}));
    const absent = try std.json.parseFromSliceLeaky(Receipt, a, try f.command(1, history), .{});
    try t.expectEqualStrings("GitCheckFailed", absent.repositories[0].failure.?);
}

test "gitlinks require exact mode, recorded commit and initialized child at checkout" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = Fixture{ .a = a, .dir = tmp.dir };
    try f.initRepo("host", "--object-format=sha1");
    try f.initRepo("host/deps/core", "--object-format=sha1");
    const embedded = try f.commit("host/deps/core", "file", "submodule");
    const entry = try a.print("160000,{s},deps/core", .{embedded});
    _ = try f.command(0, &.{ "git", "-C", "host", "update-index", "--add", "--cacheinfo", entry });
    const parent = try f.commit("host", "file", "host");
    try f.write("layout.json",
        \\{"schema_version":1,"repositories":[{"repository":"host","path":"host","gitlinks":["deps/core"]}]}
    );
    const lock = try f.command(0, &.{ cli, "capture", "layout.json" });
    try f.write("lock.json", lock);
    var host = (try workspace.parseManifest(a, lock)).repositories[0];
    try t.expectEqualStrings(embedded, host.gitlinks[0].revision);
    _ = try f.command(0, &.{ cli, "check", "lock.json" });
    _ = try f.commit("host/deps/core", "file", "new child");
    _ = try f.command(1, &.{ cli, "check", "lock.json" });
    _ = try f.command(0, &.{ cli, "check", "lock.json", "--historical" });
    try tmp.dir.rename("host/deps/core", tmp.dir, "other", io);
    try tmp.dir.createDirPath(io, "host/deps/core");
    _ = try f.command(1, &.{ cli, "check", "lock.json" });
    const mapping = workspace.Mapping{ .repository = "host", .path = try tmp.dir.realPathFileAlloc(io, "host", a) };
    for ([_]Text{ "deps/core", "file" }, [_]Text{ "GitlinkDrift", "ExpectedGitlink" }) |path, failure| {
        host.gitlinks = &.{.{ .path = path, .revision = parent }};
        const report = try workspace.verify(a, io, .{ .schema_version = 1, .repositories = &.{host} }, .{ .mode = .historical, .mappings = &.{mapping} });
        try t.expect(!report.passed);
        try t.expectEqualStrings(failure, report.repositories[0].failure.?);
    }
}
