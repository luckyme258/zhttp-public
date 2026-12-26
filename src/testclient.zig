//! Z-09 测试客户端：**不打端口**地调路由。
//!
//! 用法（单元测试里）：
//! ```zig
//! var t: zhttp.testing.Threaded = undefined; // 见下：调用方自己持 io
//! var c = zhttp.testing.Client.init(io, &router);
//! const r = try c.get("/api/tags");
//! try std.testing.expectEqual(@as(u16, 200), @intFromEnum(r.status));
//! defer r.deinit();
//! ```
//!
//! 契约：
//! - 不建 socket、不 sleep、不占端口；直接构造 `Ctx` 调 handler。
//! - 请求级内存走 arena，一次 `call` 结束后整体释放（`Result` 里的 body/头**也是** arena 上的，
//!   所以 `Result` 只能在 `call` 返回后到下一次 `call` 之前用）。
//! - 不支持流式响应体（`Response.stream_fn` 非空时直接报 `error.StreamingNotSupportedInTestClient`）：
//!   流式的验收靠真端口探针，不在这里假造。
const std = @import("std");
const ctx_mod = @import("ctx.zig");
const request = @import("request.zig");
const response = @import("response.zig");
const router = @import("router.zig");
const static = @import("static.zig");
const errors = @import("errors.zig");

pub const Client = struct {
    io: std.Io,
    router: *router.Router,
    /// 应用上下文（Z-11）：`Client.initWithApp(io, &r, &app)` 或自己填 app + app_type
    app: ?*anyopaque = null,
    app_type: ?[]const u8 = null,
    remote_addr: []const u8 = "127.0.0.1",
    /// 与 `Config.html_errors` 同义，测试里可单独关
    html_errors: bool = true,
    /// 复用同一个 arena：`Result` 里的 body/头都指向它，所以不能每次 call 就销毁
    /// （否则返回的切片立刻悬空）。契约：一个 Result 只活到下一次 call 之前。
    arena: std.heap.ArenaAllocator,

    pub fn init(io: std.Io, r: *router.Router) Client {
        return .{
            .io = io,
            .router = r,
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        };
    }

    /// 带应用上下文构造（Z-11）
    pub fn initWithApp(io: std.Io, r: *router.Router, ptr: anytype) Client {
        var c = Client.init(io, r);
        c.app = @ptrCast(ptr);
        c.app_type = @typeName(std.meta.Child(@TypeOf(ptr)));
        return c;
    }

    pub fn deinit(self: *Client) void {
        self.arena.deinit();
    }

    pub const Result = struct {
        status: std.http.Status,
        headers: []const response.Response.Header,
        body: []const u8,

        pub fn header(self: Result, name: []const u8) ?[]const u8 {
            for (self.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
            }
            return null;
        }
    };

    pub fn get(self: *Client, path: []const u8) !Result {
        return self.call(.GET, path, "", null);
    }

    pub fn post(self: *Client, path: []const u8, body: []const u8, content_type: ?[]const u8) !Result {
        return self.call(.POST, path, body, content_type);
    }

    /// 一次完整请求。`body` 给空串表示无 body；`content_type` 只有带 body 时才生效。
    pub fn call(self: *Client, method: std.http.Method, target: []const u8, body: []const u8, content_type: ?[]const u8) !Result {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();

        var path: []const u8 = target;
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, target, '?')) |i| {
            path = target[0..i];
            query = target[i + 1 ..];
        }

        var req: request.Request = .{
            .method = method,
            .target = target,
            .path = path,
            .query = query,
            .content_type = content_type,
            .content_length = if (body.len > 0) body.len else null,
            .head = undefined, // 测试客户端不碰 head；header() 走 headers_override
            .remote_addr = self.remote_addr,
            .body_override = body,
            .headers_override = if (content_type) |ct| &.{.{ "content-type", ct }} else &.{},
        };

        var res = response.Response.init(arena);
        var params: router.Params = .{};
        var c = ctx_mod.Ctx{
            .io = self.io,
            .arena = arena,
            .req = &req,
            .res = &res,
            .params = &params,
            .app_ptr = self.app,
            .app_type = self.app_type,
            .error_pages_html = self.html_errors,
            .client_wants_html = self.html_errors and errors.acceptsHtml(req.header("accept")),
        };

        switch (self.router.match(method, path, &params)) {
            .found => |handler| try handler(&c),
            .static_file => |root| try static.serveFile(&c, root),
            .method_mismatch => {
                try errors.render(&c, errors.method_not_allowed);
            },
            .not_found => {
                try errors.render(&c, errors.not_found);
            },
        }

        if (res.stream_fn != null) return error.StreamingNotSupportedInTestClient;
        const out = res.body.items;
        return .{ .status = res.status, .headers = res.headers.items, .body = out };
    }
};

// ---------------- 自测：5 条路由断言状态 + body（不打端口、不 sleep） ----------------

const testing = std.testing;

fn hPing(ctx: *ctx_mod.Ctx) anyerror!void {
    try ctx.res.json(.{ .pong = true });
}

fn hEcho(ctx: *ctx_mod.Ctx) anyerror!void {
    const raw = try ctx.body(1024);
    try ctx.res.bytes("text/plain; charset=utf-8", raw);
}

fn hForm(ctx: *ctx_mod.Ctx) anyerror!void {
    const u = (try ctx.form("u")) orelse "";
    try ctx.res.json(.{ .u = u });
}

fn hOne(ctx: *ctx_mod.Ctx) anyerror!void {
    const id = ctx.param("id") orelse "";
    try ctx.res.json(.{ .id = id });
}

fn hBoom(_: *ctx_mod.Ctx) anyerror!void {
    return error.Boom;
}

test "test.Client：5 条路由的状态与 body（零端口）" {
    var t: std.Io.Threaded = .init(testing.allocator, .{});
    defer t.deinit();
    const io = t.io();

    var r = router.Router.init(testing.allocator);
    defer r.deinit();
    try r.get("/ping", hPing);
    try r.post("/echo", hEcho);
    try r.post("/form", hForm);
    try r.get("/item/:id", hOne);
    try r.get("/boom", hBoom);

    var c = Client.init(io, &r);
    defer c.deinit();

    const a = try c.get("/ping");
    try testing.expectEqual(@as(std.http.Status, .ok), a.status);
    try testing.expect(std.mem.indexOf(u8, a.body, "\"pong\":true") != null);
    try testing.expectEqualStrings("application/json; charset=utf-8", a.header("content-type").?);

    const b = try c.post("/echo", "hello 静态", "text/plain");
    try testing.expectEqualStrings("hello 静态", b.body);

    const d = try c.post("/form", "u=%E7%94%B5%E5%BD%B1&u=x", "application/x-www-form-urlencoded");
    try testing.expect(std.mem.indexOf(u8, d.body, "\"u\":\"电影\"") != null);

    const e = try c.get("/item/42?x=1");
    try testing.expect(std.mem.indexOf(u8, e.body, "\"id\":\"42\"") != null);

    const f = try c.get("/nope");
    try testing.expectEqual(@as(std.http.Status, .not_found), f.status);
    try testing.expect(std.mem.indexOf(u8, f.body, "not found") != null);

    // handler 抛错：测试客户端不接管错误语义（那是 server.fail 的事），直接把错误抛出去
    try testing.expectError(error.Boom, c.get("/boom"));
}

test "test.Client：运行时静态挂载也能测（两个目录）" {
    var t: std.Io.Threaded = .init(testing.allocator, .{});
    defer t.deinit();
    const io = t.io();

    var r = router.Router.init(testing.allocator);
    defer r.deinit();
    try r.staticMount("/fa", "src");
    try r.staticMount("/fb", "examples");

    var c = Client.init(io, &r);
    defer c.deinit();
    const a = try c.get("/fa/router.zig");
    try testing.expectEqual(@as(std.http.Status, .ok), a.status);
    try testing.expect(std.mem.indexOf(u8, a.body, "pub const Router") != null);

    const b = try c.get("/fb/../src/router.zig");
    try testing.expectEqual(@as(std.http.Status, .forbidden), b.status);
}

test "ctx.app(T) 取回同一个对象" {
    var t: std.Io.Threaded = .init(testing.allocator, .{});
    defer t.deinit();
    const io = t.io();

    const Store = struct { n: u32 = 0, tag: []const u8 = "likebox" };
    var store: Store = .{ .n = 42 };

    var r = router.Router.init(testing.allocator);
    defer r.deinit();
    try r.get("/app", struct {
        fn h(ctx: *ctx_mod.Ctx) anyerror!void {
            const s = ctx.app(Store);
            try ctx.res.json(.{ .n = s.n, .tag = s.tag });
        }
    }.h);

    var c = Client.initWithApp(io, &r, &store);
    defer c.deinit();
    const res = try c.get("/app");
    try testing.expectEqual(@as(std.http.Status, .ok), res.status);
    try testing.expect(std.mem.indexOf(u8, res.body, "\"n\":42") != null);
    // 同一个指针：改 store 立刻反映
    store.n = 7;
    const res2 = try c.get("/app");
    try testing.expect(std.mem.indexOf(u8, res2.body, "\"n\":7") != null);
}
