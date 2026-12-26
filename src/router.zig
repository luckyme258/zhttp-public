//! 路由：`/api/bookmarks/:id`、`/static/*path` 两种动态段。
//!
//! 契约 v0.1：
//! - 匹配顺序是「按注册顺序」，第一个匹配者胜，不做优先级排序。
//! - 无分配：参数写进调用方给的 `Params`（固定 16 个槽位）。
//! - 路径与模式都按 `/` 切段，末尾斜杠不敏感（`/a/` 与 `/a` 等价）。
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

pub const Handler = *const fn (ctx: *Ctx) anyerror!void;

pub const Params = struct {
    items: [16]Item = undefined,
    len: usize = 0,

    pub const Item = struct { name: []const u8, value: []const u8 };

    pub fn add(self: *Params, name: []const u8, value: []const u8) void {
        if (self.len >= self.items.len) return;
        self.items[self.len] = .{ .name = name, .value = value };
        self.len += 1;
    }

    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        for (self.items[0..self.len]) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.value;
        }
        return null;
    }

    pub fn slice(self: *const Params) []const Item {
        return self.items[0..self.len];
    }
};

const Route = struct {
    method: std.http.Method,
    pattern: []const u8,
    handler: Handler,
};

pub const Match = union(enum) {
    found: Handler,
    /// 命中运行时静态挂载：值是挂载时的目录（相对 CWD 或绝对路径），
    /// `params` 里已有 `path`（请求路径里前缀之后的部分）。server 直接交给 `static.serveFile`。
    static_file: []const u8,
    method_mismatch,
    not_found,
};

/// 一个运行时静态挂载：`prefix` 下的 GET/HEAD 全走磁盘，目录在注册时给，不再要求 comptime。
pub const StaticMount = struct {
    prefix: []const u8,
    root: []const u8,
    /// 是否已替调用方拷进 Router 的 alloc（`staticMount` 会拷，`staticMountOwned` 不拷）
    owned: bool = true,
};

pub const Router = struct {
    alloc: std.mem.Allocator,
    routes: std.ArrayList(Route) = .empty,
    statics: std.ArrayList(StaticMount) = .empty,
    /// 兜底，NULL 时用内置 404
    not_found_handler: ?Handler = null,
    method_not_allowed_handler: ?Handler = null,

    pub fn init(alloc: std.mem.Allocator) Router {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Router) void {
        for (self.statics.items) |m| {
            if (m.owned) {
                self.alloc.free(m.prefix);
                self.alloc.free(m.root);
            }
        }
        self.statics.deinit(self.alloc);
        self.routes.deinit(self.alloc);
    }

    pub fn route(self: *Router, method: std.http.Method, pattern: []const u8, handler: Handler) !void {
        try self.routes.append(self.alloc, .{ .method = method, .pattern = pattern, .handler = handler });
    }

    pub fn get(self: *Router, pattern: []const u8, handler: Handler) !void {
        try self.route(.GET, pattern, handler);
    }
    pub fn post(self: *Router, pattern: []const u8, handler: Handler) !void {
        try self.route(.POST, pattern, handler);
    }
    pub fn put(self: *Router, pattern: []const u8, handler: Handler) !void {
        try self.route(.PUT, pattern, handler);
    }
    pub fn patch(self: *Router, pattern: []const u8, handler: Handler) !void {
        try self.route(.PATCH, pattern, handler);
    }
    pub fn delete(self: *Router, pattern: []const u8, handler: Handler) !void {
        try self.route(.DELETE, pattern, handler);
    }

    /// 挂一个运行时静态目录：`path` 等于 `prefix` 或以 `prefix + "/"` 开头时，
    /// GET/HEAD 直接从 `root` 读文件（路由优先：注册过的路由先匹配）。
    pub fn staticMount(self: *Router, prefix: []const u8, root: []const u8) !void {
        try self.statics.append(self.alloc, .{
            .prefix = try self.alloc.dupe(u8, prefix),
            .root = try self.alloc.dupe(u8, root),
            .owned = true,
        });
    }

    /// 同上，但不拷字符串——调用方的内存必须活得比 Router 久（例如编译期常量）。
    pub fn staticMountOwned(self: *Router, prefix: []const u8, root: []const u8) !void {
        try self.statics.append(self.alloc, .{ .prefix = prefix, .root = root, .owned = false });
    }

    fn matchStatic(self: *const Router, path: []const u8, params: *Params) ?[]const u8 {
        const hay = trimSlash(path);
        for (self.statics.items) |m| {
            const pre = trimSlash(m.prefix);
            if (pre.len == 0) continue;
            if (!std.mem.startsWith(u8, hay, pre)) continue;
            const rest = hay[pre.len..];
            if (rest.len != 0 and rest[0] != '/') continue; // `/fa` 不能吃掉 `/fake`
            params.len = 0;
            params.add("path", if (rest.len > 0) rest[1..] else "");
            return m.root;
        }
        return null;
    }

    pub fn match(self: *Router, method: std.http.Method, path: []const u8, params: *Params) Match {
        var path_matched_other_method = false;
        for (self.routes.items) |route_item| {
            params.len = 0;
            if (!patternMatches(route_item.pattern, path, params)) continue;
            if (route_item.method == method) return .{ .found = route_item.handler };
            path_matched_other_method = true;
        }
        params.len = 0;
        if (!path_matched_other_method and (method == .GET or method == .HEAD)) {
            if (self.matchStatic(path, params)) |root| return .{ .static_file = root };
        }
        params.len = 0;
        return if (path_matched_other_method) .method_mismatch else .not_found;
    }

    /// 该路径上已注册的方法（写进 405 的 `allow` 头，Z-19）。
    /// 顺序固定 GET, HEAD, POST, PUT, PATCH, DELETE；GET 在册时自动补 HEAD
    /// （HEAD 由 server 降级成 GET 只发头）。buf 不够时截到最后一个完整方法名。
    pub fn allowedMethods(self: *const Router, path: []const u8, buf: []u8) []const u8 {
        const order = [_]std.http.Method{ .GET, .HEAD, .POST, .PUT, .PATCH, .DELETE };
        var has = [_]bool{ false, false, false, false, false, false };
        var params: Params = .{};
        for (self.routes.items) |it| {
            params.len = 0;
            if (!patternMatches(it.pattern, path, &params)) continue;
            for (order, 0..) |m, k| {
                if (it.method == m) has[k] = true;
            }
        }
        if (has[0]) has[1] = true;
        var n: usize = 0;
        for (order, 0..) |m, k| {
            if (!has[k]) continue;
            const name = @tagName(m);
            const need = name.len + (if (n != 0) @as(usize, 2) else 0);
            if (n + need > buf.len) break;
            if (n != 0) {
                buf[n] = ',';
                buf[n + 1] = ' ';
                n += 2;
            }
            @memcpy(buf[n .. n + name.len], name);
            n += name.len;
        }
        return buf[0..n];
    }
};

fn trimSlash(s: []const u8) []const u8 {
    if (s.len > 0 and s[0] == '/') return s[1..];
    return s;
}

const SegIter = struct {
    s: []const u8,
    i: usize = 0,
    done: bool = false,

    fn next(self: *SegIter) ?[]const u8 {
        if (self.done) return null;
        if (self.i >= self.s.len) {
            self.done = true;
            return null;
        }
        const start = self.i;
        const end = std.mem.indexOfScalarPos(u8, self.s, start, '/') orelse self.s.len;
        self.i = end + 1;
        if (end == self.s.len) self.done = true;
        return self.s[start..end];
    }
};

fn patternMatches(pattern: []const u8, path: []const u8, params: *Params) bool {
    const hay = trimSlash(path);
    var pit = SegIter{ .s = trimSlash(pattern) };
    var xit = SegIter{ .s = hay };
    while (true) {
        const p = pit.next();
        if (p == null) return xit.next() == null;
        const seg = p.?;

        // 通配段必须在吃掉 path 的对应段之前处理，否则剩余路径算错
        if (seg.len > 0 and seg[0] == '*') {
            const name: []const u8 = if (seg.len > 1) seg[1..] else "path";
            params.add(name, hay[@min(xit.i, hay.len)..]);
            return true;
        }

        const got = xit.next() orelse return false;
        if (seg.len > 0 and seg[0] == ':') {
            if (got.len == 0) return false;
            params.add(seg[1..], got);
            continue;
        }
        if (!std.mem.eql(u8, seg, got)) return false;
    }
}

test "静态段、参数段、通配段" {
    var r = Router.init(std.testing.allocator);
    defer r.deinit();
    try r.get("/api/bookmarks/:id", struct {
        fn h(_: *Ctx) anyerror!void {}
    }.h);
    try r.get("/static/*path", struct {
        fn h(_: *Ctx) anyerror!void {}
    }.h);

    var params: Params = .{};
    try std.testing.expect(r.match(.GET, "/api/bookmarks/42", &params) == .found);
    try std.testing.expectEqualStrings("42", params.get("id").?);

    try std.testing.expect(r.match(.GET, "/static/app.js", &params) == .found);
    try std.testing.expectEqualStrings("app.js", params.get("path").?);

    try std.testing.expect(r.match(.GET, "/nope", &params) == .not_found);
    try std.testing.expect(r.match(.POST, "/api/bookmarks/42", &params) == .method_mismatch);
}

test "运行时静态挂载：两个目录、前缀不吃同类词" {
    var r = Router.init(std.testing.allocator);
    defer r.deinit();
    try r.staticMount("/fa", "src");
    try r.staticMount("/fb", "examples");

    var params: Params = .{};
    const a = switch (r.match(.GET, "/fa/server.zig", &params)) {
        .static_file => |root| root,
        else => unreachable,
    };
    try std.testing.expectEqualStrings("src", a);
    try std.testing.expectEqualStrings("server.zig", params.get("path").?);

    const b = switch (r.match(.HEAD, "/fb/bench.zig", &params)) {
        .static_file => |root| root,
        else => unreachable,
    };
    try std.testing.expectEqualStrings("examples", b);
    try std.testing.expectEqualStrings("bench.zig", params.get("path").?);

    // `/fake` 不能被 `/fa` 前缀吃掉
    try std.testing.expect(r.match(.GET, "/fake/x", &params) == .not_found);
    // POST 不走静态
    try std.testing.expect(r.match(.POST, "/fa/server.zig", &params) == .not_found);
}
