//! multipart/form-data 解析（Z-03）。
//!
//! 契约 v0.2：
//! - 只支持 `multipart/form-data`，`boundary` 从 Content-Type 里取，取不到 → 400。
//! - 不做流式：整个 body 已经在内存里（上限由调用方 `readBodyAll(max)` 决定）。
//! - 不解析嵌套 multipart、不做 filename 路径清洗（调用方自己 `std.fs.path.basename`）。
//! - 二进制安全：只有「`\r\n--boundary`」这个精确串才会被当成边界。
const std = @import("std");
const Ctx = @import("ctx.zig").Ctx;

pub const Part = struct {
    name: []const u8,
    filename: ?[]const u8,
    content_type: ?[]const u8,
    data: []const u8,
};

/// 从 Content-Type 里摘 boundary（支持带引号）
pub fn boundaryOf(content_type: []const u8) ?[]const u8 {
    const key = "boundary=";
    const idx = indexOfIgnoreCase(content_type, key) orelse return null;
    var rest = content_type[idx + key.len ..];
    rest = std.mem.trimStart(u8, rest, " ");
    if (rest.len == 0) return null;
    if (rest[0] == '"') {
        const end = std.mem.indexOfScalar(u8, rest[1..], '"') orelse return null;
        return rest[1 .. 1 + end];
    }
    var end: usize = 0;
    while (end < rest.len and rest[end] != ';' and rest[end] != ' ') : (end += 1) {}
    return rest[0..end];
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var ok = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

/// 头里取一个值（大小写不敏感的参数名），支持 `name="x"` 与 `filename="y"`
fn paramOf(headers: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const head = std.mem.trim(u8, line[0..colon], " ");
        if (!std.ascii.eqlIgnoreCase(head, "content-disposition") and
            !std.ascii.eqlIgnoreCase(head, "content-type"))
        {
            continue;
        }
        const value = line[colon + 1 ..];
        var it = std.mem.splitScalar(u8, value, ';');
        while (it.next()) |chunk| {
            const piece = std.mem.trim(u8, chunk, " ");
            const eq = std.mem.indexOfScalar(u8, piece, '=') orelse continue;
            const name = std.mem.trim(u8, piece[0..eq], " ");
            if (!std.ascii.eqlIgnoreCase(name, key)) continue;
            var out = std.mem.trim(u8, piece[eq + 1 ..], " ");
            if (out.len >= 2 and out[0] == '"' and out[out.len - 1] == '"') out = out[1 .. out.len - 1];
            return out;
        }
    }
    return null;
}

fn headerValue(headers: []const u8, header: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), header)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

pub const ParseError = error{ BadBoundary, Malformed };

pub fn parse(allocator: std.mem.Allocator, content_type: []const u8, body: []const u8) ![]Part {
    const boundary = boundaryOf(content_type) orelse return error.BadBoundary;
    const dash = try std.fmt.allocPrint(allocator, "--{s}", .{boundary});
    defer allocator.free(dash);

    if (!std.mem.startsWith(u8, body, dash)) return error.Malformed;

    var parts: std.ArrayList(Part) = .empty;
    var pos: usize = dash.len;

    while (true) {
        if (pos + 2 <= body.len and body[pos] == '-' and body[pos + 1] == '-') break; // 结束
        if (pos + 2 > body.len or body[pos] != '\r' or body[pos + 1] != '\n') return error.Malformed;
        pos += 2;

        const header_end_rel = std.mem.indexOf(u8, body[pos..], "\r\n\r\n") orelse return error.Malformed;
        const headers = body[pos .. pos + header_end_rel];
        const data_start = pos + header_end_rel + 4;

        const delim = try std.fmt.allocPrint(allocator, "\r\n{s}", .{dash});
        defer allocator.free(delim);
        const tail_idx = std.mem.indexOf(u8, body[data_start..], delim) orelse return error.Malformed;
        const data_end = data_start + tail_idx;

        const name = paramOf(headers, "name") orelse "";
        const filename = paramOf(headers, "filename");
        const ctype = headerValue(headers, "content-type");

        try parts.append(allocator, .{
            .name = name,
            .filename = filename,
            .content_type = ctype,
            .data = body[data_start..data_end],
        });

        pos = data_end + delim.len;
    }

    return parts.toOwnedSlice(allocator);
}

pub fn find(parts: []const Part, name: []const u8) ?*const Part {
    for (parts) |*part| {
        if (std.mem.eql(u8, part.name, name)) return part;
    }
    return null;
}

/// 一步到位：读 body → 解析。body 超过 max_bytes 直接 413（由 readBodyAll 抛出）。
/// 一步到位：读 body → 解析。出错时已经回过响应，返回 null。
pub fn read(ctx: *Ctx, max_bytes: usize) !?[]Part {
    const ctype = ctx.req.content_type orelse {
        ctx.res.setStatus(.bad_request);
        try ctx.res.json(.{ .@"error" = "missing content-type" });
        return null;
    };
    const body = try ctx.body(max_bytes);
    const parts = parse(ctx.allocator(), ctype, body) catch |err| {
        std.log.err("multipart parse failed: {s} body={d}", .{ @errorName(err), body.len });
        ctx.res.setStatus(.bad_request);
        try ctx.res.json(.{ .@"error" = "bad multipart" });
        return null;
    };
    return parts;
}

test "解析文本字段 + 文件字段" {
    const a = std.testing.allocator;
    const body =
        "--X-BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"title\"\r\n" ++
        "\r\n" ++
        "中文 标题\r\n" ++
        "--X-BOUND\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"收藏.html\"\r\n" ++
        "Content-Type: text/html\r\n" ++
        "\r\n" ++
        "<html>a</html>\r\n" ++
        "--X-BOUND--\r\n";

    const parts = try parse(a, "multipart/form-data; boundary=X-BOUND", body);
    defer a.free(parts);

    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("title", parts[0].name);
    try std.testing.expectEqualStrings("中文 标题", parts[0].data);
    try std.testing.expectEqualStrings("file", parts[1].name);
    try std.testing.expectEqualStrings("收藏.html", parts[1].filename.?);
    try std.testing.expectEqualStrings("<html>a</html>", parts[1].data);
    try std.testing.expectEqualStrings("text/html", parts[1].content_type.?);
}

test "带引号的 boundary" {
    const got = boundaryOf("multipart/form-data; boundary=\"abc-123\"; charset=utf-8");
    try std.testing.expectEqualStrings("abc-123", got.?);
}
