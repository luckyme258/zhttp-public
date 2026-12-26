# zhttp

最小、通用的 **Zig HTTP 服务框架**。目标很朴素：写一个小服务时，不用每次重写 accept 循环、路由匹配、JSON 响应、静态文件。

**定位**：给本机小工具 / 内网小服务用的 HTTP 框架，**不对标 Flask/Django/Express**。
能干什么、明确不干什么，见 [docs/LIMITS.md](docs/LIMITS.md)；动代码前先读 [CONTRACT.md](CONTRACT.md)。

> English: a minimal, dependency-free HTTP server framework for Zig, for personal tools and
> LAN services (not a general-purpose web framework). Zig 0.17.1+, MIT licensed.
> Everything is verified by unit tests + local benchmark probes; no TLS / no timeouts /
> no compression — put it behind nginx or caddy if you need those.

- 实测环境：**Zig 0.17.1**（Windows x64），`zig build test` 全绿，三个示例可跑。
- 依赖：只有标准库，没有第三方包，没有 C 依赖。
- 体积取向：`ReleaseSmall` 下单个 exe 几百 KB 量级（无 sqlite 时）。

> 名字是占位，随时可改：目录名 + `build.zig` 里的 `addModule("zhttp", ...)` + 示例里的 `@import("zhttp")`，共三处。

## 最小用法

```zig
const std = @import("std");
const zhttp = @import("zhttp");

fn ping(ctx: *zhttp.Ctx) !void {
    try ctx.res.json(.{ .pong = true });
}

fn register(r: *zhttp.Router) anyerror!void {
    try r.get("/ping", ping);
}

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    try zhttp.runWith(gpa, threaded.io(), .{ .port = 8099 }, register);
}
```

## 快速开始（三条命令）

```bash
git clone https://github.com/luckyme258/zhttp-public.git
cd zhttp
zig build run-ping        # 打开 http://127.0.0.1:8099/ping
```

要求：Zig **0.17.1**（`zig version` 先确认）。要当依赖用：

```bash
zig fetch --save=zhttp https://github.com/luckyme258/zhttp-public/archive/refs/tags/v0.10.0.tar.gz
```

然后在 `build.zig` 里 `const dep = b.dependency("zhttp", .{ .target = target, .optimize = optimize });`
并把 `dep.module("zhttp")` 加进 `imports`。

Zig 0.17 把网络/文件收进了 `std.Io`，所以入口必须先建 `std.Io.Threaded` 拿 `io`，再交给框架。

## 现有能力（v0.10）

| 能力 | 状态 | 说明 |
|---|---|---|
| 路由 | ✅ | 静态段、`:param`、`*path` 通配；按注册顺序匹配 |
| 请求 | ✅ | method / path / query（percent-decode）/ body / content-type / 对端地址 / 请求头；头在 `init` 时快照，建好 body reader 之后 `req.header()` 仍可读（Z-19 修正） |
| 响应 | ✅ | 状态码、任意头、text / html / json / 原始 bytes、`setCookie` / `clearCookie` |
| JSON | ✅ | `ctx.res.json(value)` 走 `std.json`；`ctx.bodyJson(T, max)` 反序列化 |
| 静态文件 | ✅ | `zhttp.static.serve("static")`，按扩展名给 content-type，拒路径穿越 |
| 请求级 arena | ✅ | `ctx.allocator()`，请求结束整体释放 |
| 错误模型 | ✅ | handler 抛 `error.BadRequest/NotFound/Forbidden/StreamTooLong` 自动映射状态码，其余转 500 |
| multipart | ✅ | `zhttp.multipart`：`parse` / `find` / `read`，684 KB 上传 P95 **343 µs**（`bench/results/server-20261225-1613.json`） |
| 路由前钩子 | ✅ | `Config.before`：返回 `true` 即请求被吃掉，全局守卫（登录、白名单）就靠它 |
| 并发 | ✅ | `Config.workers`（上限 8），N 线程共享 listen socket 各接各的；8 客户端满载 P95 **43 µs**（同上归档）；`/ping` P50 **31 µs**、静态 P95 **453 µs**、JSON P95 **136 µs** |
| 自证钩子 | ✅ | `Config.bench_timing` 每请求打 `bench <path> <total_us> <body_us>` |
| 单元测试 | ✅ | `zig build test` |
| keep-alive | ✅ | `Config.keep_alive` **默认关**；打开后是**名额制**（`keep_alive_max_requests` 默认 64、`keep_alive_max_idle_conns` 默认自动 `workers-2`）。同连接 60 次 P50 **0.211 ms** vs 新建连接 0.893 ms；Windows 没有可用的定时 socket 读，所以空闲连接靠占 worker 名额活着（Z-13，见 `CONTRACT.md` 十七） |
| 流式响应 | ✅ | `res.stream()`（chunked）/ `res.streamSized()`（content-length）：头先发、body 回调里边算边写，峰值内存只剩 16 KB 发送缓冲；2 MB 流式头到达 0.48 ms vs 收完 47.1 ms，60 次后 RSS 无增长（Z-07） |
| 表单 | ✅ | `ctx.form(name)`：只认 urlencoded，重复键取首个、`+`→空格；`ctx.body()` 带缓存，body 只读一次（Z-04） |
| 头帮手 | ✅ | `res.noStore()`、`res.attachment(ascii)`、`res.setCookie()` / `clearCookie()`（Z-06） |
| 测试客户端 | ✅ | `zhttp.testing.Client`：不打端口、不 sleep 地跑路由断言（Z-09） |
| 运行时静态根 | ✅ | `Router.staticMount(prefix, root)`：同一进程挂多个目录，路由优先（Z-12） |
| 错误页 | ✅ | `zhttp.errors`：404/405/413/500 默认 JSON（与 v0.6 逐字节一致），`Accept: text/html` 时出固定 HTML 模板；超限 body 读前直接 413（Z-15） |
| 应用上下文 | ✅ | `Config{...}.withApp(&g_app)` + `ctx.app(T)`，类型名比对，写错立刻 panic（Z-11，`examples/app_guard.zig` 自证） |
| JSON 尾换行 | ✅ | `res.json`/`jsonRaw` 体末尾带 `\n`，与 Flask `jsonify` 逐字节一致（`/api/bookmarks` 109 989 B，Z-17） |
| 协议基线 | ✅ | 每响应带 `date`（RFC 1123 GMT）；405 带 `allow`（GET 在册自动含 HEAD）；HEAD 不用单独注册，自动降级到 GET 且只发头、`content-length` 照报原长度（Z-19） |
| 静态缓存 | ✅ | 每个静态文件带 `etag`（size-mtime）+ `last-modified` + `accept-ranges: bytes`；`If-None-Match`（支持 `*`/多值/`W/`）与 `If-Modified-Since` 命中回 304 空 body（Z-20） |
| 静态 Range | ✅ | 单段 `bytes=a-b` / `a-` / `-n` → 206 + `content-range`；越界或坏格式 416 + `bytes */size`；多段按 RFC 忽略 Range 回 200 整份（Z-21） |
| 静态 gzip | ❌ | 仍只做整份明文发送（压缩未做） |
| 优雅退出 | ✅ | `Config.graceful_shutdown`：Ctrl-C / 关窗 → 停 accept 让 `run` 返回（Z-05） |
| 数据库 | ❌ | 不进框架（见 CONTRACT.md 五、红线） |

能力清单与红线以 `CONTRACT.md` 为准，本表只是速查；哪个算完成看 `TICKETS.md` 状态总览。

## 实测数字（本机 Windows x64 / Zig 0.17.1 / 双核 A4-5300）

| 指标 | 数值 |
|---|---|
| `/ping` P50 / P95 | 约 39 µs / 47 µs |
| JSON（100 KB）P50 / P95 | 约 142 µs / 166 µs |
| 静态 105 KB P50 / P95 | 约 419 µs / 487 µs |
| 684 KB multipart 上传 P95 | 约 697 µs |
| 8 并发 P95 | 约 51 µs |
| 空载 RSS | 5.6 MB |
| 进程内冷启（boot → ready_to_listen） | 33 ms |

复现：`bench/server_stats.py`（自起进程、零端口占用）、`bench/protocol_probe.py`（Date / HEAD / 405 / 304 / Range 共 28 条判据）。

## 目录

```
zhttp/
├─ src/
│  ├─ zhttp.zig      入口与公开导出
│  ├─ ctx.zig        请求上下文（arena、param、query、body、json、header、cookie）
│  ├─ request.zig    请求封装 + percent-decode + 对端地址 + 排空 body
│  ├─ response.zig   响应封装（text/html/json/bytes/cookie）
│  ├─ router.zig     路由与参数
│  ├─ multipart.zig  multipart/form-data 解析
│  ├─ static.zig     静态文件
│  └─ server.zig     accept 循环、workers、错误映射、计时钩子
├─ examples/
│  ├─ ping.zig       最小示例
│  ├─ echo.zig       query / body / json
│  └─ files.zig      静态文件
├─ (产品已拆出)   LikeBox 的 Zig 版在独立仓 luckyme258/likebox（私有仓，本地开发用）
├─ bench/            四条固定通道 + 结果归档 results/（样本启动时自造到 bench/tmp/，不入库）
├─ scripts/          accept.ps1 一键总闸
├─ DOCS.md           文档地图（不知道读哪份先看它）
├─ CONTRACT.md       契约、红线、变更流程（**动代码前先读**）
├─ TICKETS.md        工单与状态总览
└─ build.zig
```

## 跑起来

```bash
zig build test          # 单元测试（17 个）
zig build               # 编译五个示例：ping / echo / files / bench / app_guard
zig build run-ping      # http://127.0.0.1:8099/ping
zig build run-echo      # 8098
zig build run-files     # 8097
```

## 设计取舍

- **响应先攒在内存里再发**：handler 可以随意改状态码和头，不用关心发送顺序；代价是响应体不能超过内存。
- **每请求一个 arena**：不写 `defer free` 也不会漏，但也不能把 arena 上的指针存到全局。
- **并发靠静态线程数**：`Config.workers` 决定开几个线程共享 listen socket，不做异步运行时、不做连接池、不做背压；线程安全责任交给应用侧（LikeBox 的做法是每线程一条 sqlite 连接，见独立仓 `luckyme258/likebox`）。
- **不做 ORM、不做模板引擎**：见 CONTRACT.md，这两样会把框架拖成第二个业务层。

## 许可证

MIT，见 [LICENSE](LICENSE)。
