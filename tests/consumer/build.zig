const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zig_app", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "zig-app-consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zig_app", .module = dep.module("zig_app") }},
        }),
    });
    b.default_step.dependOn(&b.addRunArtifact(exe).step);
}
