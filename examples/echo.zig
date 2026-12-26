//! 请求体与 query 的示例。
//! 跑：zig build run-echo
//!   curl -X POST -d 'hello' http://127.0.0.1:8098/echo
//!   curl 'http://127.0.0.1:8098/echo?msg=%E4%BD%A0%E5%A5%BD'
const std = @import("std");
const zhttp = @import("zhttp");

/// 原样回显 body
fn echoBody(ctx: *zhttp.Ctx) !void {
    const raw = try ctx.body(1024 * 1024);
    try ctx.res.text(raw);
}

/// 回显 query 参数，验证 percent-decode（中文 tag 要靠它）
fn echoQuery(ctx: *zhttp.Ctx) !void {
    const msg = try ctx.query("msg") orelse "（没有 msg 参数）";
    try ctx.res.json(.{ .msg = msg });
}

/// 解析 JSON body 再序列化回去
fn echoJson(ctx: *zhttp.Ctx) !void {
    const Payload = struct {
        name: []const u8 = "",
        count: i64 = 0,
    };
    const p = try ctx.bodyJson(Payload, 1024 * 1024);
    try ctx.res.json(.{ .ok = true, .name = p.name, .count = p.count });
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.post("/echo", echoBody);
    try r.get("/echo", echoQuery);
    try r.post("/echo-json", echoJson);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    try zhttp.runWith(gpa, threaded.io(), .{ .port = 8098 }, register);
}
