//! Ctx：一次请求的全部上下文。
//!
//! 最重要的约定：`ctx.allocator()` 是**请求级 arena**，请求结束即整体释放。
//! handler 里凡是返回给响应体、或者放进响应头的字符串，都可以放心分配在这里；
//! 但**不能**把 arena 上的内存存到全局状态里（那是 use-after-free）。
const std = @import("std");
const request = @import("request.zig");
const response = @import("response.zig");
const router = @import("router.zig");

pub const Ctx = struct {
    /// 事件循环句柄，文件/网络等操作要走它（Zig 0.17 的 std.Io 模型）
    io: std.Io,
    arena: std.mem.Allocator,
    req: *request.Request,
    res: *response.Response,
    params: *const router.Params,
    /// 调用方（server）放的自定义数据，例如 db 句柄。框架不解释它。
    /// 应用上下文（Z-11）：由 `Config.withApp(&x)` 设置，`ctx.app(T)` 取回。
    /// `app_type` 存 `@typeName(T)`，取的时候比对，类型写错立刻 panic 而不是错读内存。
    app_ptr: ?*anyopaque = null,
    app_type: ?[]const u8 = null,
    /// 请求体缓存：`body()` 与 `form()` 共用一份，避免二次读（body reader 只能读一次）。
    body_cache: ?[]u8 = null,
    /// urlencoded 表单解析结果（懒解析，重复键取首个，与 Werkzeug 一致）。
    form_map: ?std.StringHashMap([]const u8) = null,
    /// 错误页是否允许出 HTML（server 从 `Config.html_errors` 落下来；测试/工具可自己设）。
    error_pages_html: bool = true,
    /// 请求头里 `accept` 含 text/html（**必须在读 body 之前算好**：drainBody 之后 head 失效）
    client_wants_html: bool = false,

    pub fn allocator(self: *Ctx) std.mem.Allocator {
        return self.arena;
    }

    pub fn param(self: *Ctx, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    pub fn query(self: *Ctx, name: []const u8) !?[]const u8 {
        return try self.req.queryParam(self.arena, name);
    }

    /// 客户端地址（IPv4 点分 / IPv6 文本）；取不到为空串。
    pub fn remoteAddr(self: *Ctx) []const u8 {
        return self.req.remote_addr;
    }

    pub fn header(self: *Ctx, name: []const u8) ?[]const u8 {
        return self.req.header(name);
    }

    pub fn cookie(self: *Ctx, name: []const u8) ?[]const u8 {
        return self.req.cookieValue(name);
    }

    pub fn body(self: *Ctx, max_bytes: usize) ![]u8 {
        if (self.body_cache) |cached| return cached; // 已经读过（或 form() 读过）：body reader 只能读一次
        const t0 = std.Io.Clock.now(.awake, self.io);
        const out = try self.req.readBodyAll(self.arena, max_bytes);
        const t1 = std.Io.Clock.now(.awake, self.io);
        self.req.body_ns = @intCast(t1.nanoseconds - t0.nanoseconds);
        self.body_cache = out;
        return out;
    }

    /// 按 JSON 解析 body；解析失败映射成 400。
    pub fn bodyJson(self: *Ctx, comptime T: type, max_bytes: usize) !T {
        const raw = try self.body(max_bytes);
        return std.json.parseFromSliceLeaky(T, self.arena, raw, .{}) catch error.BadRequest;
    }

    /// urlencoded 表单字段（`application/x-www-form-urlencoded` 才有值）。
    /// 语义与 Werkzeug 的 `request.form` 对齐：重复键取**首个**、`+` 当空格、`%` 非法转义按字面保留。
    /// 非 urlencoded（含 multipart）返回 null——multipart 走 `zhttp.multipart`。
    pub fn form(self: *Ctx, name: []const u8) !?[]const u8 {
        const ct = self.req.content_type orelse return null;
        if (!isUrlEncoded(ct)) return null;
        if (self.form_map == null) {
            const raw = try self.body(8 * 1024 * 1024);
            var map = std.StringHashMap([]const u8).init(self.arena);
            var it = std.mem.splitScalar(u8, raw, '&');
            while (it.next()) |pair| {
                if (pair.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
                const key = try request.percentDecode(self.arena, pair[0..eq]);
                const val = try request.percentDecode(self.arena, if (eq < pair.len) pair[eq + 1 ..] else "");
                const gop = try map.getOrPut(key);
                if (gop.found_existing) continue; // 重复键取首个
                gop.value_ptr.* = val;
            }
            self.form_map = map;
        }
        return self.form_map.?.get(name);
    }

    /// 取应用上下文。类型必须与 `Config.withApp` 时给的一致，否则 panic（带两端类型名）。
pub fn app(self: *Ctx, comptime T: type) *T {
    const raw = self.app_ptr orelse @panic("zhttp: ctx.app() 但没设 Config.withApp(&x)");
    const got = self.app_type orelse @panic("zhttp: Config.app 没有类型标记，请用 Config.withApp(&x) 设置");
    const want = comptime @typeName(T);
    if (!std.mem.eql(u8, want, got)) {
        std.debug.print("zhttp: ctx.app({s}) 类型不匹配，实际是 {s}\n", .{ want, got });
        @panic("zhttp: ctx.app() 类型不匹配");
    }
    return @ptrCast(@alignCast(raw));
}
};

/// content-type 是否是 urlencoded（大小写不敏感，忽略 `; charset=...` 之类参数）。
fn isUrlEncoded(ct: []const u8) bool {
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const base = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(base, "application/x-www-form-urlencoded");
}

test "isUrlEncoded 只认 urlencoded（忽略参数、大小写）" {
    try std.testing.expect(isUrlEncoded("application/x-www-form-urlencoded"));
    try std.testing.expect(isUrlEncoded("Application/X-WWW-Form-Urlencoded; charset=UTF-8"));
    try std.testing.expect(!isUrlEncoded("multipart/form-data; boundary=----x"));
    try std.testing.expect(!isUrlEncoded("application/json"));
    try std.testing.expect(!isUrlEncoded("application/x-www-form-urlencoded-plus"));
}
