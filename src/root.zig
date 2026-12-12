//! Capture and verify a set of Git working trees.
//! Use a caller-owned arena. Returned values borrow input strings and arena memory.
const std = @import("std");
const Git = @import("git.zig");
const A = std.mem.Allocator;
const Text = []const u8;

pub const digest = Git.digest;
pub const Mode = enum { checkout, historical };
pub const Mapping = struct { repository: Text, path: Text };
pub const Options = struct { mode: Mode = .checkout, mappings: []const Mapping = &.{} };

pub const Request = struct {
    repository: Text,
    path: Text,
    gitlinks: []const Text = &.{},
    files: []const Text = &.{},
};
pub const Layout = struct { schema_version: u32, repositories: []const Request };
pub const File = struct { path: Text, sha256: Text };
pub const Gitlink = struct { path: Text, revision: Text };
pub const Source = struct {
    repository: Text,
    path: Text,
    revision: Text,
    gitlinks: []const Gitlink = &.{},
    files: []const File = &.{},
};
pub const Manifest = struct { schema_version: u32, repositories: []const Source };

pub const Observation = struct {
    repository: Text,
    path: Text,
    recorded_revision: Text,
    observed_head: ?Text = null,
    observed_clean: ?bool = null,
    failure: ?Text = null,
    failed_entry: ?Text = null,
};
pub const Report = struct {
    schema_version: u32 = 1,
    mode: Mode,
    passed: bool,
    repositories: []const Observation,
};

fn eq(a: Text, b: Text) bool {
    return std.mem.eql(u8, a, b);
}

fn lowerHex(value: Text, length: usize) bool {
    if (value.len != length) return false;
    for (value) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn validRevision(value: Text) bool {
    return lowerHex(value, 40) or lowerHex(value, 64);
}

fn validText(value: Text) bool {
    return std.mem.trim(u8, value, " ").len != 0 and
        std.mem.indexOfAny(u8, value, "\x00\r\n\t") == null and std.unicode.utf8ValidateSlice(value);
}

fn relativePath(value: Text) bool {
    if (!validText(value) or std.mem.indexOfScalar(u8, value, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..")) return false;
    }
    return true;
}

fn unique(map: *std.StringHashMap(void), name: Text) !void {
    if ((try map.getOrPut(name)).found_existing) return error.DuplicateEntry;
}

fn validate(a: A, document: anytype) !void {
    if (document.schema_version != 1) return error.UnsupportedSchema;
    if (document.repositories.len == 0) return error.EmptyWorkspace;
    var names = std.StringHashMap(void).init(a);
    var paths = std.StringHashMap(void).init(a);
    var entries = std.StringHashMap(void).init(a);
    for (document.repositories) |repo| {
        if (!validText(repo.repository) or std.mem.indexOfScalar(u8, repo.repository, '=') != null or
            !validText(repo.path)) return error.InvalidRepository;
        try unique(&names, repo.repository);
        try unique(&paths, repo.path);
        if (@TypeOf(repo) == Source and !validRevision(repo.revision)) return error.InvalidRevision;
        entries.clearRetainingCapacity();
        inline for (.{ repo.gitlinks, repo.files }) |items| {
            for (items) |item| {
                const path = if (@TypeOf(item) == Text) item else item.path;
                if (!relativePath(path)) return error.InvalidEntryPath;
                try unique(&entries, path);
                if (@TypeOf(item) == Gitlink and
                    (!validRevision(item.revision) or item.revision.len != repo.revision.len)) return error.InvalidRevision;
                if (@TypeOf(item) == File and !lowerHex(item.sha256, 64)) return error.InvalidDigest;
            }
        }
    }
}

pub fn parseManifest(a: A, bytes: Text) !Manifest {
    const value = try std.json.parseFromSliceLeaky(Manifest, a, bytes, .{});
    try validate(a, value);
    return value;
}

pub fn parseLayout(a: A, bytes: Text) !Layout {
    const value = try std.json.parseFromSliceLeaky(Layout, a, bytes, .{});
    try validate(a, value);
    return value;
}

/// Reject duplicate mappings, unknown names and path aliases after relocation.
fn resolve(a: A, io: std.Io, repositories: anytype, mappings: []const Mapping) ![]Text {
    var overrides = std.StringHashMap(Text).init(a);
    for (mappings) |mapping| {
        if (!validText(mapping.path)) return error.InvalidMapping;
        const slot = try overrides.getOrPut(mapping.repository);
        if (slot.found_existing) return error.DuplicateMapping;
        slot.value_ptr.* = mapping.path;
    }
    const paths = try a.alloc(Text, repositories.len);
    for (repositories, paths) |repo, *path| {
        path.* = if (overrides.fetchRemove(repo.repository)) |item| item.value else repo.path;
    }
    if (overrides.count() > 0) return error.UnknownRepository;
    var roots = std.StringHashMap(void).init(a);
    for (paths) |path| {
        const canonical = try std.Io.Dir.cwd().realPathFileAlloc(io, path, a);
        try unique(&roots, canonical);
    }
    return paths;
}

fn checkCheckout(repo: Git, obs: *Observation) !void {
    obs.observed_head = try repo.head();
    obs.observed_clean = try repo.clean();
    if (!eq(obs.observed_head.?, obs.recorded_revision)) return error.SourceRevisionDrift;
    if (!obs.observed_clean.?) return error.SourceWorktreeDirty;
}

fn inspect(a: A, io: std.Io, mode: Mode, repo: Source, obs: *Observation, final: bool) !void {
    const git = Git{ .allocator = a, .io = io, .path = obs.path };
    try git.root();
    if (!final) try git.checkCommit(repo.revision);
    if (mode == .checkout) try checkCheckout(git, obs);
    for (repo.gitlinks) |link| {
        obs.failed_entry = link.path;
        if (!final and !eq(link.revision, try git.gitlink(repo.revision, link.path)))
            return error.GitlinkDrift;
        if (mode == .checkout) try git.checkChild(link.path, link.revision);
        obs.failed_entry = null;
    }
    if (!final) for (repo.files) |file| {
        obs.failed_entry = file.path;
        // Release each blob before asking Git for the next.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const reader = Git{ .allocator = scratch.allocator(), .io = io, .path = obs.path };
        if (!eq(file.sha256, &try reader.fileDigest(repo.revision, file.path)))
            return error.FileDigestDrift;
        obs.failed_entry = null;
    };
}

/// Invalid documents or mappings return errors. A per-repository failure is
/// recorded in the report, so always check report.passed before continuing.
pub fn verify(a: A, io: std.Io, manifest: Manifest, options: Options) !Report {
    try validate(a, manifest);
    const paths = try resolve(a, io, manifest.repositories, options.mappings);
    const observations = try a.alloc(Observation, paths.len);
    var passed = true;
    for (manifest.repositories, paths, observations) |source, path, *obs| {
        obs.* = .{ .repository = source.repository, .path = path, .recorded_revision = source.revision };
    }
    // Re-observe checkouts after the full walk. A concurrent edit during a
    // slow probe must not turn an older success into a current attestation.
    for ([_]bool{ false, true }) |final| {
        if (final and (options.mode == .historical or !passed)) break;
        for (manifest.repositories, observations) |source, *obs| {
            inspect(a, io, options.mode, source, obs, final) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                obs.failure = @errorName(err);
                passed = false;
            };
        }
    }
    return .{ .mode = options.mode, .passed = passed, .repositories = observations };
}

/// Capture clean, initialized checkouts. Keep logical paths in the manifest
/// even when reading through local overrides.
pub fn capture(a: A, io: std.Io, layout: Layout, mappings: []const Mapping) !Manifest {
    try validate(a, layout);
    const paths = try resolve(a, io, layout.repositories, mappings);
    const sources = try a.alloc(Source, paths.len);
    for (layout.repositories, paths, sources) |request, path, *source| {
        const git = Git{ .allocator = a, .io = io, .path = path };
        try git.root();
        if (!try git.clean()) return error.SourceWorktreeDirty;
        const commit = try git.head();
        const links = try a.alloc(Gitlink, request.gitlinks.len);
        for (request.gitlinks, links) |name, *link| {
            link.* = .{ .path = name, .revision = try git.gitlink(commit, name) };
        }
        const files = try a.alloc(File, request.files.len);
        for (request.files, files) |name, *file| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const reader = Git{ .allocator = scratch.allocator(), .io = io, .path = path };
            file.* = .{ .path = name, .sha256 = try a.dupe(u8, &try reader.fileDigest(commit, name)) };
        }
        source.* = .{
            .repository = request.repository,
            .path = request.path,
            .revision = commit,
            .gitlinks = links,
            .files = files,
        };
    }
    const manifest = Manifest{ .schema_version = 1, .repositories = sources };
    const report = try verify(a, io, manifest, .{ .mappings = mappings });
    if (!report.passed) return error.CaptureVerificationFailed;
    return manifest;
}

test "reject ambiguous layouts, traversal and conflicting entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnsupportedSchema, parseLayout(a,
        \\{"schema_version":2,"repositories":[]}
    ));
    try std.testing.expectError(error.EmptyWorkspace, parseLayout(a,
        \\{"schema_version":1,"repositories":[]}
    ));
    try std.testing.expectError(error.DuplicateEntry, parseLayout(a,
        \\{"schema_version":1,"repositories":[{"repository":"x","path":"a"},{"repository":"x","path":"b"}]}
    ));
    try std.testing.expectError(error.DuplicateEntry, parseLayout(a,
        \\{"schema_version":1,"repositories":[{"repository":"x","path":"a","files":["sub"],"gitlinks":["sub"]}]}
    ));
    try std.testing.expectError(error.InvalidEntryPath, parseLayout(a,
        \\{"schema_version":1,"repositories":[{"repository":"x","path":"a","files":["../secret"]}]}
    ));
    for ([_]Text{ "", "/absolute", "foo/./bar", "a//b", "a/", "a\\b", "\x00" }) |bad|
        try std.testing.expect(!relativePath(bad));
}

test "manifest pins must be full lowercase hexadecimal IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidRevision, parseManifest(arena.allocator(),
        \\{"schema_version":1,"repositories":[{"repository":"x","path":"a","revision":"HEAD"}]}
    ));
    try std.testing.expectError(error.InvalidDigest, parseManifest(arena.allocator(),
        \\{"schema_version":1,"repositories":[{"repository":"x","path":"a","revision":"1111111111111111111111111111111111111111","files":[{"path":"a","sha256":"no"}]}]}
    ));
    try std.testing.expect(validRevision(&@as([40]u8, @splat('a'))));
    try std.testing.expect(validRevision(&@as([64]u8, @splat('f'))));
    try std.testing.expect(!validRevision(&@as([40]u8, @splat('A'))));
}
