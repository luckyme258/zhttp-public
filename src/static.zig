//! 静态文件：`/static/*path` → 磁盘目录。
//!
//! 契约：
//! - 只做 GET/HEAD（HEAD 由 server 降级，见 Z-19），不做目录列表、不做压缩。
//! - 路径穿越（`..`、反斜杠、NUL）一律 403，不做归一化尝试。
//! - 按扩展名给 content-type，未知类型给 `application/octet-stream`。
//! - 每个文件都带 `etag` / `last-modified` / `cache-control`（Z-20）。
//! - 条件 GET：`If-None-Match` 命中（支持 `*`、多值与 `W/` 弱比较）或 `If-Modified-Since`
//!   与 `Last-Modified` 逐字节相等 → 304，无 body。
//! - Range（Z-21）：只支持单段 `bytes=a-b` / `bytes=a-` / `bytes=-n`。
//!   多段（含逗号）按 RFC 允许的方式**忽略** Range 直接回 200 整份；越界或不合法回 416 +
//!   `content-range: bytes */<size>`。
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;
const Handler = @import("router.zig").Handler;
const errors = @import("errors.zig");
const httpdate = @import("httpdate.zig");

/// 用法：`try r.get("/static/*path", zhttp.static.serve("static"));`
/// 目录按相对当前工作目录解析。
pub fn serve(comptime root: []const u8) Handler {
    return struct {
        fn handle(ctx: *Ctx) anyerror!void {
            try serveFile(ctx, root);
        }
    }.handle;
}

pub fn serveFile(ctx: *Ctx, root: []const u8) !void {
    const rel = ctx.param("path") orelse return errors.render(ctx, errors.bad_request);
    if (rel.len == 0 or std.mem.indexOf(u8, rel, "..") != null or
        std.mem.indexOfScalar(u8, rel, '\\') != null or
        std.mem.indexOfScalar(u8, rel, 0) != null)
    {
        return errors.render(ctx, errors.forbidden);
    }

    const alloc = ctx.allocator();
    const full = std.fs.path.join(alloc, &.{ root, rel }) catch return error.Internal;

    // 先 stat 再读：条件 GET 只凭 size+mtime 就能判 304，不必把整份文件拖进内存。
    const st = std.Io.Dir.cwd().statFile(ctx.io, full, .{}) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir => return errors.render(ctx, errors.not_found),
        else => return err,
    };

    const mtime_secs: u64 = if (st.mtime.nanoseconds <= 0) 0 else @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_s));
    var lm_buf: [40]u8 = undefined;
    // 必须拷进 arena：setHeader 只存切片，栈上的 lm_buf 在函数返回后就失效（Z-20 实测出乱码）。
    const last_mod = alloc.dupe(u8, httpdate.format(mtime_secs, &lm_buf)) catch return error.Internal;
    // 强 ETag：size + mtime 秒；同一秒内改两次文件也不会误判（size 变了）。
    const etag = std.fmt.allocPrint(alloc, "\"{x}-{x}\"", .{ st.size, mtime_secs }) catch return error.Internal;

    try ctx.res.setHeader("etag", etag);
    try ctx.res.setHeader("last-modified", last_mod);
    try ctx.res.setHeader("cache-control", "public, max-age=60");
    // 206 / 416 都要求客户端知道「怎么续传」，广告出来。
    try ctx.res.setHeader("accept-ranges", "bytes");

    // 条件 GET：If-None-Match 优先（RFC 9110：有它时忽略 If-Modified-Since）。
    var not_modified = false;
    if (ctx.req.header("if-none-match")) |inm| {
        not_modified = etagMatches(inm, etag);
    } else if (ctx.req.header("if-modified-since")) |ims| {
        not_modified = std.mem.eql(u8, std.mem.trim(u8, ims, " \t"), last_mod);
    }
    if (not_modified) {
        ctx.res.setStatus(.not_modified);
        return; // 304 不带 body、不带 content-type
    }

    var range: ?[2]u64 = null;
    if (ctx.req.header("range")) |rng| {
        if (parseRange(rng, st.size)) |r| {
            range = r;
        } else if (std.mem.indexOfScalar(u8, rng, ',') == null) {
            // 单段但不合法/越界 → 416，必须告诉客户端资源真实长度
            const cr = std.fmt.allocPrint(alloc, "bytes */{d}", .{st.size}) catch return error.Internal;
            try ctx.res.setHeader("content-range", cr);
            return errors.render(ctx, errors.range_not_satisfiable);
        }
        // 多段：忽略 Range，按整份 200 回（不实现 multipart/byteranges）
    }

    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, full, alloc, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.IsDir, error.NotDir => {
            return errors.render(ctx, errors.not_found);
        },
        error.StreamTooLong => {
            return errors.render(ctx, errors.payload_too_large);
        },
        else => return err,
    };

    if (range) |r| {
        const start: usize = @intCast(r[0]);
        const end: usize = @intCast(@min(r[1], data.len - 1));
        if (start >= data.len) {
            const cr = std.fmt.allocPrint(alloc, "bytes */{d}", .{st.size}) catch return error.Internal;
            try ctx.res.setHeader("content-range", cr);
            return errors.render(ctx, errors.range_not_satisfiable);
        }
        const cr = std.fmt.allocPrint(alloc, "bytes {d}-{d}/{d}", .{ start, end, st.size }) catch return error.Internal;
        try ctx.res.setHeader("content-range", cr);
        ctx.res.setStatus(.partial_content);
        try ctx.res.bytes(contentType(rel), data[start .. end + 1]);
        return;
    }

    try ctx.res.bytes(contentType(rel), data);
}

/// `If-None-Match` 与我们的强 ETag 比较：支持 `*`、逗号分隔多值、`W/` 弱前缀。
fn etagMatches(header: []const u8, etag: []const u8) bool {
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len == 0) continue;
        if (std.mem.eql(u8, v, "*")) return true;
        const strong = if (std.mem.startsWith(u8, v, "W/")) v[2..] else v;
        if (std.mem.eql(u8, strong, etag)) return true;
    }
    return false;
}

/// 单段 Range 解析。返回闭区间 `[start, end]`；不合法/越界返回 null（调用方决定 416）。
/// 空文件（size == 0）任何 Range 都不可满足。
fn parseRange(header: []const u8, size: u64) ?[2]u64 {
    if (size == 0) return null;
    const prefix = "bytes=";
    if (!std.mem.startsWith(u8, header, prefix)) return null;
    const spec = std.mem.trim(u8, header[prefix.len..], " \t");
    const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return null;
    const a = std.mem.trim(u8, spec[0..dash], " \t");
    const b = std.mem.trim(u8, spec[dash + 1 ..], " \t");
    if (a.len == 0) {
        // `bytes=-n`：最后 n 字节
        const n = std.fmt.parseInt(u64, b, 10) catch return null;
        if (n == 0) return null;
        const n_eff = @min(n, size);
        return .{ size - n_eff, size - 1 };
    }
    const start = std.fmt.parseInt(u64, a, 10) catch return null;
    var end: u64 = size - 1;
    if (b.len != 0) {
        end = std.fmt.parseInt(u64, b, 10) catch return null;
        if (end < start) return null;
        end = @min(end, size - 1);
    }
    if (start >= size) return null;
    return .{ start, end };
}

pub fn contentType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const map = .{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".htm", "text/html; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".mjs", "text/javascript; charset=utf-8" },
        .{ ".json", "application/json; charset=utf-8" },
        .{ ".svg", "image/svg+xml" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".webp", "image/webp" },
        .{ ".ico", "image/x-icon" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".map", "application/json; charset=utf-8" },
    };
    inline for (map) |pair| {
        if (std.mem.eql(u8, ext, pair[0])) return pair[1];
    }
    return "application/octet-stream";
}

test "Range 单段解析" {
    // 0-9 / 10- / -10 / 越界 / 反向 / 非法
    try std.testing.expectEqual([2]u64{ 0, 9 }, parseRange("bytes=0-9", 100).?);
    try std.testing.expectEqual([2]u64{ 10, 99 }, parseRange("bytes=10-", 100).?);
    try std.testing.expectEqual([2]u64{ 90, 99 }, parseRange("bytes=-10", 100).?);
    try std.testing.expectEqual([2]u64{ 10, 99 }, parseRange("bytes=10-999", 100).?);
    try std.testing.expect(parseRange("bytes=100-", 100) == null);
    try std.testing.expect(parseRange("bytes=9-5", 100) == null);
    try std.testing.expect(parseRange("bytes=abc", 100) == null);
    try std.testing.expect(parseRange("bytes=0-0", 0) == null);
    try std.testing.expect(parseRange("items=0-9", 100) == null);
}

test "ETag 匹配：多值 / 弱前缀 / 星号" {
    try std.testing.expect(etagMatches("*", "\"1-2\""));
    try std.testing.expect(etagMatches("\"x\", \"1-2\"", "\"1-2\""));
    try std.testing.expect(etagMatches("W/\"1-2\"", "\"1-2\""));
    try std.testing.expect(!etagMatches("\"1-3\"", "\"1-2\""));
}
