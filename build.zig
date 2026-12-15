const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // libdrm C bindings (translate-c replaces the removed @cImport builtin)
    const drm_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/drm.h"),
        .target = target,
        .optimize = optimize,
    });
    drm_c.linkSystemLibrary("drm", .{});
    const drm_c_mod = drm_c.createModule();

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "drm_c", .module = drm_c_mod }},
    });
    exe_mod.linkSystemLibrary("drm", .{});

    const exe = b.addExecutable(.{
        .name = "nebula-drm",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run nebula-drm").dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{ .root_module = exe_mod });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(unit_tests).step);
}
