//! 验收用基准台（Z-00 的「尺子」）：四条通道 + 一个上传口。
//! 跑：zig build run-bench  →  http://127.0.0.1:8098
//!   GET  /ping                 最小响应
//!   GET  /json                 100 KB JSON（启动时生成一次，全局复用）
//!   GET  /static/app.js        105 KB 前端样本（启动时自己造到 bench/tmp/app.js，不依赖别的仓）
//!   POST /upload               684 KB multipart
//!   GET  /stream               2 MB 流式响应（chunked，边算边发，Z-07）
//!   GET  /streamsized          2 MB 流式响应（已知长度，content-length）
//!   POST /formecho             urlencoded 表单回显（Z-04 的 form() 自证）
//!   GET  /fa/*path            运行时静态根 → src/（Z-12）
//!   GET  /fb/*path            运行时静态根 → examples/（Z-12：同进程两目录）
//!   GET  /__shutdown           触发优雅退出（测试用；正常关服务请 Ctrl-C）
const std = @import("std");
const zhttp = @import("zhttp");

var gpa_global: std.mem.Allocator = undefined;
var json_payload: []const u8 = "";
// 拆仓后本仓不再有 likebox/：静态通道自己造一份样本，别再把别仓路径写死在这里
const STATIC_ROOT = "bench/tmp";
const STATIC_FILE = "bench/tmp/app.js";
const STATIC_BYTES = 105 * 1024;

fn ping(ctx: *zhttp.Ctx) !void {
    try ctx.res.json(.{ .pong = true });
}

fn bigJson(ctx: *zhttp.Ctx) !void {
    try ctx.res.bytes("application/json; charset=utf-8", json_payload);
}

const STREAM_BYTES = 2 * 1024 * 1024;
const STREAM_CHUNK = 64 * 1024;

const StreamState = struct { total: usize };

fn streamBody(out: *std.Io.Writer, packet: ?*anyopaque) anyerror!void {
    const st: *StreamState = @ptrCast(@alignCast(packet.?));
    var chunk: [STREAM_CHUNK]u8 = undefined;
    @memset(&chunk, 'x');
    var left = st.total;
    while (left > 0) {
        const n = @min(left, chunk.len);
        try out.writeAll(chunk[0..n]);
        left -= n;
    }
}

fn stream(ctx: *zhttp.Ctx) !void {
    const st = try ctx.allocator().create(StreamState);
    st.* = .{ .total = STREAM_BYTES };
    try ctx.res.stream("text/plain; charset=utf-8", st, streamBody);
}

fn streamSized(ctx: *zhttp.Ctx) !void {
    const st = try ctx.allocator().create(StreamState);
    st.* = .{ .total = STREAM_BYTES };
    try ctx.res.streamSized("text/plain; charset=utf-8", STREAM_BYTES, st, streamBody);
}

/// Z-15 自证：故意抛一个未识别错误 → 500（HTML 体不带错误名）
fn boom(_: *zhttp.Ctx) anyerror!void {
    return error.Boom;
}
fn formEcho(ctx: *zhttp.Ctx) !void {
    const u = (try ctx.form("u")) orelse "";
    const p2 = (try ctx.form("p")) orelse "";
    const again = (try ctx.form("dup")) orelse "";
    try ctx.res.json(.{ .u = u, .p = p2, .dup = again });
}

fn upload(ctx: *zhttp.Ctx) !void {
    const parts = (try zhttp.multipart.read(ctx, 16 * 1024 * 1024)) orelse return;
    const part = zhttp.multipart.find(parts, "file") orelse {
        ctx.res.setStatus(.bad_request);
        return ctx.res.json(.{ .@"error" = "no file" });
    };
    try ctx.res.json(.{ .bytes = part.data.len, .name = part.name });
}

/// 测试专用：回一个 JSON 然后请求退出（脚本里代替 Ctrl-C 用）
fn shutdown(ctx: *zhttp.Ctx) !void {
    try ctx.res.json(.{ .bye = true });
    zhttp.requestShutdown();
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.get("/ping", ping);
    // 并发压测专用（同一 handler，不同路径，方便服务端分开统计）
    try r.get("/load", ping);
    try r.get("/json", bigJson);
    try r.get("/static/*path", zhttp.static.serve(STATIC_ROOT));
    try r.post("/upload", upload);
    try r.get("/stream", stream);
    try r.get("/streamsized", streamSized);
    try r.post("/formecho", formEcho);
    try r.staticMount("/fa", "src");
    try r.staticMount("/fb", "examples");
    try r.get("/boom", boom);
    // Z-19 自证用：只有 GET 在册，POST 必须回 405 + allow: GET, HEAD
    try r.get("/only-get", ping);
    try r.get("/__shutdown", shutdown);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    gpa_global = gpa;

    // 100 KB 的 JSON：一条 item 约 100 B，放 1000 条
    var items: std.ArrayList(u8) = .empty;
    try items.appendSlice(gpa, "{\"items\":[");
    for (0..1500) |i| {
        if (i != 0) try items.append(gpa, ',');
        try items.appendSlice(gpa, "{\"id\":1234567890,\"name\":\"abcdefghijklmnopqrstuvwxyz\",\"ok\":true,\"n\":-1}");
    }
    try items.appendSlice(gpa, "]}");
    json_payload = try items.toOwnedSlice(gpa);
    defer gpa.free(json_payload); // 优雅退出后会走 DebugAllocator 的泄漏检查，别留假泄漏

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 静态通道的样本：105 KB，一次写盘，之后当普通静态文件读
    seedStaticSample(io) catch |err| std.log.warn("static sample not seeded: {s}", .{@errorName(err)});

    try zhttp.runWith(gpa, io, .{
        .port = 8098,
        .bench_timing = true,
        .workers = 8,
        .graceful_shutdown = true,
        // Z-13 验证场：bench 常开 keep-alive（框架默认仍是关的，产品自己决定开不开）
        .keep_alive = true,
        .keep_alive_max_requests = 64,
        .keep_alive_max_idle_conns = 6,
    }, register);
}

/// 造 105 KB 静态样本（自己写的内容，不拷任何别仓资源）。已存在就覆盖，保证尺寸稳定。
fn seedStaticSample(io: std.Io) !void {
    const dir = std.Io.Dir.cwd();
    try dir.createDirPath(io, "bench/tmp");

    const line = "// zhttp bench static sample: 105KB filler for the static channel\n";
    var buf: [STATIC_BYTES]u8 = undefined;
    var n: usize = 0;
    while (n + line.len <= buf.len) : (n += line.len) {
        @memcpy(buf[n .. n + line.len], line);
    }
    while (n < buf.len) : (n += 1) buf[n] = ' ';

    try dir.writeFile(io, .{ .sub_path = STATIC_FILE, .data = &buf });
}
