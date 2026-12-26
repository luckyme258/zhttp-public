# zhttp 契约 v0.9

> 这份文件是**唯一的接口真源**。改公开签名必须同时：① 改这里的版本号；② `zig build test` 过；
> ③ 基础示例 `ping`/`echo`/`files`（外加只服务自证的 `bench`）编译通过。这是防止「框架和应用各猜一套」的唯一手段。

## 一、五个核心类型（错不起）

| 类型 | 文件 | 语义（改之前想清楚） |
|---|---|---|
| `Ctx` | `src/ctx.zig` | 一次请求的全部上下文。字段 `arena`/`io`/`req`/`res`/`params`/`user_data`；方法 `allocator`/`param`/`query`/`body`/`bodyJson`/`userData`/`remoteAddr`/`header`/`cookie` |
| `Request` | `src/request.zig` | `method`/`target`/`path`/`query`/`content_type`/`content_length`/`head`/`body_reader`/`body_ns`/`remote_addr`；`queryParam`/`readBodyAll`/`drainBody`/`header`/`cookieValue`/`percentDecode` |
| `Response` | `src/response.zig` | `status`/`headers`/`body`；`setStatus`/`setHeader`/`setCookie`/`clearCookie`/`text`/`html`/`json`/`jsonRaw`/`bytes`/`reset` |
| `Router` | `src/router.zig` | `route`/`get`/`post`/`put`/`patch`/`delete`/`match`；`not_found_handler`、`method_not_allowed_handler` |
| `Config` | `src/server.zig` | `host`/`port`/`max_body`/`buffer_size`/`user_data`/`workers`/`bench_timing`/`before`/`graceful_shutdown` |

`Handler = *const fn (ctx: *Ctx) anyerror!void` —— handler 的返回值只能是错误，不能返回响应对象。

## 二、生命周期约定（最容易踩的两条）

1. **`ctx.allocator()` 是请求级 arena**，请求结束整体释放。
   - 可以：把字符串塞进 `res.body` / `res.headers`，直接分配在 arena 上。
   - 不可以：把 arena 上的指针存进全局变量、DB 缓存、或下一个请求的上下文（use-after-free）。
2. **`req.path` / `req.target` / `req.query` 指向底层 head buffer**，只在本请求有效。要跨请求存活必须拷进 arena。

## 三、路由匹配规则

- 按**注册顺序**匹配，第一个匹配者胜，没有优先级排序。
- 段：`/api/bookmarks/:id` 里的 `:id` 捕获一段；`/static/*path` 里的 `*path` 吃掉剩余全部（含 `/`）。
- 末尾斜杠不敏感：`/a/` 与 `/a` 等价；`/` 视为零段。
- 路径匹配但方法不匹配 → `method_mismatch`（默认 405），不是 404。
- 参数槽位固定 16 个（`Params.items`），超出的静默丢弃——够用，且不分配。

## 四、错误模型

handler 抛错 → server 统一改写响应：

| 错误 | 状态码 | 响应体 |
|---|---|---|
| `error.BadRequest` | 400 | `{"error":"bad request"}` |
| `error.NotFound` | 404 | `{"error":"not found"}` |
| `error.Forbidden` | 403 | `{"error":"forbidden"}` |
| `error.StreamTooLong` / `error.PayloadTooLarge` | 413 | `{"error":"payload too large"}` |
| 其他 | 500 | `{"error":"internal"}`，stderr 记一条 `handler error: <名字>` |

## 五、红线（MVP 阶段禁止）

这些不是「暂时没做」，是**明确不做**，加了就算违约：

- ❌ 插件/注册表/反射式扫描
- ❌ 中间件 DSL（要就用 `fn(next) fn` 自己套）
- ❌ ORM、查询构造器、多后端 DB 抽象
- ❌ 模板引擎（前端是 JS SPA）
- ❌ 配置系统（一个 `Config` + 环境变量足够）
- ❌ 为了某一个业务需求改核心类型的形状

## 六、通用性闸门

`examples/ping.zig`、`examples/echo.zig`、`examples/files.zig`（`bench.zig` 只服务自证）是**验收标准，不是演示**：

- 它们只允许使用 `src/zhttp.zig` 导出的公开接口。
- 框架任何提交都必须让这三个编译通过、能跑。
- 新增特性要求「第二个消费者」：同一个需求出现第三次，才允许进框架。

## 七、multipart（v0.2 新增，Z-03）

zhttp.multipart：

| 接口 | 语义 |
|---|---|
| Part{name, filename: ?[]const u8, content_type: ?[]const u8, data} | 一个表单段。data 是 body 的切片，不复制 |
| boundaryOf(content_type) ?[]const u8 | 从 multipart/form-data; boundary=... 摘 boundary，支持带引号 |
| parse(alloc, content_type, body) ![]Part | 整块解析。非 multipart / 结构坏 → error{BadBoundary, Malformed} |
| find(parts, name) ?*const Part | 按字段名取第一个 |
| read(ctx, max_bytes) ![]Part | 读 body + 解析；缺 Content-Type 或结构坏 → 直接 400 应答 |

约束（不许偷偷放宽）：
1. 只做 multipart/form-data，不做嵌套 multipart；
2. 不做流式，body 必须一次性在内存（上限调用方定）；
3. 不做 filename 路径清洗，落盘前调用方自己 basename；
4. 二进制安全：只有精确的 \r\n--<boundary> 才当边界。

## 八、请求字段生命周期（v0.2 补充）

`Request.target` / `path` / `query` / `content_type` 在 `Request.init` 时已拷进请求 arena，读完 body 之后依然有效；底层 `head` 缓冲会被 body 读取覆盖，任何模块都不得再直接引用 `head.head.*`。`content_type` 只在读到之后立刻拷一份，因此 `multipart` 这类「先读 body 再取 Content-Type」的场景是安全的。

## 九、并发（v0.3 新增，Z-02）

`Config.workers: usize = 1`（上限 8，超出按 8）：

- `workers == 1`：完全等于 v0.2 的单线程串行 accept。
- `workers > 1`：N-1 个工作线程 + 主线程各自跑同一个 `acceptLoop`，共享同一个 listen socket，由内核分配新连接；每个连接仍独占一个请求 arena，连接关闭即整体释放。
- **线程安全责任在应用侧**：框架不串行化 handler。LikeBox 的 `Store` 改成**每线程一条 sqlite 连接**（`threadlocal` 按「路径 + 打开标志」缓存，首次用到时开、同线程复用），不再多线程共用同一个 `sqlite3*`——共用句柄会让 `BEGIN IMMEDIATE` / `COMMIT` 跨线程互串，事务边界一乱就是脏数据。
- LikeBox 实际配置 `workers = 4`；4 线程实测读/写/导入预览/批量/标签详情/文件夹/上传全部对拍全绿（产品仓 `scripts/accept.ps1` 7/7；2026-12-24 产品已拆到独立仓 `luckyme258/likebox`，本仓只保留框架 3/3 自证）。
- 不做请求队列，不做池化；**keep-alive 有，但不是池**：空闲连接靠「占一个 worker 名额」活着（见十七），所以连接数上限跟 workers 绑死。

实测（ReleaseFast，8 客户端并发 `/load`）：workers=4 → 服务端 P95 7.5 ms；workers=8 → P50 202 µs / P95 4.6 ms。单请求：`/ping` P50 99 µs、100 KB JSON P95 346 µs、105 KB 静态 P95 755 µs。

## 十、自证钩子（v0.4 更新：三段）

`Config.bench_timing: bool = false`：打开后每条请求向 stderr 打一行

```
bench <path> <total_us> <body_us>
```

- `total_us`：从收到请求头到「handler 返回、计时取完」的耗时，**不含**排空未读 body、不含写回响应；
- `body_us`：handler 读请求体的累计耗时（`Ctx.body()` 用 `std.Io.Clock` 前后夹住，记账到 `Request.body_ns: i128`，默认 0）；
- 验收口径固定：**服务端净算力 = total_us − body_us**；`body_us` 单列成「等客户端推字节」的信息项，不设阈值。
- **keep-alive 下口径要说清**：计时起点是 `serveOne`（已经开始读这一条请求的请求头之后），所以同一连接第 N 次请求的 `total_us` **不含**「空等上一条请求结束后客户端发下一条」的那段空闲——那段是等客户端，不是算力。因此 2026-12-25 之后的框架归档 P50（66 µs 级 → 更低）与旧档不是同一口径，比较时只看同一批归档内部。

框架**不读环境变量**，开关由调用方给（`examples/bench.zig` 写死 true）。这条只服务验收，不影响任何行为分支。

## 十一、请求体收尾（v0.4 新增，治 Windows 10054）

1. `Request.body_reader` 只在 `Request.init` 之后、respond 之前创建**一次**：std 的 `readerExpectNone` 会 invalidate head 字符串，响应之后该 reader 指针也失效（内部状态机换挡）。
2. 框架在 respond **之前**排空没读完的 body（`Request.drainBody`），上限 `Config.max_body`；没有 body 框架（无 Content-Length 且非 chunked）时直接跳过——std 对这情况返回的是 const 的 ending reader（内部 `@constCast`），`discard` 会写只读页当场崩。
3. 固定顺序：`handler` → 取计时 → `drainBody` → `respond`。排空属于等客户端，不计入净算力。
4. 回归证据：POST 只带 `{}`、handler 不看 body 时，不排空就 close 会发 RST（客户端 `WinError 10054`，间歇出现、之后 accept 循环一起挂）。修复后 `fcmp` 连跑 10 次（workers=1 五次、workers=4 五次）全 18/18。

## 十二、局域网访问（v0.5 新增，Z-14）

为「局域网里用手机访问书签」补齐框架能力，全部在公开 API 上，应用不需要碰内部实现：

- `Config.before: ?*const fn (*Ctx) anyerror!bool = null` —— 路由前钩子。返回 `true` 表示这次请求已被钩子吃完（连接结束），返回 `false` 才继续走 `router.match`。所有分支（含 404）都在钩子之后，所以「未登录一律先被拦」是全局成立的。
- `Request.remote_addr` / `Ctx.remoteAddr()` —— 对端地址字符串（`a.b.c.d` 或 `::1`/十六进制 v6）。**Windows 上不要用 `getpeername`**：Zig 0.16+ 的 Io 后端走 `\Device\Afd`，accept 出来的句柄不是 winsock SOCKET，`getpeername` 会返回 10038（WSAENOTSOCK）。对端地址直接取 accept 回填的 `socket.address`。
- `Ctx.header(name)` / `Request.header(name)` —— 大小写不敏感取请求头。
- `Ctx.cookie(name)` / `Request.cookieValue(name)` —— 解 `cookie` 头（`;` 分块、去空白、不做 percent-decode，与 Flask `request.cookies` 口径一致）。
- `Response.setCookie(name, value)` / `clearCookie(name)` —— 写 `Set-Cookie: <name>=<value>; Path=/; HttpOnly; SameSite=Lax` / `Max-Age=0`。

表现层口径（LikeBox 用它对拍 Flask 全绿 28/28）：

- 403 HTML / 401 JSON 的状态行、`Content-Type`、`cache-control: no-store, max-age=0` 与 Flask 逐字段一致。
- 302 用 Werkzeug `redirect()` 同款页面：`Location` 头部**原样**（不 percent-encode），body 是标准 `<!doctype html><html lang=en><title>Redirecting...</title>...`。
- 只由 winsock 提供的能力（本机 IPv4 枚举：`socket/connect/getsockname/gethostname/getaddrinfo`）在调用前必须自己 `WSAStartup(0x0202, ...)`——框架的网络后端不替 winsock 做初始化，漏了就是 10093（WSAENOTINITIALISED）。

对拍：`tools/lanref.py` 产 Flask 真值（`test_client(environ_base={"REMOTE_ADDR": "10.9.9.9"})` 冒充局域网客户端）、`tools/lancmp.py` 用同一个用例表打 Zig 版（远端地址由 `likebox/fixtures/fake_remote.txt` 注入），**28 条状态/HTML/JSON/Location 全等**；`/api/network` 的 `addresses` 与登录页 HTML 亦在内。

服务端监听从 `127.0.0.1` 改为 `0.0.0.0`——否则局域网设备根本连不上，这是功能前提而不是安全开关；是否对外服务由应用层 `lan_enabled` + 密码守卫决定。

## 十三、备份（LikeBox 侧，不新增框架 API）

- 在线备份用 `sqlite3_backup_init/step/finish`，源是**进程内已开的连接**（`Store.raw()` 返回本线程原始 `sqlite3*`），目标开到 `<target>.tmp`，校验通过才 `rename` 落地；失败路径一律删临时文件。
- 校验口径与 Flask `verify_backup` 同：`PRAGMA integrity_check`、必需表 `libraries/bookmarks/folders/settings`、收藏与文件夹数量对账、`libraries > 0`；坏库回 sqlite 自己的错误文本（Flask 就是 `str(exc)`）。
- 保留策略：按 mtime 倒序留 3 份；命名 `bookmarks-YYYYMMDD-HHMMSS.db`（本地时间），同秒冲突追加 4 位随机 hex。
- 定时：启动即备一份，之后每 `hours=2` 用 `std.Thread.spawn` + `Io.sleep` 再备；状态接口 `{"backups":[...],"healthy":..,"hours":2.0,"keep":3,"latest":..}` 的键按字母序与 Flask 一致。

## 十四、已知限制（v0.5 更新）

- **keep-alive 是名额制、且默认关**（Z-13，见十七）：`Config.keep_alive` 默认 `false`（一连接一请求、`connection: close`）；打开后受 `workers` 名额限制，不是「无限复用」，被留在连接上的线程会一直挂在读上等下一个请求（Windows 没有可用的定时 socket 读）。
- **并发是静态线程，不是异步**：`Config.workers`（上限 8），连接与线程 N:M，不做请求队列、不做背压。线程安全责任在应用侧（见第九节）。
- **响应默认全量在内存，但可以流式**（Z-07，见十八）：`res.bytes/json/html/text` 都是攒齐再发；超大响应（导出、附件）用 `res.stream()` 边算边写，峰值内存降到 16 KB 发送缓冲。
- **静态文件能力最小**：不给 `Range`、不给 gzip、不做 `If-Modified-Since`（后续 ETag 未排期）。
- **没有访问日志**：只有错误日志，以及 `bench_timing` 打开时每请求一行自证。
- **框架不读环境变量**：所有开关由调用方在 `Config` 里给，避免「同一个二进制在不同机器行为不同」。

## 十五、路线图（v0.5）

| 版本 | 目标 | 状态 |
|---|---|---|
| v0.1 | 路由 / JSON / 静态 / 错误映射 / 请求级 arena | ✅ |
| v0.2 | multipart（Z-03）、cookie 读取（Z-04）、请求字段生命周期 | ✅ |
| v0.3 | 并发 `Config.workers`（Z-02）、请求体收尾（治 Windows 10054） | ✅ |
| v0.4 | 自证钩子 `Config.bench_timing`（Z-10 的落地形态，改成 Config 开关而非环境变量） | ✅ |
| v0.5.x | 优雅退出 `Config.graceful_shutdown` + `requestShutdown()` / `shutdownRequested()`（Z-05，见十六） | ✅ |
| v0.5 | 路由前钩子 `before`、`remote_addr`、`header()`/`cookie()`、`setCookie`/`clearCookie`（Z-14） | ✅ |
| v0.5.x | keep-alive 名额制 `Config.keep_alive` + 两档上限（Z-13，见十七） | ✅ |
| v0.5.x | 流式响应 `Response.stream()` / `streamSized()`（Z-07，见十八） | ✅ |
| 下一版候选 | 运行时静态根（Z-12）、测试客户端（Z-09）、表单 `ctx.form()`（Z-04 剩余）、`no-store`/`attachment` 头帮手（Z-06 剩余） | 未排期，按工单顺序取（Z-13/Z-07 已完成，不再是候选） |

## 十六、优雅退出（v0.5.x，Z-05）

- `Config.graceful_shutdown: bool = false`：为 `true` 时装 Windows 控制台处理函数（Ctrl-C / Ctrl-Break / 关窗 / 注销 / 关机统一处理），设置退出位后 200 ms 内停 accept、`run` **正常返回**（不是杀进程），调用方在 `run` 之后做自己的收尾（停后台线程、关库）。
- `zhttp.requestShutdown()`：任何线程都能调，行为同上；应用可以做一个 `/shutdown` 路由，测试脚本也用它。
- `zhttp.shutdownRequested()`：查询是否已请求退出（handler 里想提前收手时可读）。
- 唤醒方式：看门线程往自己端口「自连」workers 次，把每个阻塞在 `accept` 的 worker 逐个叫醒；那些连接不接客、直接关。**框架不会跨线程关 listener**（会撞 AFD 的 unreachable）。
- 日志契约：先 `zhttp shutdown: waking N accept worker(s)`（在 poke 之前，保证一定落盘），poke 完再 `zhttp shutdown: woke 实际/期望`；后连的那几下可能因为 worker 已全退而连不上，这时 `woke` 的分子会小于分母，属正常，不是故障。
- 边界：在途请求**不会被打断**（worker 处理完当前请求才退出，`run` 的 join 会等）；不做超时强断；keep-alive 的空闲连接**也打不断**（Windows 上 `AFD.PARTIAL_DISCONNECT` 对已挂起的读实测无效），只能靠名额制保证不会把 worker 全占满（见十七）。

## 十七、keep-alive（v0.5.x，Z-13，形态与最初设想不同）

**先说结论：Windows 上不存在「定时 socket 读」，所以第一版设计（空闲 50 ms 就关连接）是死路，落地形态改成「名额制」。**

- 硬约束（读 std 源码 + 真机双证）：
  - `std.Io.operateTimeout` 对 `net_read`/`net_send` 在 Windows 后端一律返回 `error.ConcurrencyUnavailable`（`<zig>/lib/std/Io/Threaded.zig:3335-3343`、`3328-3333`，注释就是 `TODO integrate with overlapped I/O`）。
  - `netShutdownWindows` 用 `IOCTL.AFD.PARTIAL_DISCONNECT`（`Timeout = -1`，`Threaded.zig:13719-13737`）**打不断已挂起的读**：实测「退出时逐个 shutdown 空闲连接」版本闲置连接仍全留在 read 上。
  - 第一版按 50 ms 分片轮询的实测现象：同一连接第二条请求立刻 `connection closed with: ReadFailed`（不是 50 ms 后才失败）。

**公开配置（三个字段，没有 `keep_alive_idle_ms`——定时语义不存在）**

| 字段 | 默认 | 含义 |
|---|---|---|
| `Config.keep_alive: bool` | `false` | 框架默认关（保持「一连接一请求」的旧行为）；产品与 bench 自己开 |
| `Config.keep_alive_max_requests: u32` | `64` | 同一连接最多服务几次，到点回 `connection: close` |
| `Config.keep_alive_max_idle_conns: u32` | `0` | 0 = 自动：`workers<=2 ? workers-1 : workers-2`（8 → 6，对上浏览器一站 6 条连接）；显式值取 `min(值, workers)` |

**名额语义**：一条连接服务完一个请求、准备留在连接上等下一个请求时，占一个空闲名额（`g_idle`）；名额满了就关掉这条（响应头带 `connection: close`），让客户端自己重开。占名额的线程会一直挂在读上——这就是 Windows 的硬约束：不占线程就等不到下一个请求。`workers == 1` 一律不给 keep-alive（没有别的线程接新连接，留一条就饿死）。

**`connection: close` 必须在 respond 之前算**：`keep_more` 要在写响应时就定下来，否则头里没有 close、客户端还会往已关的 socket 发请求，撞 10054。判定：`idle_cap != 0 and 请求头 keep-alive and !shutdownRequested() and 已服务数+1 < max_requests and g_idle < idle_cap`。

**收尾（`graceful_shutdown` 打开时）**：留在空闲连接上的线程打不断，`run` 先等 `busy/idle` 归零最多 600 ms，等不到就只打一行 `warning: shutdown: N idle keep-alive connection(s) left to process exit (busy=M)` 不 join，线程交进程退出回收。配套：`buffer_size <= 16 KB` 时连接缓冲放栈上（`[2*16384]u8`），这样被留下的线程不漏堆、也不给 DebugAllocator 刷泄漏噪声（改之前 6 条连接漏 2×16 KB×6 + 一大串 stack trace）。

**线程结构（踩坑修正）**：`workers > 1` 时 spawn **workers 个** `acceptLoop`（全部 `allow_keep_alive = true`），主线程退化成收尾协调者。原版本让主线程也跑 acceptLoop，结果主线程自己卡在一条空等连接上 → 收尾代码没机会执行 → 带 6 条空闲连接 CTRL_C 后 15 s 不退。

**验收（2026-12-25 真机，脚本 `_ka_test.py` / `_ka_shut.py`，裸 socket）**

| 场景 | 结果 |
|---|---|
| 同连接连发 3 次 → 空闲 200 ms → 第 4 次 | 200，头里无 `connection: close` |
| 同连接 60 次 | P50 **0.211 ms** / P95 0.225 / max 0.231 |
| 每次新建连接 200 次（对照） | P50 **0.893 ms** / P95 0.967（keep-alive 快 **4.2 倍**） |
| 第 64 次请求 | 开始带 `connection: close` |
| 6 条常开占位（sleep 150 ms）后第 7 条 | 正确回 `connection: close`，同时新连接首响 **0.857 ms**（不饥饿） |
| 6 条空闲连接 + 真 CTRL_C | **exit 0 / 961.9 ms**，日志 `warning: shutdown: 6 idle keep-alive connection(s) left to process exit (busy=0)`，无泄漏报告 |
| 无空闲连接 + 真 CTRL_C | exit 0 / 308–359 ms |

产品侧接法（`luckyme258/likebox\src\main.zig`）：`workers = 8`（自动名额 6，覆盖浏览器一站 6 条连接，剩 2 个 worker 随时接新连接）+ `keep_alive = true` + `keep_alive_max_requests = 64`；实测产品 7 步总闸 7/7 PASS、空闲 RSS 5.6 MB、`/api/bookmarks` P95 6.10 ms（keep-alive 关时 7.30 ms）。

**没做的事（别当成漏掉）**：不做 pipelining（一条连接上并发多个请求）、不做 HTTP/2、不做空闲超时（做不到）、不做 `Expect: 100-continue`。

## 十八、流式响应（v0.5.x，Z-07）

**契约**

- `Response.stream(content_type, stream_ctx: ?*anyopaque, f: StreamFn)` —— 长度未知，走 `transfer-encoding: chunked`。
- `Response.streamSized(content_type, length: u64, stream_ctx, f)` —— 长度已知，走 `content-length`，客户端能显示进度、也省掉 chunk 帧开销。
- `pub const StreamFn = *const fn (out: *std.Io.Writer, stream_ctx: ?*anyopaque) anyerror!void`：往里写多少都行，框架负责分帧与 flush；**不要自己判 HEAD**，std 会给 HEAD 请求一个丢弃用的 writer。
- 两条 API 都把 `content-type` 写进响应头；其余头（`content-disposition` 之类）照常 `setHeader`。

**执行顺序（重要）**

1. handler 里调 `res.stream(...)` 只是**登记**，还没发一个字节；此时改状态码/头仍然有效。
2. `serveOne` 在 handler 返回后先取计时、再 `drainBody`（同前面的 10054 纪律），然后才 `respondStreaming` 把头发出去。
3. 头发出去之后状态码锁死：回调里抛错只能 `end()` 尽力补一个 chunked 终止符再断连接，日志打 `stream aborted after headers sent: <err>`（不会再假装 500）。

**keep-alive**：流式响应结束后连接**仍可复用**（std 的 `BodyWriter.end()` 写终止符并 flush，`keep_alive` 由框架按名额制那套传），实测同一条连接在 2 MB 流式之后紧接着发下一条请求回 200。

**计时口径**：`bench_timing` 的 `total_us` 只覆盖 handler 准备阶段（流式的发送发生在计时取完之后），所以 `/stream` 这类通道的 `total_us` 是 80–90 µs 级——它衡量的是「准备一条流」的成本，不是「发完 2 MB」的成本。发完的耗时看客户端。

**验收（2026-12-25 真机，裸 socket，`bench/stream_probe.py`）**

| 场景 | 结果 |
|---|---|
| `GET /stream`（2 MB） | `transfer-encoding: chunked`，按 chunked 解帧后恰好 **2 097 152 B**，内容一致 |
| 流式后同连接再发 `GET /ping` | **200**，body 完整（连接可复用） |
| `GET /streamsized` | `content-length: 2097152`，body 恰好 2 MB |
| 头到达 vs 整份收完 | **0.48 ms vs 47.1 ms（99×）**——确实是边算边发，不是攒完再发 |
| 预热 1 次后连跑 60 次 2 MB 流式 | RSS **6.22 → 6.26 MB**（无趋势增长；攒内存版等于每次多 2 MB） |
| 真 CTRL_C 退出 | **393 ms**，exit 0，stderr 零泄漏，`waking 8 accept worker(s)` |

**产品接入（`luckyme258/likebox`）**：`/api/export`（Netscape HTML，本机 365 条 = **325 371 B**）改成 `res.stream` + `writeHtmlStream`：响应头 `transfer-encoding: chunked`、`content-disposition: attachment`，导出对拍 `ecmp` **16/16 逐字节通过**，产品 7 步总闸 **7/7 PASS**（`accept-20261225-1611.json`）。

**明确不做**：不做 Range/断点续传、不做 gzip 边压边发、不做 SSE 专用封装（要 SSE 就自己往 `out` 里写 `data:` 行 + flush）。

## 十九、urlencoded 表单（v0.5.x，Z-04）

**契约**

- `ctx.form(name) !?[]const u8`：只认 `content-type: application/x-www-form-urlencoded`（大小写不敏感、忽略 `; charset=...` 之后的部分）；别的类型（含 `multipart/form-data`）返回 `null`——multipart 走 `zhttp.multipart`，两条路不合并。
- 语义与 Werkzeug 的 `request.form` 对齐：重复键取**首个**、`+` 当空格、`%` 非法转义按字面保留（不是报错）。
- 懒解析、只解析一次：结果挂在 `Ctx.form_map`，字符串都在请求 arena 上。
- `ctx.body()` 现在带缓存（`Ctx.body_cache`）：body reader 只能读一次，`body()` 与 `form()` 共用同一份。再调 `body()` 返回同一个切片，不会「第二次读到空」。

**验收（2026-12-25 真机，`bench/form_probe.py` + 单元测试）**

| 场景 | 结果 |
|---|---|
| `u=浏览山&p=a+b%2Bc` | `{"u":"浏览山","p":"a b+c"}`（中文 URL 编码、`+`→空格、`%2B`→`+`） |
| `dup=first&dup=second` | `{"dup":"first"}`（取首个） |
| `content-type: application/json` | 三个字段全空 → `form()` 返回 `null` |
| `isUrlEncoded` 单测 | 5 例（含 `Application/X-WWW-Form-Urlencoded; charset=UTF-8`、`...-plus` 反例） |

## 二十、响应头帮手（v0.5.x，Z-06）

| API | 写出的头（逐字节） |
|---|---|
| `res.noStore()` | `cache-control: no-store, max-age=0` |
| `res.attachment(ascii_name)` | `content-disposition: attachment; filename=<ascii_name>` |
| `res.setCookie(name, value)` / `clearCookie` | `set-cookie: name=value; Path=/; HttpOnly; SameSite=Lax`（v0.5 已有） |

- 名字必须是 ASCII；中文文件名不在这里猜，调用方自己按 RFC 5987 编好再传。
- 单测 `noStore / attachment 写出的头（逐字节）` 逐字段断言两条头。
- 产品侧已把手写头替换成这两个帮手（`luckyme258/likebox\src\lan.zig` 三处、`export.zig` 一处），导出对拍 `ecmp` 仍 16/16 逐字节一致、产品总闸 7/7 PASS。

## 二十一、运行时静态根（v0.5.x，Z-12）

**契约**

- `Router.staticMount(prefix, root) !void`：`prefix` 下的 **GET/HEAD** 从 `root` 读文件，`root` 是运行时字符串（相对 CWD 或绝对路径），不再是 `comptime`。
- 匹配优先级：**注册过的路由先匹配**，静态挂载只接路由没吃掉的。`match()` 的返回值多了一档 `.static_file: []const u8`（值即 root），`params` 里已经填好 `path`（前缀之后的部分），server 直接交给 `static.serveFile`。
- 前缀边界：`/fa` 只吃 `/fa` 与 `/fa/...`，不会吃掉 `/fake`。
- `Router.staticMountOwned(prefix, root)`：不拷字符串，调用方保证内存活得比 Router 久（编译期常量就用它）。
- `zhttp.static.serve(comptime root)` 保留不动（旧的 comptime 用法不必改）。

**验收（2026-12-25 真机，`bench/static_probe.py`，bench 注册 `/fa`→`src`、`/fb`→`examples`）**

| 场景 | 结果 |
|---|---|
| `/fa/router.zig` | 200，9014 B，内容来自 `src/` |
| `/fb/bench.zig` | 200，5961 B，内容来自 `examples/`（与 /fa 不同源，同进程两目录成立） |
| `/fa/../secret.txt` | 403（穿越拦截） |
| `/fake/router.zig` | 404（前缀不吃同类词） |
| `/fa/nope.zig` | 404 |

## 二十二、测试客户端（v0.5.x，Z-09）

**契约**

- `zhttp.testing.Client.init(io, &router)`，方法 `get(path)` / `post(path, body, content_type)` / `call(method, target, body, content_type)`。
- **不建 socket、不 sleep、不占端口**：直接构造 `Ctx` 调 handler；`Request.headers_override` / `body_override` 是给它的两条专用旁路（真请求路径不受影响）。
- `Result{status, headers, body}`，`Result.header(name)` 大小写不敏感取头。**Result 只活到下一次 `call` 之前**（内存来自 Client 里复用的 arena，`call` 开头 reset）。
- 流式响应在测试客户端里直接 `error.StreamingNotSupportedInTestClient`：流式的验收靠真端口探针（`bench/stream_probe.py`），不假造。
- handler 抛错会让 `call` 原样抛出（错误→状态码的映射是 `server.fail` 的事，测试客户端不接管）。

**验收**：`src/testclient.zig` 两个单元测试、共 7 条断言 → 状态 + body + content-type + 表单 + `:id` 取值 + 404 + handler 抛错，以及运行时静态挂载的两个目录与穿越 403；`zig build test` 全绿，全程零端口。

## 二十三、错误页统一（v0.6.x，Z-15）

**契约**

- 四类错误各一套固定形态：`404 not found`、`405 method not allowed`、`413 payload too large`、`500 internal`（另含 `400 bad request`、`403 forbidden`）。
- **形状由 `Accept` 决定，默认 JSON**：只有 `Accept` 里含 `text/html` 才出 HTML 页；脚本/curl/requests 的 `Accept: */*` 仍拿到与 v0.6 完全一致的 JSON 字节。
- JSON 体逐字节固定：`{"error":"<code>"}`，`content-type: application/json; charset=utf-8`。
- HTML 体固定模板、不带错误名（500 不泄漏内部信息，错误名只进服务端日志）：

```
<!doctype html>
<meta charset="utf-8">
<title>{状态码} {标题}</title>
<h1>{状态码} {标题}</h1>
```

- 公开 API：`zhttp.errors.render(ctx, zhttp.errors.not_found|method_not_allowed|payload_too_large|internal|bad_request|forbidden)`，应用可复用同一套形态；装 `Config.html_errors = false` 时永远 JSON。
- **`content-length` 超过 `Config.max_body` 的请求在读 body 之前就直接 413**（不再把 9 MB 拖进内存）；这一条响应不带 keep-alive（body 没读，复用会串线）。

**实现要点（踩过的坑）**

`Accept` 必须在**建 body reader 之前**读：`Request.header()` 只能在本请求处于 `received_head` 状态时用，`head.readerExpectNone()` 之后 `iterateHeaders()` 会 assert 失败（实测直接 panic）。所以 server 在建 ctx 前就把判定结果存进 `Ctx.client_wants_html`，渲染阶段只读这个布尔，不再碰请求头。

**验收（2026-12-25 真机，`bench/error_probe.py`）**

| 场景 | JSON（默认） | HTML（`Accept: text/html`） |
|---|---|---|
| `GET /does-not-exist` | 404 + `{"error":"not found"}` | 404 + `<title>404 Not Found</title>` |
| `POST /ping` | 405 + `{"error":"method not allowed"}` | 405 + 同模板 |
| `GET /boom`（handler 抛错） | 500 + `{"error":"internal"}` | 500 + 同模板，**不含 "Boom"** |
| `POST /upload` 声明 9 MB（`max_body` 8 MB） | 413 + `{"error":"payload too large"}`，body 一个字节都没读 | 413 + 同模板 |

共 **20 条判据全绿**（状态、content-type、体逐字节各一条，四类各两套）；`zig build test` 全绿；框架总闸 3/3 PASS（`accept-20261225-1711.json`：ping P50 35 µs、JSON P95 149 µs、静态 P95 504 µs、上传 P95 376 µs、8 并发 P95 44 µs）；产品 7 步总闸 7/7 PASS（`accept-20261225-1718.json`：冷启 216.1 ms / 进程内 38.0 ms、空闲 RSS 5.65 MB、首屏 P95 0.9597、`/api/bookmarks` P95 5.7867）。

**明确不做**：不做错误页模板换肤（要样式就自己注册 `not_found_handler`）、不做 `Accept: application/json` 的优先级协商（只看有没有 `text/html`）、不把错误名写进 HTML 体。

## 二十四、应用上下文（v0.7.x，Z-11）

- **唯一入口**：`Config{...}.withApp(&g_app)`。它用 `std.meta.Child(@TypeOf(ptr))` 推类型，写 `c.app = @ptrCast(ptr)`、`c.app_type = @typeName(T)`。
- **取回**：handler 里 `const s = ctx.app(Store);`。`ctx.app` 先比 `@typeName(T)` 与存下的 `app_type`，不一致就打印两端类型名并 panic；没设置 `withApp` 也 panic。**故意 panic 而不是返回错误**——这是接线错误，不是运行时业务错误，越早炸越好。
- **`ctx.userData` 已删除**（Z-11），没有别名、没有过渡期。`Config.user_data` 字段同样删掉，残留会编译不过。
- **别名规则**：`ctx.app(T)` 返回的指针与 `withApp` 传进去的是同一个指针，不拷贝、不包装；应用自己负责线程安全（LikeBox 的 `Store` 每线程一条 sqlite 连接就是靠 threadlocal 做的）。
- **和 `before` 的关系**：`before` 钩子拿到的 `Ctx` 也带 `app`，可以先用它做鉴权/限流，再进 handler。
- **测试客户端**：`zhttp.testing.Client.initWithApp(io, &router, &app)` 直接构造带上下文的客户端；也可以 `Client.init` 后自己填 `app`/`app_type`。

## 二十五、JSON 尾换行（v0.9.x，Z-17）

- `res.json(v)` 与 `res.jsonRaw(s)` 的响应体**都以 `\n` 结尾**。原因不是好看：Flask 的 `jsonify` 就是 `json.dumps(...) + "\n"`，LikeBox 的 Python 版 139 处 JSON 出口全是 `jsonify`，不补这一字节就永远差 1。
- 效果（实测）：`/api/bookmarks` **109 988 → 109 989 B**，与 Flask 逐字节相同；`/api/counts` 189 → 190 B；其余 JSON 接口同样对齐。
- 语义上 JSON 允许尾随空白，前端 `res.json()`/`JSON.parse` 不受影响，不需要按 `length` 精确读的地方一律无感。
- 别在调用方再手工追加 `\n`，会变成两个。`jsonRaw` 传进来的字符串要**不带**尾换行。

## 二十六、协议基线：Date / 405 Allow / HEAD（v0.10.x，Z-19）

- **Date**：每个响应都带 `date: <RFC 1123 GMT>`，取 `std.Io.Clock.real`；`httpdate.zig` 是唯一格式化器，
  `last-modified` 与 `date` 同口径。
- **405 Allow**：405 响应必带 `allow`。取值由 `Router.allowedMethods(path)` 从**已注册路由**算出，
  顺序固定 `GET, HEAD, POST, PUT, PATCH, DELETE`；GET 在册时自动补 HEAD。自定义 `method_not_allowed_handler`
  也能读到这个头（先设头再进 handler）。
- **HEAD 降级**：HEAD 不需要单独注册，server 用 GET 去匹配。响应只发头：
  定长 body 交给 std `respond()`（它自己会跳过 body，`content-length` 报原长度）；
  流式且长度已知时用 eliding writer 核销长度（不生成垃圾字节）；流式且长度未知时 `content-length: 0`
  （HEAD 绝不能带 chunked 终止块，否则客户端把它当 body）。
- **请求头快照（同批修正）**：std 的 `readerExpectNone` 会 `invalidateStrings()`，之后 `iterateHeaders`
  会 assert panic。因此 `Request.init` 就把全部头拷进请求 arena（名字存小写），`req.header()` 只读快照，
  建好 body reader、甚至读完 body 之后都能继续读头。

## 二十七、静态条件 GET 与 Range（v0.10.x，Z-20 / Z-21）

- 每个静态响应带 `etag`（强，`"<size-hex>-<mtime秒-hex>"`）、`last-modified`、`cache-control: public, max-age=60`、
  `accept-ranges: bytes`。
- **条件 GET**：`If-None-Match` 优先（RFC 9110：有它时忽略 `If-Modified-Since`）；支持 `*`、逗号多值、`W/` 弱前缀。
  `If-Modified-Since` 与我们发出的 `Last-Modified` **逐字节相等**即命中（不做日期解析）。命中回 304，无 body。
- **Range**：只支持单段 `bytes=a-b` / `bytes=a-` / `bytes=-n`。
  - 命中 → 206 + `content-range: bytes a-b/size`，body 为对应切片。
  - 越界 / 坏格式 → 416 + `content-range: bytes */size`，body 走统一错误页。
  - 多段（含逗号）按 RFC 允许的方式**忽略** Range，回 200 整份（不实现 `multipart/byteranges`）。
  - 空文件任何 Range 都不可满足。
- 红线（仍未做）：gzip/deflate 压缩、目录索引、多段 Range、`If-Range`。
