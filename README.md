# zig-workspace-check

Record the Git revisions used by a build across multiple local repositories.
Check them again in CI or on a second machine. Optionally verify submodule
commits and the SHA-256 of selected committed files.

The CLI and the `workspace_check` Zig module use the Zig standard library and
the local Git executable. Tested on Linux with Zig 0.17.1 and Git 2.43.
This project is MIT licensed.

## Try it

From a clean checkout, run

```sh
zig build
bin=zig-out/bin/zig-workspace-check
"$bin" capture examples/layout.json > zig-out/manifest.json
"$bin" check zig-out/manifest.json
"$bin" check zig-out/manifest.json --historical --json
```

The included layout records this repository and two files. Keep the output
outside the tracked tree or in an ignored directory. Shell redirection creates
the output file before capture checks for untracked files.

For a service and a separate library, save a layout like this one.

```json
{
  "schema_version": 1,
  "repositories": [
    {
      "repository": "service",
      "path": "src/service",
      "gitlinks": ["deps/codec"],
      "files": ["config/defaults.json"]
    },
    { "repository": "library", "path": "src/library" }
  ]
}
```

```sh
zig-workspace-check capture layout.json > manifest.json
zig-workspace-check check manifest.json --json
zig-workspace-check check manifest.json --map library=../library
```

All repository paths are absolute or relative to the process working
directory. Repeat `--map NAME=PATH` on either command to use a different
checkout location. The manifest retains the original logical paths.
Duplicate names, duplicate paths, aliases to the same root, duplicate
overrides and unknown repositories are rejected. Use UTF-8 names without
`=` and slash-separated paths inside repositories. A selected entry must
be a literal, nonempty, relative path with no `.` or `..` components.

## What gets checked

- **Capture** requires clean checkouts. It records a full lowercase SHA-1 or
  SHA-256 commit ID in each repository's `revision`, expands `gitlinks` to
  objects with `path` and `revision`, and expands `files` to objects with
  `path` and `sha256`. It verifies those pins before emitting the manifest.
- **Check** requires each configured path to be a Git working tree root.
  HEAD must match the pinned commit and Git status must be clean, including
  untracked files and submodule changes. The checker repeats the live checks
  after a successful first pass. A selected submodule must be initialized,
  clean and at the commit stored in its parent's gitlink.
- **Historical check** requires the pinned commit object in each local
  repository. It checks gitlinks against the pinned parent tree without
  requiring any child checkout. Live HEAD and cleanliness are unobserved and
  appear as `null`. Use this mode to inspect a previous run.
- In both modes files are hashed from the pinned Git tree. Only regular files
  are accepted. For example, a Git LFS pointer hashes the committed pointer
  bytes. Gitlinks must have mode `160000`. Add a child as its own repository
  if its commit object must also be present during historical verification.

Check writes one line per repository, or a JSON receipt with `--json`.
The receipt includes `passed`, `mode`, a SHA-256 over the original manifest
bytes and each repository's observations. On a failure, see `failure` and
`failed_entry`. A failed Git command can mean a missing object, a shallow
checkout or a local Git error. Exit 0 means success, 1 a failed verification
and 2 a usage, input, path resolution or capture error.

## Library

For a local checkout, add `.workspace_check = .{ .path = "../zig-workspace-check" }`
to the dependencies in `build.zig.zon`. The [sample caller](tests/package) uses
this approach. To consume a source archive instead, copy the archive to the
root of a fresh project and run `zig fetch --save=workspace_check file:provider.tar.gz`
with its actual filename. Commit the resulting package hash and keep the archive
available at the recorded location.

In a Zig build script, import the dependency's `workspace_check` module.

```zig
const dep = b.dependency("workspace_check", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("workspace_check", dep.module("workspace_check"));
```

Use a caller-owned arena and keep the input bytes alive for the report's
lifetime. An example caller can reject a workspace before starting a build.

```zig
const std = @import("std");
const workspace = @import("workspace_check");

pub fn requireClean(io: std.Io, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest = try workspace.parseManifest(a, bytes);
    const report = try workspace.verify(a, io, manifest, .{});
    if (!report.passed) return error.WorkspaceDrift;
}
```

Use `parseLayout` and `capture(allocator, io, layout, mappings)` to create a
manifest. Both CLI and library use the same schema and validation logic.

## Boundaries

Use trusted manifests and local repositories. The checker runs Git with
local repository configuration, disables optional Git locks, discards
inherited repository overrides and disables Git transport. Global and
system Git settings are excluded, so global ignore patterns do not apply.
Checkouts with custom filters may require repository-local configuration.
A clean status follows Git's view, including its ignore and index rules.
The checks do not lock repositories against concurrent changes, authenticate
the manifest, run a build or prove the reproducibility of its output.

CLI inputs are limited to 8 MiB. Each Git invocation has a 30 second timeout,
a 64 MiB stdout limit and a 64 KiB stderr limit. Keep individual blobs and
status output within those limits.

## Development

```sh
zig build test check
zig build test check -Doptimize=ReleaseSafe
(cd tests/package && zig build test)
```

Tests create disposable repositories, including a nested gitlink, and cover
remapping, drift, missing history, dirty worktrees and altered digests.
