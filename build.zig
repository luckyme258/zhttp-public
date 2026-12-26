const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zhttp = b.addModule("zhttp", .{
        .root_source_file = b.path("src/zhttp.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 五个示例（ping/echo/files/bench/app_guard）：既是用法文档，也是「框架通用性」的闸门（产品已拆到 luckyme258/likebox）。
    // 它们只允许用 src/ 暴露的公开接口，不许碰内部实现。
    const examples = [_][]const u8{ "ping", "echo", "files", "bench", "app_guard" };
    inline for (examples) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/" ++ name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zhttp", .module = zhttp },
                },
            }),
        });
        b.installArtifact(exe);

        const run_step = b.step("run-" ++ name, "Run examples/" ++ name ++ ".zig");
        const run_cmd = b.addRunArtifact(exe);
        run_cmd.step.dependOn(b.getInstallStep());
        run_step.dependOn(&run_cmd.step);
    }

    const unit_tests = b.addTest(.{ .root_module = zhttp });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
