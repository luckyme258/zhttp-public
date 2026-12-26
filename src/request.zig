//! 请求：对 std.http.Server.Request 的一层薄封装。
//!
//! 约定（契约 v0.1）：
//! - `target`/`path`/`query` 都是指向底层 head buffer 的切片，只在本次请求内有效。
//! - 需要跨请求存活的数据必须拷进 `ctx.allocator()`（请求级 arena）。
const std = @import("std");

pub const Request = struct {
    method: std.http.Method,
    /// 原始 target，含 query，例如 `/api/tags/电影?x=1`
    target: []const u8,
    /// target 去掉 `?` 后的部分，已做 percent-decode 之前的形式
    path: []const u8,
    /// `?` 之后的部分，不含 `?`
    query: []const u8,
    content_type: ?[]const u8,
    content_length: ?u64,
    /// 底层句柄：回响应、取 head 字段
    head: *std.http.Server.Request,
    /// 请求体 reader：std 只允许在 receiveHead 之后创建一次，读和排空都走它
    /// 注意 std 的 readerExpectNone 会 invalidate head 字符串，所以必须在 init 之后赋值。
    body_reader: *std.Io.Reader = undefined,
    /// 读 body 累计耗时（纳秒）——自证用，区分「等客户端字节」与「服务端算力」
    body_ns: i128 = 0,
    /// 客户端地址（server 填；取不到时为空串）
    remote_addr: []const u8 = "",
    /// 只在 `test.Client` 里用：直接给定 body，不碰真 socket（`head` 此时是 undefined）。
    body_override: ?[]const u8 = null,
    /// 请求头快照（Z-19 修正）：`readerExpectNone` 会 `invalidateStrings()`，
    /// 之后 iterateHeaders 会 assert 失败，所以 init 时就把全部头拷进 arena。
    /// 名字存小写，比较仍用 `eqlIgnoreCase`（对已是小写的名字等价）。
    headers: []const [2][]const u8 = &.{},
    /// 只在 `test.Client` 里用：`header()` 先查这张表。
    headers_override: []const [2][]const u8 = &.{},

    pub fn init(head: *std.http.Server.Request, alloc: std.mem.Allocator) Request {
        // head 里的字符串指向底层缓冲区，读 body 时会被覆盖，所以立刻拷一份。
        const target = alloc.dupe(u8, head.head.target) catch head.head.target;
        var path: []const u8 = target;
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, target, '?')) |i| {
            path = target[0..i];
            query = target[i + 1 ..];
        }
        const content_type = if (head.head.content_type) |ct|
            alloc.dupe(u8, ct) catch ct
        else
            null;
        // 必须在 head 还活着时抓：读完 body 后 std 会 invalidateStrings（Z-19）
        var hdrs: std.ArrayList([2][]const u8) = .empty;
        var hit = head.iterateHeaders();
        while (hit.next()) |h| {
            const value = alloc.dupe(u8, h.value) catch continue;
            const lname = alloc.alloc(u8, h.name.len) catch continue;
            _ = std.ascii.lowerString(lname, h.name);
            hdrs.append(alloc, .{ lname, value }) catch {};
        }
        const headers = hdrs.toOwnedSlice(alloc) catch &.{};
        return .{
            .method = head.head.method,
            .target = target,
            .path = path,
            .query = query,
            .content_type = content_type,
            .content_length = head.head.content_length,
            .head = head,
            .headers = headers,
        };
    }

    /// 取 query 参数（做 percent-decode，`+` 视为空格）。返回值在 allocator 上。
    /// 请求头（名字大小写不敏感）；没有则 null。
    pub fn header(self: Request, name: []const u8) ?[]const u8 {
        for (self.headers_override) |kv| {
            if (std.ascii.eqlIgnoreCase(kv[0], name)) return kv[1];
        }
        // 快照是唯一来源：head 里的字符串在 body reader 建好后就失效了（Z-19 实测 panic）。
        for (self.headers) |kv| {
            if (std.ascii.eqlIgnoreCase(kv[0], name)) return kv[1];
        }
        return null;
    }

    /// Cookie 头里取某个键（不做 percent-decode，不支持引号包裹）。
    pub fn cookieValue(self: Request, name: []const u8) ?[]const u8 {
        const raw = self.header("cookie") orelse return null;
        var it = std.mem.splitScalar(u8, raw, ';');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (!std.mem.eql(u8, trimmed[0..eq], name)) continue;
            return std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        }
        return null;
    }

    pub fn queryParam(self: Request, alloc: std.mem.Allocator, name: []const u8) !?[]const u8 {
        var it = std.mem.splitScalar(u8, self.query, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            if (!std.mem.eql(u8, pair[0..eq], name)) continue;
            const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
            return try percentDecode(alloc, raw);
        }
        return null;
    }

    /// 把整个 body 读进 allocator；超过 max_bytes 报 error.StreamTooLong。
    pub fn readBodyAll(self: Request, alloc: std.mem.Allocator, max_bytes: usize) ![]u8 {
        if (self.body_override) |b| {
            if (b.len > max_bytes) return error.StreamTooLong;
            return try alloc.dupe(u8, b);
        }
        return try self.body_reader.allocRemaining(alloc, .limited(max_bytes));
    }

    /// 排掉没读完的 body。handler 不看 body 时必须排，否则 close 会发 RST。
    pub fn drainBody(self: Request, max_bytes: usize) void {
        if (self.body_override != null) return; // 测试客户端没有真 socket，没什么可排
        // 没 body 时 std 给的是 const 的 ending reader（内部 @constCast 出来的只读页），
        // 对它 discard 会写只读内存直接崩，所以先判有没有 body 框架。
        const has_body = switch (self.head.head.transfer_encoding) {
            .chunked => true,
            .none => (self.content_length orelse 0) != 0,
        };
        if (!has_body) return;
        _ = self.body_reader.discard(.limited(max_bytes)) catch {};
    }
};

/// `%E7%94%B5` / `a+b` → 解码结果。非法转义原样保留，不报错。
pub fn percentDecode(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '+') {
            try out.append(alloc, ' ');
        } else if (c == '%' and i + 2 < text.len) {
            const hi = std.fmt.charToDigit(text[i + 1], 16) catch {
                try out.append(alloc, c);
                continue;
            };
            const lo = std.fmt.charToDigit(text[i + 2], 16) catch {
                try out.append(alloc, c);
                continue;
            };
            try out.append(alloc, hi * 16 + lo);
            i += 2;
        } else {
            try out.append(alloc, c);
        }
    }
    return out.toOwnedSlice(alloc);
}

test "percentDecode 处理中文与加号" {
    const gpa = std.testing.allocator;
    const s = try percentDecode(gpa, "%E7%94%B5%E5%BD%B1+a%2Bb");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("电影 a+b", s);
}
