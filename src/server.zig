//! 服务端：accept 循环 + 每请求一个 arena。
//!
//! 契约：
//! - 默认一个连接只处理一个请求（`connection: close`）；`Config.keep_alive = true` 时同一连接
//!   最多 `keep_alive_max_requests` 个请求，且同时空等的连接不超过 `keep_alive_max_idle_conns`。
//! - `Config.workers` 个线程共享 listen socket 各接各的；handler 碰共享状态自己保证线程安全。
//! - handler 抛错一律转 500 JSON，并且日志里带错误名。
//! - 响应体默认攒内存后一次发；`Response.stream()` 则是「头先发、body 边算边写」（Z-07）。
const std = @import("std");
const builtin = @import("builtin");
const router = @import("router.zig");
const Ctx = @import("ctx.zig").Ctx;
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const errors = @import("errors.zig");

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// 请求体上限，超过返回 413
    max_body: usize = 8 * 1024 * 1024,
    /// 单连接读/写缓冲
    buffer_size: usize = 16 * 1024,
    /// 交给 handler 的上下文数据（db 句柄之类），框架不解释
    /// 应用上下文（Z-11）：用 `Config{...}.withApp(&g_app)` 设置，handler 里 `ctx.app(T)` 取。
    app: ?*anyopaque = null,
    /// 由 withApp 自动填的类型名，别手改
    app_type: ?[]const u8 = null,
    /// 并发工作线程数：1 = 单线程串行（v0.2 行为），>1 时多线程共享同一个 listen socket 各自 accept
    /// 上限 8，超过按 8 处理。注意：handler 若操作共享状态（如 sqlite），必须自己保证线程安全。
    workers: usize = 1,
    /// 路由前全局钩子（局域网守卫之类）；返回 false 表示已自行写好响应，不再进路由。
    before: ?*const fn (*Ctx) anyerror!bool = null,
    /// 自证钩子：打开后在每条请求结束时向 stderr 打 `bench <path> <µs>`（服务端净耗时）
    bench_timing: bool = false,
    /// 优雅退出：装控制台处理函数（Ctrl-C / 关控制台 / 注销），停下 accept 让 `run` 正常返回，
    /// 调用方拿回控制权自己做收尾（停后台线程、关库）。默认 false = 旧行为（进程被直接杀掉）。
    graceful_shutdown: bool = false,
    /// 错误页（404/405/413/500 等）是否按 `Accept` 出 HTML 版；false 时永远 JSON（Z-15）
    html_errors: bool = true,
    /// keep-alive（Z-13）：默认 **关**，等于一连接一请求。打开后同一连接可连续处理多个请求。
    ///
    /// 代价是硬的：Windows 上 std 的「定时 socket 读」没实现——`operateTimeout` 对 net_read/net_send
    /// 直接返回 `error.ConcurrencyUnavailable`（std/Io/Threaded.zig: `if (concurrency) return
    /// error.ConcurrencyUnavailable; // TODO integrate with overlapped I/O`），所以等下一个请求只能
    /// 阻塞在 read 上、把一个 worker 钉住。框架的应对是**名额**而不是定时：同时空等的连接有上限，
    /// 名额用完就回 `connection: close` 让客户端重开，保证任何时刻都留得下 worker 去 accept。
    keep_alive: bool = false,
    /// 单连接最多处理几个请求，到顶就回 `connection: close`（防客户端一直占着）
    keep_alive_max_requests: u32 = 64,
    /// 同时允许几条连接空等下一个请求。0 = 自动：`workers - 2`（workers=1 时为 0，即 keep-alive 实际不生效）。
    /// 自动值按浏览器「一个站 6 条连接」对齐：workers=8 → 6 条能留下，2 个 worker 随时能接新连接。
    keep_alive_max_idle_conns: u32 = 0,

    /// 绑定应用上下文并打上类型标记（Z-11）：`Config{ .port = 8080 }.withApp(&g_store)`。
    /// 之后 handler 里 `ctx.app(Store)` 取回同一个指针；类型写错会 panic 并打印两端类型名。
    pub fn withApp(self: Config, ptr: anytype) Config {
        const T = std.meta.Child(@TypeOf(ptr));
        var c = self;
        c.app = @ptrCast(ptr);
        c.app_type = @typeName(T);
        return c;
    }
};

// ── 退出闸 ──────────────────────────────────────────────────────────────
var g_stop = std.atomic.Value(bool).init(false);
var g_shutdown_done = std.atomic.Value(bool).init(false);
/// 正在处理请求的 worker 数（收尾时等它归零，别在半路上退进程）
var g_busy = std.atomic.Value(u32).init(0);
/// 正在等「同一连接下一个请求」的连接数（keep-alive 名额靠它）
var g_idle = std.atomic.Value(u32).init(0);
/// 退出时要「自连」的地址：拿它把阻塞在 accept 的 worker 叫醒。
var g_poke_addr: ?std.Io.net.IpAddress = null;
var g_poke_times: usize = 1;

/// 请求收尾：控制台处理函数会调它；应用也可以在路由里调（测试 `/__shutdown` 就是这么做的）。
/// 设置后 200 ms 内 accept 会停、`run` 返回。
pub fn requestShutdown() void {
    g_stop.store(true, .seq_cst);
}

pub fn shutdownRequested() bool {
    return g_stop.load(.seq_cst);
}

pub fn run(gpa: std.mem.Allocator, io: std.Io, r: *router.Router, config: Config) !void {
    const addr = try std.Io.net.IpAddress.parse(config.host, config.port);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    const workers = @max(1, @min(config.workers, 8));
    std.log.info("zhttp listening on http://{s}:{d} (workers={d})", .{ config.host, config.port, workers });

    // 退出闸的看门线程：Ctrl-C / requestShutdown 之后用「自连」把阻塞在 accept 的 worker 叫醒。
    // 不在这里关 listener —— 跨线程 deinit 会和正在 accept 的线程撞在 AFD 的 unreachable 上（实测崩过）。
    // 200 ms 一次空转；对这个量级的进程，空闲 CPU 实测仍在 0%。
    g_busy.store(0, .seq_cst);
    g_idle.store(0, .seq_cst);
    g_poke_addr = std.Io.net.IpAddress.parse(pokeHost(config.host), config.port) catch null;
    g_poke_times = workers;
    if (config.graceful_shutdown) installCtrlHandler();
    if (std.Thread.spawn(.{}, watchShutdown, .{io})) |th| {
        th.detach();
    } else |err| {
        std.log.warn("shutdown watcher not started: {s}", .{@errorName(err)});
    }

    if (workers == 1) {
        // 单线程：没有多余的线程可以空等，keep-alive 直接不算数，主线程负责收尾
        try acceptLoop(io, gpa, &listener, r, config, false);
    } else {
        // 多线程：worker 都能留 keep-alive；主线程专门当收尾线程（它要是也去 accept，
        // 一旦在某条空等连接上阻塞，就没人执行下面的收尾逻辑了——实测会卡住退不出去）
        var threads: [8]std.Thread = undefined;
        var spawned: usize = 0;
        for (0..workers) |_| {
            threads[spawned] = std.Thread.spawn(.{}, acceptLoop, .{ io, gpa, &listener, r, config, true }) catch |err| {
                std.log.warn("worker spawn failed: {s}", .{@errorName(err)});
                break;
            };
            spawned += 1;
        }
        std.log.info("zhttp workers started: {d}", .{spawned});
        while (!g_stop.load(.seq_cst) and spawned != 0) {
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
        }

        // 收尾：先等还在干活儿的 worker 收手（≤600 ms）。空等的 keep-alive 连接叫不醒（见 Config 注释：
        // Windows 没有定时 socket 读），所以这时不 join —— 它们只在 read 上挂着，既没拿库也没在事务里，
        // 缓冲也在各自线程栈上，交给进程退出回收；为此阻塞住进程才是真故障。
        var waited_ms: u32 = 0;
        while (waited_ms < 600) : (waited_ms += 10) {
            if (g_busy.load(.seq_cst) == 0 and g_idle.load(.seq_cst) == 0) break;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
        }
        const leftover = g_busy.load(.seq_cst) != 0 or g_idle.load(.seq_cst) != 0;
        if (leftover) {
            std.log.warn("shutdown: {d} idle keep-alive connection(s) left to process exit (busy={d})", .{ g_idle.load(.seq_cst), g_busy.load(.seq_cst) });
        } else {
            for (threads[0..spawned]) |th| th.join();
        }
    }
    g_poke_addr = null;
    g_shutdown_done.store(true, .seq_cst);
}

/// 每个工作线程都跑这一份：共享同一个 listener，由内核决定谁拿到新连接。
fn acceptLoop(
    io: std.Io,
    gpa: std.mem.Allocator,
    listener: *std.Io.net.Server,
    r: *router.Router,
    config: Config,
    /// 主线程的 acceptLoop 传 false：它一旦在空等里阻塞，就没人负责收尾（实测会卡死退出）。
    allow_keep_alive: bool,
) !void {
    while (true) {
        const conn = listener.accept(io) catch |err| {
            // 退出时监听 socket 已被主线程关掉，accept 报错属预期，不是故障
            if (g_stop.load(.seq_cst)) return;
            std.log.warn("accept failed: {s}", .{@errorName(err)});
            continue;
        };
        // 退出闸：看门线程用「自连」把我叫醒，这一条连接不接客，直接关掉走人
        if (g_stop.load(.seq_cst)) {
            var wake = conn;
            wake.close(io);
            return;
        }
        handleConnection(io, gpa, conn, r, config, allow_keep_alive) catch |err| {
            std.log.warn("connection closed with: {s}", .{@errorName(err)});
        };
    }
}

/// 从空等区出来：注销登记位 + 归还名额。
fn releaseIdle(holds: bool) void {
    if (!holds) return; // 首条请求不进空等区，别动名额
    _ = g_idle.fetchSub(1, .seq_cst);
}

/// keep-alive 的空等名额：0 表示这条连接不许留（workers=1 时就是这种情况）。
fn keepAliveIdleCap(config: Config) u32 {
    if (!config.keep_alive) return 0;
    const workers = @max(1, @min(config.workers, 8));
    if (config.keep_alive_max_idle_conns != 0) return @min(config.keep_alive_max_idle_conns, workers);
    if (workers <= 2) return workers - 1;
    return workers - 2;
}

fn handleConnection(
    io: std.Io,
    gpa: std.mem.Allocator,
    conn: std.Io.net.Stream,
    r: *router.Router,
    config: Config,
    allow_keep_alive: bool,
) !void {
    var stream = conn;
    defer stream.close(io);

    var peer_buf: [64]u8 = undefined;
    const peer_str = peerAddress(stream.socket.address, &peer_buf);

    // 缓冲优先放栈上（默认 16 KB 就够）：空等连接在退出时是被留在进程里的，
    // 堆上分配会让 Debug 分配器在收尾时刷一堆「泄漏」——那不是泄漏，是没法回收的线程栈。
    const stack_pair = config.buffer_size <= 16 * 1024;
    var local: [2 * 16 * 1024]u8 = undefined;
    const rbuf = if (stack_pair) local[0..config.buffer_size] else try gpa.alloc(u8, config.buffer_size);
    defer if (!stack_pair) gpa.free(rbuf);
    const wbuf = if (stack_pair) local[config.buffer_size..][0..config.buffer_size] else try gpa.alloc(u8, config.buffer_size);
    defer if (!stack_pair) gpa.free(wbuf);

    var reader = stream.reader(io, rbuf);
    var writer = stream.writer(io, wbuf);
    var http_server = std.http.Server.init(&reader.interface, &writer.interface);

    var body_buf: [64 * 1024]u8 = undefined;
    var served: u32 = 0;
    const idle_cap = if (allow_keep_alive) keepAliveIdleCap(config) else 0;

    while (true) {
        // 首条请求不占名额（客户端连上就该立刻发头）；之后进「空等区」，进出都要还名额。
        var holds_idle = false;
        if (served != 0) {
            if (g_idle.fetchAdd(1, .seq_cst) >= idle_cap) {
                _ = g_idle.fetchSub(1, .seq_cst);
                return; // 名额用完：关掉这条，客户端自己重开
            }
            holds_idle = true;
        }

        var head = http_server.receiveHead() catch |err| {
            releaseIdle(holds_idle);
            if (err == error.HttpHeadersInvalid or err == error.HttpConnectionClosing) return;
            return err;
        };
        releaseIdle(holds_idle);

        const keep_more = idle_cap != 0 and head.head.keep_alive and !g_stop.load(.seq_cst) and
            served + 1 < config.keep_alive_max_requests and g_idle.load(.seq_cst) < idle_cap;
        _ = g_busy.fetchAdd(1, .seq_cst);
        const serve_res = serveOne(io, gpa, &head, &body_buf, peer_str, r, config, keep_more);
        _ = g_busy.fetchSub(1, .seq_cst);
        serve_res catch |err| {
            std.log.warn("connection closed with: {s}", .{@errorName(err)});
            return;
        };
        served += 1;
        if (!keep_more) return;
    }
}

/// 处理一条已经收到头的请求：路由 → 写响应。keep_more 决定响应写不写 `connection: close`。
fn serveOne(
    io: std.Io,
    gpa: std.mem.Allocator,
    head: *std.http.Server.Request,
    body_buf: *[64 * 1024]u8,
    peer_str: []const u8,
    r: *router.Router,
    config: Config,
    keep_more: bool,
) !void {
    const t_begin = if (config.bench_timing) std.Io.Clock.now(.awake, io) else null;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var req = Request.init(head, arena);
    req.remote_addr = arena.dupe(u8, peer_str) catch peer_str;
    // accept 必须在建 body reader 之前读：readerExpectNone 会 invalidate head（Z-03b）
    const wants_html = errors.acceptsHtml(req.header("accept"));
    // body reader 必须在 init 之后、respond 之前建好：readerExpectNone 会 invalidate head 字符串。
    req.body_reader = head.readerExpectNone(body_buf);
    var res = Response.init(arena);
    var params: router.Params = .{};
    var ctx = Ctx{
        .io = io,
        .arena = arena,
        .req = &req,
        .res = &res,
        .params = &params,
        .app_ptr = config.app,
        .app_type = config.app_type,
        .error_pages_html = config.html_errors,
        .client_wants_html = wants_html,
    };

    // 超限直接拒：`content-length` 超过 `max_body` 时连 body 都不读，省得把 9 MB 拖进来再 413
    const too_big = (req.content_length orelse 0) > config.max_body;
    var routed = !too_big;
    if (too_big) {
        try errors.render(&ctx, errors.payload_too_large);
    } else if (config.before) |hook| {
        routed = hook(&ctx) catch |err| blk: {
            try fail(&ctx, err);
            break :blk false;
        };
    }
    if (routed) {
        // HEAD 降级到 GET 匹配（Z-19）：路由只需注册 GET，HEAD 复用同一 handler，只发头不发体。
        const route_method: std.http.Method = if (req.method == .HEAD) .GET else req.method;
        switch (r.match(route_method, req.path, &params)) {
        .found => |handler| handler(&ctx) catch |err| try fail(&ctx, err),
        .static_file => |root| @import("static.zig").serveFile(&ctx, root) catch |err| try fail(&ctx, err),
        .method_mismatch => {
            // 405 必须报出该路径支持什么（Z-19）；GET 在册时 Allow 自动含 HEAD。
            var allow_buf: [64]u8 = undefined;
            const allow = r.allowedMethods(req.path, &allow_buf);
            if (allow.len > 0) try res.setHeader("allow", allow);
            if (r.method_not_allowed_handler) |handler| {
                handler(&ctx) catch |err| try fail(&ctx, err);
            } else {
                try errors.render(&ctx, errors.method_not_allowed);
            }
        },
        .not_found => {
            if (r.not_found_handler) |handler| {
                handler(&ctx) catch |err| try fail(&ctx, err);
            } else {
                try errors.render(&ctx, errors.not_found);
            }
        },
        }
    }

    // 计时先取：排空 body 属于等客户端，不该算进服务端净算力
    const handled_ns: ?i128 = if (t_begin) |begin| blk: {
        const end = std.Io.Clock.now(.awake, io);
        break :blk @intCast(end.nanoseconds - begin.nanoseconds);
    } else null;

    // 收尾：把没读完的 body 排掉。handler 常常不看 body（POST 只带 `{}`），
    // 带着未读数据 close 在 Windows 上会发 RST，客户端偶发 WinError 10054。
    // 必须在 respond 之前排：std 的 body reader 只在 received_head 状态有效，响应后指针会失效。
    if (!too_big) req.drainBody(config.max_body);

    if (res.headers.items.len == 0) {
        try res.setHeader("content-type", "text/plain; charset=utf-8");
    }

    // Date 是 HTTP/1.1 的 SHOULD 而 std 不自带（Z-19）：每个响应都发，取墙钟。
    var date_buf: [40]u8 = undefined;
    try res.setHeader("date", @import("httpdate.zig").now(io, &date_buf));

    // HEAD 只发头（Z-19）：body 一个字节都不写，但 content-length 要报成「GET 会是多长」。
    const head_only = req.method == .HEAD;

    if (res.stream_fn) |stream_fn| {
        // 流式（Z-07）：头先发出去，body 由 handler 的回调一块块写。这里不再攒整份内容，
        // 峰值内存从「响应体大小」降到「发送缓冲 16 KB」。
        var send_buf: [16 * 1024]u8 = undefined;
        // HEAD 且长度未知时把 content_length 报 0：chunked 的 end() 会写终止块，
        // 那在 HEAD 里就是 body 字节，客户端会把它当内容（Z-19 实测）。
        const stream_len: ?usize = if (head_only) (res.stream_length orelse 0) else res.stream_length;
        var body_writer = try head.respondStreaming(&send_buf, .{
            .content_length = stream_len,
            .respond_options = .{
                .status = res.status,
                .keep_alive = keep_more and !too_big,
                .extra_headers = res.headers.items,
            },
        });
        if (head_only) {
            // eliding writer 会丢弃字节但照扣 content-length 余额：核销后 end() 才不会 assert。
            if (res.stream_length) |n| try body_writer.writer.splatByteAll('x', n);
            try body_writer.end();
        } else {
            stream_fn(&body_writer.writer, res.stream_ctx) catch |err| {
                // 头已经发出去了，状态码改不了：尽力写终止符再断开，别把客户端吊在半截 chunked 流里
                body_writer.end() catch {};
                std.log.err("stream aborted after headers sent: {s}", .{@errorName(err)});
                return err;
            };
            try body_writer.end();
        }
    } else if (head_only) {
        // 定长 body 的 HEAD 直接交给 std：respond() 自己会跳过 body，content-length 照报原长度。
        try head.respond(res.body.items, .{
            .status = res.status,
            .keep_alive = keep_more and !too_big,
            .extra_headers = res.headers.items,
        });
    } else {
        try head.respond(res.body.items, .{
            .status = res.status,
            .keep_alive = keep_more and !too_big,
            .extra_headers = res.headers.items,
        });
    }

    if (handled_ns) |ns| {
        // 第三段是读 body 的耗时；total 减去它才是服务端净算力（不含等客户端发请求头的时间）
        std.debug.print("bench {s} {d} {d}\n", .{
            req.path,
            @divTrunc(ns, 1000),
            @divTrunc(@as(i128, req.body_ns), 1000),
        });
    }
}

/// handler 的错误 → HTTP 状态。未识别的错误按 500 处理并记日志。
fn fail(ctx: *Ctx, err: anyerror) !void {
    ctx.res.reset();
    const spec = switch (err) {
        error.BadRequest => errors.bad_request,
        error.NotFound => errors.not_found,
        error.Forbidden => errors.forbidden,
        error.StreamTooLong, error.PayloadTooLarge => errors.payload_too_large,
        else => blk: {
            std.log.err("handler error: {s}", .{@errorName(err)});
            break :blk errors.internal;
        },
    };
    try errors.render(ctx, spec);
}

/// 取对端地址：直接用 accept 带回来的 socket.address（Zig 后端走 AFD，句柄不是 winsock SOCKET，getpeername 不可用）。
fn peerAddress(address: std.Io.net.IpAddress, buf: *[64]u8) []const u8 {
    switch (address) {
        .ip4 => |a| {
            return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{
                a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3],
            }) catch "";
        },
        .ip6 => |a| {
            var loopback = true;
            for (a.bytes[0..15]) |b| {
                if (b != 0) {
                    loopback = false;
                    break;
                }
            }
            if (loopback and a.bytes[15] == 1) return "::1";
            var n: usize = 0;
            for (a.bytes, 0..) |b, i| {
                if (i > 0 and i % 2 == 0) {
                    buf[n] = ':';
                    n += 1;
                }
                const hi: u8 = b >> 4;
                const lo: u8 = b & 15;
                buf[n] = if (hi < 10) '0' + hi else 'a' + (hi - 10);
                n += 1;
                buf[n] = if (lo < 10) '0' + lo else 'a' + (lo - 10);
                n += 1;
            }
            return buf[0..n];
        },
    }
}

/// 把 0.0.0.0 之类的通配绑定换成能连的回环地址。
fn pokeHost(host: []const u8) []const u8 {
    if (std.mem.eql(u8, host, "0.0.0.0")) return "127.0.0.1";
    if (std.mem.eql(u8, host, "::") or std.mem.eql(u8, host, "[::]")) return "::1";
    return host;
}

/// 看门线程：等退出请求，然后「自连」若干次把阻塞在 accept 的 worker 逐个叫醒。
/// 自连要 200 ms 间隔：每次连接都要走一遍 accept 才能让下一个 worker 醒来。
fn watchShutdown(io: std.Io) void {
    while (!g_stop.load(.seq_cst)) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
    }
    const addr = g_poke_addr orelse {
        std.log.info("zhttp shutdown: worker(s) already gone, nothing to wake", .{});
        return;
    };
    const want = g_poke_times;
    // 先print再poke：唤醒很快，主线程可能在最后一行打完前就把进程交还给系统（bench 实测会丢尾行）
    std.log.info("zhttp shutdown: waking {d} accept worker(s)", .{want});
    var sent: usize = 0;
    while (sent < want) : (sent += 1) {
        // 连不上说明剩下的 worker 已经自己退了（后连的那几下会被这一下吃掉）
        var s = addr.connect(io, .{ .mode = .stream }) catch break;
        s.close(io);
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(20), .awake) catch {};
    }
    std.log.info("zhttp shutdown: woke {d}/{d} accept worker(s)", .{ sent, want });
}

fn installCtrlHandler() void {
    if (builtin.os.tag == .windows) installCtrlHandlerWindows();
}

fn installCtrlHandlerWindows() void {
    if (builtin.os.tag != .windows) return;
    _ = win.SetConsoleCtrlHandler(consoleCtrlHandler, 1);
}

/// 控制台事件（Ctrl-C / Ctrl-Break / 关窗 / 注销 / 关机）一律当退出请求。
/// 关窗事件系统只给约 5 s（注销/关机更短），所以这里最多等 3 s 让 run 收尾完再返回 1。
fn consoleCtrlHandler(event: u32) callconv(.winapi) u32 {
    _ = event;
    g_stop.store(true, .seq_cst);
    var waited: u32 = 0;
    while (!g_shutdown_done.load(.seq_cst) and waited < 3000) : (waited += 20) {
        win.Sleep(20);
    }
    return 1; // 已处理：别让系统直接杀进程
}

const win = struct {
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) u32, add: i32) callconv(.winapi) i32;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
};
