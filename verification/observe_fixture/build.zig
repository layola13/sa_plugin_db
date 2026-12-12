//! Only used by the private workspace observer test. The owner copies the
//! repository's exact src/plugin_api.zig into the disposable source tree.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const root = b.createModule(.{ .root_source_file = b.path("src/plugin.zig"), .target = target, .optimize = optimize });
    root.addImport("plugin_api", b.createModule(.{ .root_source_file = b.path("src/plugin_api.zig"), .target = target, .optimize = optimize }));
    b.installArtifact(b.addLibrary(.{ .name = "ownedobserver", .root_module = root, .linkage = .dynamic }));
}
