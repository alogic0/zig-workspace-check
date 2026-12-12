const std = @import("std");
const workspace = @import("workspace_check");

test "a consumer can load a multi-repository snapshot without Git or a checkout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try workspace.parseManifest(arena.allocator(),
        \\{"schema_version":1,"repositories":[
        \\  {"repository":"parser","path":"deps/parser","revision":"1234567890123456789012345678901234567890"},
        \\  {"repository":"editor","path":"ui","revision":"0123456789012345678901234567890123456789",
        \\   "gitlinks":[{"path":"lib/parser","revision":"1234567890123456789012345678901234567890"}]}
        \\]}
    );
    try std.testing.expectEqual(2, manifest.repositories.len);
    try std.testing.expectEqualStrings(manifest.repositories[0].revision, manifest.repositories[1].gitlinks[0].revision);
    try std.testing.expectError(error.InvalidRevision, workspace.parseManifest(arena.allocator(),
        \\{"schema_version":1,"repositories":[{"repository":"editor","path":"ui","revision":"HEAD"}]}
    ));
}
