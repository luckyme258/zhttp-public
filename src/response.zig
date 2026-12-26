//! 响应：先攒在内存里，handler 返回后由 server 一次性发出。
//!
//! 小响应攒内存（LikeBox 这类工具完全够）；大响应走 `stream()` 边算边发，不进内存（Z-07）。
//! 换来的是 handler 里可以随便改状态码/头/体，不用关心发送顺序。
//!
//! 容器用 0.17 的非托管 ArrayList（`std.ArrayList` 已改为不持有 allocator），
//! 所以每个方法都要显式传 allocator —— 这里用 `self.alloc`。
const std = @import("std");

pub const Response = struct {
    alloc: std.mem.Allocator,
    status: std.http.Status = .ok,
    headers: std.ArrayList(Header) = .empty,
    body: std.ArrayList(u8) = .empty,
    /// 流式响应（Z-07）：非 null 时 server 走 respondStreaming，由本回调往连接里写。
    /// 此时 `body` 不参与发送。
    stream_fn: ?StreamFn = null,
    stream_ctx: ?*anyopaque = null,
    /// 长度已知时发 content-length（不走 chunked）；null = chunked。
    stream_length: ?u64 = null,

    pub const Header = std.http.Header;

    pub fn init(alloc: std.mem.Allocator) Response {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Response) void {
        self.headers.deinit(self.alloc);
        self.body.deinit(self.alloc);
    }

    /// 清空状态，用于把「handler 抛错」改写成 500。
    pub fn reset(self: *Response) void {
        self.status = .ok;
        self.headers.clearRetainingCapacity();
        self.body.clearRetainingCapacity();
        self.stream_fn = null;
        self.stream_ctx = null;
        self.stream_length = null;
    }

    pub fn setStatus(self: *Response, status: std.http.Status) void {
        self.status = status;
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try self.headers.append(self.alloc, .{ .name = name, .value = value });
    }

    /// Set-Cookie：name=value; Path=/; HttpOnly; SameSite=Lax
    pub fn setCookie(self: *Response, name: []const u8, value: []const u8) !void {
        const v = try std.fmt.allocPrint(self.alloc, "{s}={s}; Path=/; HttpOnly; SameSite=Lax", .{ name, value });
        try self.headers.append(self.alloc, .{ .name = "set-cookie", .value = v });
    }

    /// 清除 cookie（Max-Age=0）。
    pub fn clearCookie(self: *Response, name: []const u8) !void {
        const v = try std.fmt.allocPrint(self.alloc, "{s}=; Path=/; Max-Age=0; HttpOnly", .{name});
        try self.headers.append(self.alloc, .{ .name = "set-cookie", .value = v });
    }

    pub fn write(self: *Response, data: []const u8) !void {
        try self.body.appendSlice(self.alloc, data);
    }

    pub fn text(self: *Response, s: []const u8) !void {
        try self.setHeader("content-type", "text/plain; charset=utf-8");
        try self.body.appendSlice(self.alloc, s);
    }

    pub fn html(self: *Response, s: []const u8) !void {
        try self.setHeader("content-type", "text/html; charset=utf-8");
        try self.body.appendSlice(self.alloc, s);
    }

    /// 任意可序列化值 → JSON。字段名走 Zig 字段名，与原 Python 的 key 对齐由调用方负责。
    pub fn json(self: *Response, value: anytype) !void {
        try self.setHeader("content-type", "application/json; charset=utf-8");
        // 末尾补一个换行：Flask 的 jsonify 就是 `json.dumps(...) + "\n"`（139 处全是 jsonify），
        // 补上之后 `/api/bookmarks` 等接口与 Flask 逐字节相同（109 989 B 对 109 989 B），不再是「差一个 \n」。
        const s = try std.fmt.allocPrint(self.alloc, "{f}\n", .{std.json.fmt(value, .{})});
        try self.body.appendSlice(self.alloc, s);
    }

    /// 直接把一段已经是 JSON 的字符串塞进去（用于复刻 Python 版的动态 dict 形状）。
    pub fn jsonRaw(self: *Response, s: []const u8) !void {
        try self.setHeader("content-type", "application/json; charset=utf-8");
        try self.body.appendSlice(self.alloc, s);
        // 与 json() 同口径补尾换行（调用方传的 s 不带换行）
        try self.body.appendSlice(self.alloc, "\n");
    }

    /// 不让中间层/浏览器缓存：`cache-control: no-store, max-age=0`（与 Flask 的 `no_store` 同口径）。
    pub fn noStore(self: *Response) !void {
        try self.setHeader("cache-control", "no-store, max-age=0");
    }

    /// 下载：`content-disposition: attachment; filename=<ascii_name>`。
    /// 名字必须是 ASCII（中文名请调用方自己 RFC 5987 编码后再传，这里不做，也不猜）。
    pub fn attachment(self: *Response, ascii_name: []const u8) !void {
        const v = try std.fmt.allocPrint(self.alloc, "attachment; filename={s}", .{ascii_name});
        try self.setHeader("content-disposition", v);
    }

    /// 二进制（下载、导出）。
    pub fn bytes(self: *Response, content_type: []const u8, data: []const u8) !void {
        try self.setHeader("content-type", content_type);
        try self.body.appendSlice(self.alloc, data);
    }

    /// 流式写响应体的回调：往 `out` 里写多少都行，框架按 chunked 边写边发（Z-07）。
    /// `ctx` 是调用方自己的状态指针（handler 里一般是请求 arena 上的一份结构体）。
    pub const StreamFn = *const fn (out: *std.Io.Writer, ctx: ?*anyopaque) anyerror!void;

    /// 流式响应：长度未知，走 `transfer-encoding: chunked`。
    pub fn stream(self: *Response, content_type: []const u8, stream_ctx: ?*anyopaque, f: StreamFn) !void {
        try self.setHeader("content-type", content_type);
        self.stream_fn = f;
        self.stream_ctx = stream_ctx;
    }

    /// 流式响应，但长度已知：发 `content-length`，省掉 chunked 的帧开销。
    pub fn streamSized(self: *Response, content_type: []const u8, length: u64, stream_ctx: ?*anyopaque, f: StreamFn) !void {
        try self.setHeader("content-type", content_type);
        self.stream_fn = f;
        self.stream_ctx = stream_ctx;
        self.stream_length = length;
    }
};

test "noStore / attachment 写出的头（逐字节）" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var res = Response.init(arena.allocator());
    try res.noStore();
    try res.attachment("favorites_likebox.html");
    try std.testing.expectEqual(@as(usize, 2), res.headers.items.len);
    try std.testing.expectEqualStrings("cache-control", res.headers.items[0].name);
    try std.testing.expectEqualStrings("no-store, max-age=0", res.headers.items[0].value);
    try std.testing.expectEqualStrings("content-disposition", res.headers.items[1].name);
    try std.testing.expectEqualStrings("attachment; filename=favorites_likebox.html", res.headers.items[1].value);
}
