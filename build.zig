const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const library = b.addModule("workspace_check", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{
        .name = "zig-workspace-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "workspace_check", .module = library }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run.has_side_effects = true;
    b.step("run", "Run the workspace checker").dependOn(&run.step);
    const check = b.step("check", "Compile the executable and check formatting");
    check.dependOn(&exe.step);
    check.dependOn(&b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("tests") },
        .check = true,
    }).step);

    const integration = b.createModule(.{
        .root_source_file = b.path("tests/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "workspace_check", .module = library }},
    });
    const options = b.addOptions();
    options.addOptionPath("cli", exe.getEmittedBin());
    integration.addOptions("test_options", options);
    const test_step = b.step("test", "Run policy tests and exercise the CLI with disposable Git repositories");
    for ([_]*std.Build.Module{ library, integration }) |module| {
        const tests = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        tests.has_side_effects = true;
        test_step.dependOn(&tests.step);
    }
}
