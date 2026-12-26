//! HTTP 日期串（Z-19）：`Thu, 25 Dec 2026 11:04:00 GMT`。
//!
//! Date（每响应都发）与 Last-Modified（静态文件）共用同一格式化器，
//! 保证两者口径完全一致，客户端拿 Last-Modified 回填 If-Modified-Since 能逐字节命中。
const std = @import("std");

/// unix 秒 → RFC 1123 GMT。buf 至少 30 字节；格式化失败时返回固定串（不会发生）。
pub fn format(secs: u64, buf: []u8) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const epoch_day = es.getEpochDay();
    const yd = epoch_day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    // 1970-01-01 是周四（4）。weekday 与同年日期都要从 unix 天推，不能从月内日推。
    const wd: usize = @intCast((epoch_day.day + 4) % 7);
    const wnames = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const mnames = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const m = @intFromEnum(md.month);
    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        wnames[wd],
        md.day_index + 1,
        mnames[m - 1],
        yd.year,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch "Thu, 01 Jan 1970 00:00:00 GMT";
}

/// 当前墙钟 → RFC 1123 GMT。
pub fn now(io: std.Io, buf: []u8) []const u8 {
    const ts = std.Io.Timestamp.now(io, .real);
    const secs: u64 = if (ts.nanoseconds <= 0) 0 else @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
    return format(secs, buf);
}

test "已知时刻逐字节" {
    var buf: [40]u8 = undefined;
    // 1766656800 = 2025-12-25 10:00:00 UTC（周四）
    try std.testing.expectEqualStrings("Thu, 25 Dec 2025 10:00:00 GMT", format(1766656800, &buf));
    // +365 天 = 2026-12-25 10:00:00 UTC（周五），跨年 + 星期进位
    try std.testing.expectEqualStrings("Fri, 25 Dec 2026 10:00:00 GMT", format(1766656800 + 31_536_000, &buf));
    // 0 = 1970-01-01 周四
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", format(0, &buf));
}
