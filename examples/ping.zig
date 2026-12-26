//! 最小的示例：一个路由、一段 JSON。
//! 跑：zig build run-ping   →  curl http://127.0.0.1:8099/ping
const std = @import("std");
const zhttp = @import("zhttp");

fn ping(ctx: *zhttp.Ctx) !void {
    try ctx.res.json(.{ .pong = true });
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.get("/ping", ping);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    try zhttp.runWith(gpa, threaded.io(), .{ .port = 8099 }, register);
}
