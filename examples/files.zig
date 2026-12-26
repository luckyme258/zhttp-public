//! 静态文件示例。
//! 跑：zig build run-files
//!   http://127.0.0.1:8097/            → 一页说明
//!   http://127.0.0.1:8097/files/README.md
const std = @import("std");
const zhttp = @import("zhttp");

fn index(ctx: *zhttp.Ctx) !void {
    try ctx.res.html(
        \\<!doctype html><meta charset="utf-8">
        \\<title>zhttp files demo</title>
        \\<h1>静态文件示例</h1>
        \\<p><a href="/files/README.md">/files/README.md</a></p>
        \\<p><a href="/files/build.zig">/files/build.zig</a></p>
    );
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.get("/", index);
    // 目录按相对当前工作目录解析；路径穿越会被拒绝
    try r.get("/files/*path", zhttp.static.serve("."));
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    try zhttp.runWith(gpa, threaded.io(), .{ .port = 8097 }, register);
}
