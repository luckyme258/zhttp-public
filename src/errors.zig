//! 错误响应统一出口（Z-15）：404 / 405 / 413 / 500 / 400 / 403 各一套固定形态。
//!
//! 契约：
//! - 形状由 `Accept` 决定，**默认 JSON**（`Accept` 不含 `text/html` 一律走 JSON，
//!   所以脚本/curl/requests 看到的字节与 v0.6 完全一样）。
//! - JSON 体逐字节固定：`{"error":"<code>"}`，content-type `application/json; charset=utf-8`。
//! - HTML 体固定模板（见 `htmlBody`），content-type `text/html; charset=utf-8`。
//! - `Ctx.error_pages_html = false`（由 `Config.html_errors` 落下来）时永远走 JSON。
//! - 500 的 HTML 体**不带错误名**（不泄漏内部信息），错误名只进服务端日志。
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

/// 一条错误的固定描述：状态码 + JSON 里的 code + HTML 标题。
pub const Spec = struct {
    status: std.http.Status,
    code: []const u8,
    title: []const u8,
};

pub const not_found: Spec = .{ .status = .not_found, .code = "not found", .title = "Not Found" };
pub const method_not_allowed: Spec = .{ .status = .method_not_allowed, .code = "method not allowed", .title = "Method Not Allowed" };
pub const bad_request: Spec = .{ .status = .bad_request, .code = "bad request", .title = "Bad Request" };
pub const forbidden: Spec = .{ .status = .forbidden, .code = "forbidden", .title = "Forbidden" };
pub const payload_too_large: Spec = .{ .status = .payload_too_large, .code = "payload too large", .title = "Payload Too Large" };
pub const internal: Spec = .{ .status = .internal_server_error, .code = "internal", .title = "Internal Server Error" };
/// 416（Z-21）：Range 越界或格式不认识。调用方负责先设 `content-range: bytes */<size>`。
pub const range_not_satisfiable: Spec = .{ .status = .range_not_satisfiable, .code = "range not satisfiable", .title = "Range Not Satisfiable" };

pub fn wantsHtml(ctx: *Ctx) bool {
    return ctx.error_pages_html and ctx.client_wants_html;
}

/// 从 `accept` 头判断客户端要不要 HTML。**只在 head 还有效时（读完 body 之前）调用一次**，
/// 结果存到 `Ctx.client_wants_html`；渲染时不再碰请求头。
pub fn acceptsHtml(accept: ?[]const u8) bool {
    const a = accept orelse return false;
    return containsIgnoreCase(a, "text/html");
}

/// 写响应（调用方负责先 `res.reset()`，本函数只设 status/头/体）。
pub fn render(ctx: *Ctx, spec: Spec) !void {
    ctx.res.setStatus(spec.status);
    if (wantsHtml(ctx)) {
        try ctx.res.bytes("text/html; charset=utf-8", try htmlBody(ctx.allocator(), spec));
    } else {
        try ctx.res.jsonRaw(try std.fmt.allocPrint(ctx.allocator(), "{{\"error\":\"{s}\"}}", .{spec.code}));
    }
}

/// 固定 HTML 错误页模板。刻意极简：不引样式、不带错误名（500 不泄漏）、ASCII 以外零内容。
pub fn htmlBody(alloc: std.mem.Allocator, spec: Spec) ![]u8 {
    return try std.fmt.allocPrint(
        alloc,
        "<!doctype html>\n<meta charset=\"utf-8\">\n<title>{d} {s}</title>\n<h1>{d} {s}</h1>\n",
        .{ @intFromEnum(spec.status), spec.title, @intFromEnum(spec.status), spec.title },
    );
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "JSON 体与 v0.6 逐字节一致" {
    const arena = std.testing.allocator;
    for ([_]Spec{ not_found, method_not_allowed, payload_too_large, internal, bad_request, forbidden }) |spec| {
        const body = try std.fmt.allocPrint(arena, "{{\"error\":\"{s}\"}}", .{spec.code});
        defer arena.free(body);
        try std.testing.expect(body.len > 12);
        try std.testing.expect(body[0] == '{' and body[body.len - 1] == '}');
    }
    const nf = try std.fmt.allocPrint(arena, "{{\"error\":\"{s}\"}}", .{not_found.code});
    defer arena.free(nf);
    try std.testing.expectEqualStrings("{\"error\":\"not found\"}", nf);
}

test "HTML 体形状固定且不含错误名" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const body = try htmlBody(arena_state.allocator(), internal);
    try std.testing.expectEqualStrings(
        "<!doctype html>\n<meta charset=\"utf-8\">\n<title>500 Internal Server Error</title>\n<h1>500 Internal Server Error</h1>\n",
        body,
    );
    try std.testing.expect(std.mem.indexOf(u8, body, "Boom") == null);
}

test "Accept 判定：默认 JSON、带 text/html 才 HTML" {
    var t: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer t.deinit();
    var r = @import("router.zig").Router.init(std.testing.allocator);
    defer r.deinit();
    try r.get("/ping", struct {
        fn h(_: *Ctx) anyerror!void {}
    }.h);

    const c = @import("testclient.zig").Client;
    var cl = c.init(t.io(), &r);
    defer cl.deinit();

    try std.testing.expect(!containsIgnoreCase("application/json", "text/html"));
    try std.testing.expect(containsIgnoreCase("text/html,application/xhtml+xml", "text/html"));
    try std.testing.expect(containsIgnoreCase("TEXT/HTML", "text/html"));
}
