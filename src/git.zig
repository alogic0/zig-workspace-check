//! Read-only Git operations. The allocator belongs to the current probe's arena.
const std = @import("std");

const Text = []const u8;
const Git = @This();
const eq = std.mem.eql;

allocator: std.mem.Allocator,
io: std.Io,
path: Text,

/// Avoid inherited GIT_DIR, GIT_WORK_TREE and index settings silently
/// selecting another checkout. Git still uses the local repository config.
fn run(self: Git, args: []const Text) !Text {
    const a = self.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_ALLOW_PROTOCOL", "");
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_TERMINAL_PROMPT", "0");
    var argv: std.ArrayList(Text) = .empty;
    try argv.appendSlice(a, &.{
        "git", "--no-optional-locks",  "--no-replace-objects", "--literal-pathspecs",
        "-c",  "core.fsmonitor=false", "-c",                   "core.untrackedCache=false",
        "-C",  self.path,
    });
    try argv.appendSlice(a, args);
    const result = try std.process.run(a, self.io, .{
        .argv = argv.items,
        .environ_map = &env,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } },
    });
    if (result.term != .exited or result.term.exited != 0) return error.GitCheckFailed;
    return result.stdout;
}

pub fn root(self: Git) !void {
    // An empty submodule directory would otherwise resolve to the parent.
    if (!eq(u8, try self.run(&.{ "rev-parse", "--is-inside-work-tree", "--show-prefix" }), "true\n\n"))
        return error.ExpectedWorktreeRoot;
}

pub fn head(self: Git) !Text {
    return std.mem.trimEnd(u8, try self.run(&.{ "rev-parse", "--verify", "HEAD" }), "\n");
}

pub fn clean(self: Git) !bool {
    const status = try self.run(&.{
        "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none",
    });
    return status.len == 0;
}

pub fn checkCommit(self: Git, revision: Text) !void {
    const format = try self.run(&.{ "rev-parse", "--show-object-format" });
    if (!eq(u8, format, if (revision.len == 40) "sha1\n" else "sha256\n"))
        return error.ObjectFormatMismatch;
    if (!eq(u8, try self.run(&.{ "cat-file", "-t", revision }), "commit\n"))
        return error.ExpectedCommit;
}

/// Match one exact tree entry and mode, including paths containing spaces.
fn entry(self: Git, commit: Text, path: Text, kind: enum { gitlink, file }) !Text {
    const row = try self.run(&.{ "ls-tree", "--full-tree", "-z", commit, "--", path });
    const split = std.mem.indexOfScalar(u8, row, '\t') orelse return error.TreeEntryMissing;
    if (row.len != split + 2 + path.len or row[row.len - 1] != 0 or
        !eq(u8, row[split + 1 .. row.len - 1], path)) return error.UnexpectedTreeEntry;
    const header = row[0..split];
    const sep = std.mem.lastIndexOfScalar(u8, header, ' ') orelse return error.UnexpectedTreeEntry;
    const mode = header[0..sep];
    switch (kind) {
        .gitlink => if (!eq(u8, mode, "160000 commit")) return error.ExpectedGitlink,
        .file => if (!eq(u8, mode, "100644 blob") and !eq(u8, mode, "100755 blob")) return error.ExpectedRegularFile,
    }
    return header[sep + 1 ..];
}

pub fn gitlink(self: Git, commit: Text, path: Text) !Text {
    return self.entry(commit, path, .gitlink);
}

pub fn checkChild(self: Git, path: Text, revision: Text) !void {
    const child = Git{
        .allocator = self.allocator,
        .io = self.io,
        .path = try std.fs.path.join(self.allocator, &.{ self.path, path }),
    };
    try child.root();
    if (!eq(u8, revision, try child.head())) return error.GitlinkDrift;
    if (!try child.clean()) return error.DirtySubmodule;
}

/// Raw committed bytes, independent of working tree filters and line endings.
pub fn fileDigest(self: Git, commit: Text, path: Text) ![64]u8 {
    const blob = try self.entry(commit, path, .file);
    return digest(try self.run(&.{ "cat-file", "blob", blob }));
}

pub fn digest(bytes: Text) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
