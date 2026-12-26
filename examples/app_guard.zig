const std = @import("std");
const zhttp = @import("zhttp");

const Store = struct { n: u32 = 0 };
/// 故意用另一个类型：`ctx.app(Wrong)` 必须当场炸，并且打印两端类型名。
const Wrong = struct { n: u32 = 0 };

var g_store: Store = .{ .n = 5 };

fn okHandler(ctx: *zhttp.Ctx) anyerror!void {
    const s = ctx.app(Store);
    try ctx.res.json(.{ .n = s.n });
}

fn badHandler(ctx: *zhttp.Ctx) anyerror!void {
    const w = ctx.app(Wrong);
    try ctx.res.json(.{ .n = w.n });
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.get("/ok", okHandler);
    try r.get("/bad", badHandler);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    try zhttp.runWith(gpa, io, (zhttp.Config{
        .host = "127.0.0.1",
        .port = 8790,
        .graceful_shutdown = true,
    }).withApp(&g_store), register);
}
