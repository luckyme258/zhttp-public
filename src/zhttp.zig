//! zhttp —— 一个最小、通用的 Zig HTTP 服务框架（Zig 0.17.x）。
//!
//! 设计取向：契约小、无隐藏分配、编译期能查出问题。
//! 见 CONTRACT.md 的红线与禁止项。
//!
//! 最小用法：
//! ```zig
//! fn ping(ctx: *zhttp.Ctx) !void {
//!     try ctx.res.json(.{ .pong = true });
//! }
//!
//! pub fn main() !void { ... }   // 见 examples/ping.zig
//! ```
const std = @import("std");

pub const Ctx = @import("ctx.zig").Ctx;
pub const Request = @import("request.zig").Request;
pub const Response = @import("response.zig").Response;
pub const Router = @import("router.zig").Router;
pub const Params = @import("router.zig").Params;
pub const Handler = @import("router.zig").Handler;
pub const Config = @import("server.zig").Config;
pub const server = @import("server.zig");
pub const static = @import("static.zig");
pub const multipart = @import("multipart.zig");
/// 错误页统一出口（Z-15）：`errors.render(ctx, errors.not_found)`。
pub const errors = @import("errors.zig");
pub const percentDecode = @import("request.zig").percentDecode;

pub const run = @import("server.zig").run;

/// 不打端口的测试客户端（Z-09）：直接构造 Ctx 调路由，CI 里不占端口、不需 sleep。
/// 用法：`var c = zhttp.testing.Client.init(io, &router); const r = try c.get("/ping");`
pub const testing = @import("testclient.zig");

/// 请求优雅退出（会停 accept、让 run 返回）；应用可以在自己的路由里调，测试也用它。
pub const requestShutdown = server.requestShutdown;
pub const shutdownRequested = server.shutdownRequested;

/// 便捷入口：建 Router → 交给调用方注册 → 跑起来。
/// 想复用 Router（例如测试）就直接用 Router.init + server.run。
pub fn runWith(
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,
    comptime register: fn (router: *Router) anyerror!void,
) !void {
    // 自证钩子由调用方在 Config 里打开（examples/bench.zig 就是这么做的），框架不读环境变量。
    var r = Router.init(gpa);
    defer r.deinit();
    try register(&r);
    try run(gpa, io, &r, config);
}

test {
    _ = @import("testclient.zig");
    _ = @import("errors.zig");
    _ = @import("router.zig");
    _ = @import("request.zig");
    _ = @import("multipart.zig");
}
