> 本文是开发过程存档（中文，保留当时的判断与踩坑原话），不是对外承诺；
> 对外能力边界以 `docs/LIMITS.md` 为准。

zhttp 工单 v0.5 —— 从「LikeBox 内部件」到「可复用骨架」

> 标题里的版本号跟 `CONTRACT.md` 走（当前 v0.5；v0.5.x 是同一线上的增量项，不单开版本）。

> 配套文件：`DOCS.md`（文档地图）、`CONTRACT.md`（接口真源）、`luckyme258/likebox\docs\BASELINE.md`（产品级真值与阈值）；产品级验收口径另见原版仓 `luckyme258/likebox-python\docs\ZIG-ACCEPTANCE.md`（只引用不复制）。
> 版本锁定：**Zig 0.17.1**。不引第三方依赖，不做模板引擎/ORM/DB（红线不变）。
> 规则：**改公开签名前先改 `CONTRACT.md` 版本号**，否则工单不算完成。

---

## 状态总览（2026-12-25）

> 只列事实：✅ 已落地并有对拍/归档证据；◐ 部分落地或落地形态与当初设计不同；❌ 未开始。
> 证据路径都在本仓，能直接跑。

| 编号 | 内容 | 状态 | 落地形态 / 证据 |
|---|---|---|---|
| Z-00 | 尺子先行 | ✅ | `examples/bench.zig` + `bench/*.py` + `scripts/accept.ps1`（框架 3/3；产品仓同名脚本 7/7，归档均在各自仓 `bench/results/`） |
| Z-01 | 对端地址 + loopback | ✅ | 改成 `Request.remote_addr` 字符串（不拆 `peerIp/isLoopback`，由应用判 `127.*`）；`lancmp` 28/28 |
| Z-02 | 并发模型 | ✅ | `Config.workers`（上限 8，N-1 worker + 主线程各接）；8 客户端并发 `/load` P95 **359 µs**（`bench/results/server-20261225-0107.json`） |
| Z-03 | multipart | ✅ | `src/multipart.zig`；684 KB 上传 P95 **497 µs**（同上归档）；导入链路对拍全绿 |
| Z-04 | 表单 + cookie | ✅ | `ctx.form(name)`（只认 urlencoded、重复键取首个、懒解析）+ `ctx.body()` 带缓存；真机 `bench/form_probe.py` 4/4 全绿（中文解码、`+`→空格、重复键、JSON 类型返回 null） |
| Z-05 | 优雅退出 | ✅ | `Config.graceful_shutdown` + `zhttp.requestShutdown()`：Ctrl-C / 关窗 / 注销都走同一条闸，停 accept 让 `run` 返回（`bench /__shutdown` 实测 402 ms 退出、exit 0、零泄漏） |
| Z-06 | 响应头帮手 | ✅ | `noStore()` / `attachment(ascii_name)` / `setCookie` / `clearCookie`；单测逐字节断言头；产品侧手写头已替换，`ecmp` 16/16 仍逐字节一致 |
| Z-07 | 流式响应 | ✅ | `Response.stream()` / `streamSized()`，走 `respondStreaming`（chunked 或 content-length）；2 MB 流式头到达 0.48 ms vs 收完 47.1 ms，60 次后 RSS 无增长（详见十八节/P1 段） |
| Z-08 | 中间件/钩子 | ✅ | 落地成 `Config.before` 单钩子（返回 bool 短路），不是 `router.use` 链 |
| Z-09 | 测试客户端 | ✅ | `zhttp.testing.Client`（`get/post/call`）：不打端口、不 sleep；`Request.headers_override`/`body_override` 两条旁路；2 个单测 7 条断言；流式响应显式不支持（靠真端口探针） |
| Z-10 | 自证钩子 | ✅ | 落地成 `Config.bench_timing`（三字段 `total_us`/`body_us`），**不读环境变量** |
| Z-11 | 显式 App 上下文 | ✅ | `Config.withApp(&x)`（`std.meta.Child` 推类型 + `@typeName` 标记）+ `Ctx.app(T)` 带类型名比对；`ctx.userData`/`Config.user_data` 已删；`Client.initWithApp` 与单测（同一个指针、改值立刻反映）；产品 9 处 handler + `main.zig` 全迁；框架 `zig build test` 通过、框架 3/3 与产品 7/7 总闸 PASS |
| Z-12 | 运行时静态根 | ✅ | `Router.staticMount(prefix, root)` 运行时 root + `match()` 新增 `.static_file`；路由优先、前缀边界、穿越 403；真机 `bench/static_probe.py` 8/8 全绿（同进程挂 `src`/`examples` 两目录） |
| Z-13 | keep-alive（落地成名额制） | ✅ | 三字段 `keep_alive`/`keep_alive_max_requests`/`keep_alive_max_idle_conns`；同连接 60 次 P50 **0.211 ms** vs 新建连接 0.893 ms；6 条空闲连接真 CTRL_C exit 0 / 961.9 ms 零泄漏（详见 P1 的 Z-13 节） |
| Z-14 | 局域网访问 | ✅ | `Config.before` + `remote_addr` + cookie 三件套；Flask 28/28 |
| Z-15 | 错误语义统一 | ✅ | `zhttp.errors` 统一出口：404/405/413/500/400/403 各一套；默认 JSON、`Accept` 含 `text/html` 才 HTML；`content-length > max_body` 读 body 前直接 413；`bench/error_probe.py` 20 条判据全绿 |
| Z-16 | 拆仓（zhttp / likebox / likebox-python） | ✅ | 2026-12-24 六步走完：三仓就位、双仓总闸各自全绿；执行证据见「Z-16 拆仓」末节 |

产品侧进度（只记到"能对拍"这一级，细节见各脚本）：只读 API 21 条、写接口 12 条、导入、文件夹、标签页、导出、重名、页面标题、局域网、备份、双向同步 `syncref.py`/`synccmp.py`（12/12）、网络检测 `checkref.py`/`checkcmp.py`（10/10，含本地测试站 `checksrv.py`）全部对拍全绿。

---

## 0. 验收标准什么时候能定死？——分两类

| 类别 | 能不能现在定死 | 依据 |
|---|---|---|
| **框架级（能力 + 开销）** | ✅ **现在就能定死**，用 `Z-00` 的尺子自证 | 与业务无关，靠固定 host 路由和 fixture 就能测 |
| **产品级（端到端数字）** | ❌ 必须等 LikeBox 装配完 | 首屏 P95、`/api/bookmarks` P95、空闲 RSS/CPU 全依赖 SQL、序列化量、托盘、后台线程 |

产品级阈值现在写在 `luckyme258/likebox\docs\BASELINE.md`（第 1～3 节，随每次落地滚动更新）；原版仓 `luckyme258/likebox-python\docs\ZIG-ACCEPTANCE.md` 第 2 节是当初的阈值来源，只作对照。本工单只负责"框架不拖后腿"。

---

## Z-00 尺子先行（阻塞全部其他工单）

**做什么**

- `bench/` 四个固定 host：`ping`（空响应）、`json-echo`（100 KB JSON）、`static`（105 KB 静态）、`upload`（multipart 684 KB）。
- 样本不再入库：`examples/bench.zig` 的 `seedStaticSample` 启动时把 105 KB 自造样本写到 `bench/tmp/app.js`，JSON/上传正文在 `bench/server_stats.py` 里现造。脚本先做样本自检（`/static/app.js` 必须 200 且 ≥100 KB、`/json` 200 且 ≥60 KB），否则直接 return 3——不许 404 冒充性能数字（拆仓时真踩过）。
- `scripts/accept.ps1`：一条命令输出 P50/P95/P99、RSS、GPA 泄漏报告，并把结果写成 `bench/results/accept-<时间戳>.json` 与 `server-<时间戳>.json`。

**验收**

- 脚本在 v0.1 上跑出**一组基线数字并留档**（这就是"现在能抓清楚"的部分）。
- 基线阈值（框架级，本机 loopback，单客户端顺序）：

| host | P50 | P95 | P99 |
|---|---|---|---|
| ping | ≤ 200 µs | ≤ 500 µs | ≤ 1 ms |
| json-echo 100 KB | ≤ 1.5 ms | ≤ 3 ms | ≤ 5 ms |
| static 105 KB | ≤ 1 ms | ≤ 2 ms | ≤ 4 ms |
| upload 684 KB | ≤ 6 ms | ≤ 12 ms | ≤ 20 ms |

**为什么要先做**：没有尺子，后面每一条"优化"都无法证明，只能靠感觉，等于把验收权交回给印象。

---

## P0：不补就跑不通（对齐 LikeBox 的 48 个路由）

### Z-01 对端地址 + loopback 判定

- 契约：`Request.peer_addr: []const u8`（`ip:port` 原样），`Request.peerIp()` 去端口，`isLoopback()` 判 `127.` / `::1`。
- 验收：单测覆盖 IPv4、IPv6（含 `::ffff:127.0.0.1`）、带端口/不带端口；三例联调——本机放行、局域网拦、`/api/sync/merge` 带 token 放行。
- 不做的后果：LikeBox 的本机请求会被局域网密码挡住，自己都打不开页面。

### Z-02 并发模型

- 契约：`Config.workers`（默认 `min(cpu, 4)`）；accept 后交 worker，队列满返回 503 而不是阻塞 accept；`user_data` 语义明确为「共享只读或由应用自行加锁」。
- 验收：`bench` 8 客户端满载时 ping P95 ≤ 5 ms；1 万请求 RSS 增长 ≤ 1 MB；超过 workers 时连接排队不丢。
- 红线：arena 指针不得跨请求、跨线程存活（`CONTRACT.md` 二.1 已有，新增线程模型后要写进单测）。

### Z-03 multipart/form-data

- 契约：`ctx.multipartFile(name) → {filename, content_type, bytes}`，`ctx.multipartField(name)`；总 body 仍受 `max_body` 约束，超限 413。
- 验收：fixture `bookmarks-684k.html` 解析后文件名/字段/字节与源文件一致；边界用例：带引号 boundary、缺 CRLF、无 filename、part 超过单字段上限、截断 body。

### Z-04 urlencoded 表单 + cookie 读取

- 契约：`ctx.form(name)`、`ctx.cookie(name)`；重复键取首个，`%` 解码失败按字面处理（与 Werkzeug 一致）。
- 验收：`/login` 场景表——带 `next`、缺字段、中文 URL 编码、重复键、空 body。

### Z-05 优雅退出（已落地，方案与最初设想不同）

- 实际契约：`Config.graceful_shutdown = true` 时装 Windows 控制台处理函数（Ctrl-C / Ctrl-Break / 关窗 / 注销 / 关机都是一条路）；另外 `zhttp.requestShutdown()` 可被任何线程调（应用自己的 `/shutdown` 路由、测试脚本都靠它）。设置后 200 ms 内停 accept、`run` 正常返回，调用方拿回控制权做收尾。
- **不要 `Shutdown` 句柄**：LikeBox 这种"一个进程一个服务"的应用，句柄没人持有、也没人需要。开关 + 全局请求函数已经够用，还少一个跨线程共享的指针。
- **怎么把阻塞在 accept 的 worker 叫醒**：用「自连」——看门线程往自己端口连一次，accept 立刻返回、worker 看到退出位就把这条连接关掉走人；workers 个连接就唤醒 workers 个。**不能跨线程 `listener.deinit()`**：实测会撞进 Zig AFD 的 `unreachable`，`bench` 直接 panic 退出 3（详见 Z-16 追加的坑 4）。
- **关窗事件有硬时限**：系统只给约 5 s（注销/关机更短），所以控制台处理函数里最多等 3 s（`g_shutdown_done`），等不到也返回 1，别让系统硬杀。
- **唤醒日志要打在 poke 之前**：`woke N/x` 这种收尾行写在 poke 循环之后会丢——主线程可能在最后一行打完前就把进程交还系统（`bench` 实测复现：exit 0、417 ms，stderr 一条 shutdown 日志都没有）。现在先打 `waking N accept worker(s)` 再 poke，poke 完再打 `woke 实际/期望`，两行都不会静默消失。
- 验收（2026-12-25 实测）：
  - `bench` 通过 `/__shutdown`：退出 **402 ms**、exit 0、stderr 有 `waking 8 accept worker(s)`、DebugAllocator 零泄漏。
  - LikeBox 通过真 CTRL_BREAK 事件：退出 **560 ms**、exit 0、日志 `backup worker stopped` + `bye（备份线程已停、db 连接已关）`。
  - `bench` 通过**真 CTRL_C**（`CREATE_NEW_CONSOLE` + 隐藏窗起进程 → 父进程 `FreeConsole` + `AttachConsole(pid)` + `GenerateConsoleCtrlEvent(0, 0)`）：退出 **380–423 ms**、exit 0、stderr 有 `waking 8 accept worker(s)`。
  - 真 CTRL_C 的坑：`AttachConsole` 前必须先 `FreeConsole`，否则直接返回 false、事件根本没送出去（第一版就卡在这，只看到超时）；另外 `GenerateConsoleCtrlEvent(0, 0)` 只能打给自己挂的那台控制台，所以必须 attach 过。
  - LikeBox 真 CTRL_C（同一手法）：**533 ms** 退出、exit 0，stderr 依次 `waking 4 accept worker(s)` → `woke 4/4 accept worker(s)` → `backup worker stopped` → `bye（备份线程已停、db 连接已关）`；出包档（`-Dstrip`）同路径 **553 ms**、exit 0、四行日志齐。

### Z-06 响应头帮手

- 契约：`res.noStore()`、`res.attachment(ascii_name)`、`res.setCookie(name, value, .{ .http_only = true, .same_site = .lax, .path = "/", .max_age })`。
- 验收：Cookie 头逐字节含 `HttpOnly; SameSite=Lax; Path=/`；HTML 响应带 `Cache-Control: no-store`；导出带 `Content-Disposition: attachment`。

### Z-07 流式响应（> 256 KB）（已落地）

- 契约：`res.stream(content_type, writer_fn)`；小响应仍走内存（现有行为不变）。
- 验收：684 KB 导出时 RSS 峰值 ≤ 基础值 + 64 KB（对比现在"全内存攒完再发"）。

### Z-08 中间件链 / 钩子

- 契约：`router.use(fn)`（返回 `bool`，false 短路）；`app.before` / `app.after`。
- 验收：两条中间件叠加顺序正确——「局域网守卫」先查白名单（`/static/*`、`/login`、`/api/network/status`、`/api/sync/merge`+token），再统一加 `no-store`。

### Z-09 测试客户端（不打端口）

- 契约：`zhttp.test.Client` 直接构造 `Ctx` 调 router。
- 验收：任取 5 条路由断言状态 + body；CI 里不占端口、不需 sleep。

### Z-10 自证钩子（框架级）

- 契约：`ZHTTP_METRICS=1`（每请求 `us/db_us/alloc_bytes`）、`ZHTTP_STARTUP_TRACE=1`、`ZHTTP_MEM_SAMPLE=<秒>`、`ZHTTP_LEAK_CHECK=1`。
- 验收：**关掉时零开销**（对比基线 P50 偏差 ≤ 2%）；开启时字段齐全、不改变请求路径。

---

## P1：可复用性收口（LikeBox 不阻塞，但发 public 前必须做）

| 编号 | 内容 | 验收 |
|---|---|---|
| Z-11 | `user_data: ?*anyopaque` → 显式 `App` 上下文（`ctx.app(T)`） | ✅ 已落地（`withApp` + 类型名比对，见下） |
| Z-12 | 运行时静态根 | ✅ | `Router.staticMount(prefix, root)` 运行时 root + `match()` 新增 `.static_file`；路由优先、前缀边界、穿越 403；真机 `bench/static_probe.py` 8/8 全绿（同进程挂 `src`/`examples` 两目录） |
| Z-13 | keep-alive（HTTP/1.1） | 同连接 100 次请求 P50 比 v0.1 降 ≥ 30%，且响应不串线（**已落地，实际按 60 次测：降 76%**，见下） |
| Z-15 | 错误语义统一 | ✅ | `zhttp.errors` 统一出口：404/405/413/500/400/403 各一套；默认 JSON、`Accept` 含 `text/html` 才 HTML；`content-length > max_body` 读 body 前直接 413；`bench/error_probe.py` 20 条判据全绿 |

---

### Z-13 keep-alive（已落地，形态与最初设想不同）

**结论先写**：Windows 上没有「定时 socket 读」，最初设计的「空闲 50 ms 就关连接」是死路；落地改成**名额制**——用并发名额换安全，不定时。

**三条硬约束（读源码 + 真机双证，别再试第二遍）**

1. `std.Io.operateTimeout` 对 `net_read`/`net_send` 在 Windows 后端一律返回 `error.ConcurrencyUnavailable`（`D:\tools\zig\lib\std\Io\Threaded.zig:3335-3343`、`3328-3333`，注释就是 `TODO integrate with overlapped I/O`）。
2. `netShutdownWindows`（`IOCTL.AFD.PARTIAL_DISCONNECT`，`Threaded.zig:13719-13737`）**打不断已挂起的读**：实现过「退出时 shutdown 登记的空闲连接」，实测闲置连接仍留在 read 上（`idle=6` 不为零、继续报泄漏），已整段删除。
3. 第一版 50 ms 分片轮询的真机现象：同一连接第二条请求立刻 `connection closed with: ReadFailed`（不是 50 ms 后才失败）。

**落地形态**

- `Config`：`keep_alive: bool = false`（框架默认关）、`keep_alive_max_requests: u32 = 64`、`keep_alive_max_idle_conns: u32 = 0`（0=自动 `workers<=2 ? workers-1 : workers-2`，8 → 6）。原 `keep_alive_idle_ms` 已删（定时语义不存在）。
- `handleConnection(..., allow_keep_alive)`：服务完一个请求若要留下等下一个，就 `g_idle.fetchAdd(1)` 占名额；名额满即关连接（响应头带 `connection: close`），让客户端重开。
- `keep_more` 在 **respond 之前**算好（否则头里没 close，客户端还会往已关 socket 发请求撞 10054）：`idle_cap != 0 and head.keep_alive and !g_stop and served+1 < max_requests and g_idle.load() < idle_cap`。
- `releaseIdle(holds)` 只在真占过名额时减（修过一次下溢 `idle=4294967289`）。
- `workers == 1` 不给 keep-alive；`workers > 1` 时 spawn **workers 个** `acceptLoop`（全部允许留下连接），主线程只做收尾协调——原版本主线程也跑 acceptLoop，自己卡在空等连接上，收尾代码没机会执行，带 6 条空闲连接 CTRL_C 后 15 s 不退。
- 缓冲 <= 16 KB 时放栈上（`[2*16384]u8`）：被留在进程里的空等线程不漏堆、不给 DebugAllocator 刷泄漏噪声（改前 6 条连接漏 2×16 KB×6 + 一大串 stack trace）。
- 收尾：等 `g_busy/g_idle` 归零最多 600 ms，等不到就只打 `warning: shutdown: N idle keep-alive connection(s) left to process exit (busy=M)` 不 join。

**真机数字（2026-12-25，`_ka_test.py` / `_ka_shut.py`，裸 socket）**

| 场景 | 结果 |
|---|---|
| 同连接 3 次 → 空闲 200 ms → 第 4 次 | 200，无 `connection: close` |
| 同连接 60 次 | P50 **0.211 ms** / P95 0.225 / max 0.231 |
| 每次新建连接 200 次 | P50 **0.893 ms** / P95 0.967（→ keep-alive 降 **76.4%**，超过「降 30%」的验收线） |
| 第 64 次 | 开始带 `connection: close` |
| 6 条常开 + 第 7 条 | 第 7 条回 `close`，新连接首响 0.857 ms（不饥饿） |
| 6 条空闲连接 + 真 CTRL_C | exit 0 / **961.9 ms**，一行 leftover warn，无泄漏报告 |

**产品接法**：`luckyme258/likebox\src\main.zig` 用 `workers = 8` + `keep_alive = true` + `keep_alive_max_requests = 64`（自动名额 6，对上浏览器一站 6 条连接，剩 2 个 worker 接新连接）；产品 7 步总闸 7/7 PASS，`/api/bookmarks` P95 7.30 → **6.10 ms**，空闲 RSS 5.43 → **5.6 MB**。

**明确不做**：pipelining、HTTP/2、空闲超时（做不到）、`Expect: 100-continue`。
## Z-16 拆仓：zhttp / likebox / likebox-python（定名 + 步骤，已执行）

**决定（2026-12-24 与用户确认）**

- 三个仓职责单一；**本地目录名必须与远端仓库名完全一致**（用户的硬要求：否则"本地 likebox 到底是哪一本"必然搞混）。
- 主力产品（Zig 版）拿走 `likebox` 这个名字；老 Python 版改名 `likebox-python`，**仍然公有、只读、继续当语义真源**——不许叫 `old`、不许挪进新仓当 `old/`（它被误删就等于把 12 套对拍的真值拆了）。
- `zhttp` 保持原名，只留框架。

| 仓 | 远端 | 本地目录 | 可见性 | 角色 |
|---|---|---|---|---|
| zhttp | `git@github.com:luckyme258/zhttp.git` | `<repo>` | 私有 | 框架（`src/` `examples/` `bench/`） |
| likebox | `git@github.com:luckyme258/likebox.git` | `luckyme258/likebox` | 私有 | 主力产品（Zig 版） |
| likebox-python | `git@github.com:luckyme258/likebox-python.git` | `luckyme258/likebox-python` | 公有·冻结 | 只读语义真源（所有 `*ref.py` 的答案来源） |

**为什么必须按这个顺序（两个大小写不敏感的坑）**

1. **GitHub**：仓库名大小写不敏感、同账号唯一。先建 `likebox` 会直接撞上现有 `LikeBox` 建不出来；而 `likebox` 一旦建出来，`LikeBox` 改名后留下的自动重定向会**立刻失效**。所以：先改旧名 → 改完立刻 `git remote set-url`，不依赖重定向。
2. **Windows**：路径大小写不敏感，`D:\codes\LikeBox` 与 `luckyme258/likebox` 是同一个目录。必须先把自己的旧目录改名成 `likebox-python`，再建 `luckyme258/likebox`，否则新旧仓会串成一个目录。

**执行步骤（六步，每步都有验收点）**

1. **GitHub 改名**：`LikeBox` → `likebox-python`；打 tag `py-final`；README 顶部加三行「已冻结 / 不再开发 / 作用=Zig 版语义真源」。
   验收：`git ls-remote git@github.com:luckyme258/likebox-python.git` 能列出 refs。
2. **本地旧仓改名 + 换 remote**：
   ```powershell
   Rename-Item -LiteralPath 'D:\codes\LikeBox' -NewName 'likebox-python'
   Set-Location luckyme258/likebox-python
   git remote set-url origin git@github.com:luckyme258/likebox-python.git
   git fetch --prune
   ```
   验收：`git remote -v` 指向新名；`git status -sb` 与 `origin/master` 一致。
3. **改 8 处引用**（实测不是一处）：`likebox/tools/` 下有 **6 个**脚本各自写死了一份 `SRC = Path(r"D:\codes\LikeBox")`——`reference.py` `fref.py` `ifref.py` `pref.py` `tagref.py` `wref.py`；另加 `likebox/src/import.zig`、`rules.zig` 顶部「真源」注释 2 处；再算 `DOCS.md` 第 16 行的 `D:\codes\LikeBox\docs\ZIG-ACCEPTANCE.md`。全部改成 `luckyme258/likebox-python`。
   验收：全仓再搜 `codes\LikeBox`，只剩本工单这段历史说明，没有任何可执行常量。
4. **证零点漂移**（"路径改对"的唯一证据，不许跳）：
   ```powershell
   python likebox\tools\reference.py     # 重产真值
   git status -sb                        # 必须零 diff
   python likebox\tools\fcmp.py          # 任挑一套对拍，必须绿
   ```
5. **拆出产品仓**（GitHub 上先建**空**的私有 `likebox`，不要初始化 README）：
   ```powershell
   Set-Location <repo>
   git subtree split -P likebox -b likebox-only
   git clone <repo> luckyme258/likebox --branch likebox-only
   Set-Location luckyme258/likebox
   git remote set-url origin git@github.com:luckyme258/likebox.git
   git push -u origin likebox-only:master
   ```
   新仓构建改成外部框架依赖：`zig build -Dzhttp=<repo>`（`build.zig` 里 `addModule("zhttp", .{ .root_source_file = ... })` 换成路径依赖）。
   验收：本地目录名 == 仓名；`git remote -v` 指 `likebox`。
6. **瘦身 zhttp + 双仓各自跑总闸**：zhttp 删 `likebox/`、`build.zig` 去掉 likebox 目标与 sqlite 编译；`likebox` 仓的 `scripts/accept.ps1` 补 `-Dzhttp` 参数。
   验收：`likebox` 仓总闸 7/7 PASS（框架仓没有产品对拍，步数比原来少两步）；`zhttp` 仓 3/3 PASS（编译 + 单元测试 + 框架服务端自证）；两仓 `git status` 干净。

**红线**

- 任何一步失败就停下修，不许"先往下走、回头再补"：第 2、3 步出错会静默污染真值（对拍照样跑，但答案已经不是原来那份）。
- 拆仓前打 tag `pre-split`、拆完打 `post-split`，保证任何时候都能回到确定状态。
- 拆仓期间不改 `zhttp/src/`：两边共用一套对拍基线时动框架，等于同时污染两边的证据。
- **真源副本不许 `git pull`**：本地 `likebox-python` 在 `commit 10347fe`，与远端 `main` 已分叉（本地 6 条未推、远端 5 条本地没有）。真值文件全部由这个副本产出，拉了就可能换掉 `app.py`，让 12 套对拍静默漂移。要升级真源 = 一次显式的「重新采真值 + 全量复跑」动作，不是顺手 pull。

**执行结果（2026-12-24，六步逐条自证）**

| 步 | 动作 | 证据 |
|---|---|---|
| 1 | GitHub `LikeBox` → `likebox-python`；zhttp 打 `pre-split`（`f9fc2b9`，已推） | `gh repo view` 新名生效；改名后旧链自动重定向已按计划不依赖 |
| 2 | 本地 `D:\codes\LikeBox` → `luckyme258/likebox-python`，`remote set-url` + `fetch --prune` | `git remote -v` 指新名；旧路径已不存在 |
| 3 | 8 处引用改指新目录（6 个 `*ref.py` + `import.zig`/`rules.zig` 注释 + `DOCS.md`） | 提交 `665add4` |
| 4 | `reference.py` 重产真值 → `git status` 零 diff；`fcmp.py` **18/18** | 真值文件一字节未变 = 路径改对了 |
| 5 | `subtree split -P likebox` → `likebox-only`（`0be2533`）→ 克隆 `luckyme258/likebox` → 建私有空仓 → `push -u origin master`，打 `post-split` 并推 | 新仓 `master`=`049a2db`→`914a423`；本地目录名 == 仓名 |
| 6 | zhttp 删 `likebox/`、`build.zig` 去掉产品目标与 sqlite；产品仓补独立 `build.zig`（`-Dzhttp`）+ 7 步 `accept.ps1` | **产品仓 7/7 PASS**（21+12+5+5+7+18+3+16+9+12+28+5+12+10 条用例全绿，`bench/results/accept-20261224-1610.json`）；**框架仓 3/3 PASS**（`accept-20261224-1608.json`） |

**第 1 步的两处偏差（有意为之，不是漏做）**：`py-final` tag 与旧仓 README 的「已冻结」说明都**没有推**——本地 `likebox-python` 的 `main`（`10347fe`）与远端 `main`（`5d028a8`）已分叉且本地有 6 条未推提交，往公有仓推 tag 会把没打算公开的提交一起上传，在分叉线上加冻结说明也只会得到一条推不上去的本地提交。要补这两件，得先决定那条分叉线的去留。

**拆仓中发现的三个真问题（都已修，写下来防复发）**

1. `src/` 里写死了 `likebox/fixtures/...`、`likebox/web/...` 前缀（`main.zig` ×4、`pages.zig` ×3、`backups.zig` ×2、`lan.zig` ×2），搬到仓根后全部要改成裸相对路径，`WEB_ROOT` 常量同样。只改脚本路径不够。
2. `tools/pagescmp.py` 与 `dumpschema.py` 里还剩**绝对路径** `<repo>/likebox\fixtures\bookmarks-baseline.db`——拆仓后它们靠"旧目录还在"侥幸通过，删了 `zhttp\likebox` 立刻 `FileNotFoundError`。**教训：对拍要全量复跑，不能只挑一站。**
3. `bench/server_stats.py` 依赖产品的 684 KB 样本 `favorites_likebox.html`。框架仓不该依赖产品数据，改成"样本存在就用、不存在就自造同体积正文"。

**追加（2026-12-25，两件拆仓遗留的「伪造证据」，都已修）**

4. `examples/bench.zig` 的 `STATIC_ROOT` 还是 `likebox/web/static` —— 本仓已经没有 `likebox/`，`/static/app.js` 静默变 404，而 `server_stats.py` 照样把 404 的耗时写成 `static_p95_us`（"789 µs 很快"其实是打 404）。修法：bench 启动时在 `bench/tmp/app.js` 自造 105 KB 样本（`STATIC_ROOT = "bench/tmp"`，`bench/tmp/` 进 `.gitignore`），并在 `server_stats.py` 测前做**样本自检**：`/static/app.js` 必须 200 且 ≥100 KB、`/json` 必须 200 且 ≥60 KB，对不上直接 return 3，不测假数字。
5. 同一脚本里的 `HTML = ROOT/"likebox"/"fixtures"/...` 也指向已删目录。改成上传正文一律自造 684 KB（与产品样本同尺寸、跨机器可复现），不再引用别仓文件。
6. `gpa` 泄漏检查在新退出路径下开始暴露：`bench.zig` 的 `json_payload` 是全局常驻，进程一被正常收尾，DebugAllocator 就把"泄漏"打到 stderr。已加 `defer gpa.free(json_payload)`，现在优雅退出是干净 exit 0、零泄漏输出。

## 排期与依赖

```
Z-00（尺子）
 ├─> Z-01（peer）      ──┐
 ├─> Z-02（并发）      ──┼─> Z-08（中间件）─> LikeBox 阶段 2（只读 API）
 ├─> Z-03（multipart） ──┤
 ├─> Z-04（form/cookie）─┤
 └─> Z-05（退出）      ──┘
Z-06 / Z-07 / Z-09 / Z-10：与上面并行，谁先空谁做
P1（Z-11~Z-13、Z-15）：LikeBox 跑通后再做，避免为不存在的需求改签名（全部落地：Z-04/Z-06/Z-07/Z-09/Z-11/Z-12/Z-13/Z-15 已发 v0.6~v0.9；Z-17/Z-18 为收口后补的对齐与自证）
```

## 完成定义（DoD）

1. `CONTRACT.md` 版本号已改，条目与实现一一对应。
2. `scripts/accept.ps1` 全绿，结果留档到 `bench/results/`。
3. `zig build test` 与三个示例编译通过。
4. 没有引入任何第三方依赖。

- **Z-03b ✅（顺带修的真 bug）** `Request.init(head, arena)`：把 `target/path/query/content_type` 立刻拷进请求 arena。原实现直接持有 `head.head.*` 切片，读 body 时底层缓冲被覆盖 —— 实测 **≥64 KB 的 multipart 上传会丢 Content-Type**（8 KB 以内侥幸正常），表现为随机 400 `bad multipart`。契约 v0.2 补了「七、请求字段生命周期」。

## Z-00 进度（2026-12-23）

尺子已经能跑：`examples/bench.zig`（四条通道 + 684 KB 上传口）、`bench/bench_client.py`（端到端 + 并发 + RSS）、`bench/server_stats.py`（服务端自证）、`bench/product.py`（LikeBox 产品级）。

- 已达标：`/ping` P50 108 µs、100 KB JSON P95 404 µs、105 KB 静态 P95 778 µs、684 KB multipart P95 3.23 ms、1 万请求 RSS +0.0 MB、冷启动（进程内）7 ms、空闲 RSS 3.77 MB、空闲 CPU 0%。
- **未达标且已知原因**：8 客户端并发 ping P95 18 ms（阈值 5 ms）→ 单线程串行 accept。这就是 Z-02，下一件要做的活。
- Z-00 还差：`scripts/accept.ps1` 一键全绿入口 + 结果归档（数据已经能产，脚本待拼）。

- **Z-02 ✅（2026-12-23）** `Config.workers`（默认 1，上限 8）：N 个线程共享 listen socket 各自 accept。8 客户端并发服务端 P95 7.5 ms(4 线程) / 4.6 ms(8 线程)，p50 200 µs。LikeBox 已切 4 线程，全部对拍套件复跑仍绿；首屏 P95 2.94→0.78 ms，`/api/bookmarks` 13.04→5.62 ms。

- **服务端页面 2 条 ✅（2026-12-23）** `GET /tags`、`GET /tags/:tag`：Flask 模板静态化 + 占位替换（`{{TAG}}` / `<!--TAGS_LIST-->`），标签按 `(-count, tag)` 排；5/5 与 Flask 归一化 HTML 逐字一致（`tools/pagesref.py` 产真值、`tools/pagescmp.py` 对拍）。
- **导出 2 条 ✅（2026-12-23）** `POST /api/export/text`（三种 folder 分支 + `serialize_bookmarks` 复刻，`library_id or library` / `bool(include_subfolders)` 都按 Python 真值与 `int()` 语义解析）与`GET /api/export`（`build_export` 复刻：按 folder 树嵌套、缩进 4 空格递进）。13 个文本用例 + 3 个 HTML 用例 **16/16 逐字节一致**（`tools/eref.py` / `tools/ecmp.py`）；HTML 行尾为 CRLF —— 与 Flask `path.write_text()` 在 Windows 落盘后 `send_file` 的字节一致。

- **Z-14 ✅（2026-12-24）局域网访问**：框架升 v0.5（`Config.before` 路由前钩子 / `remote_addr` / `header()` / `cookie()` / `setCookie`·`clearCookie`），LikeBox 实现守卫、登录页、`/login`·`/logout`·`/api/network`·`/api/network/settings`·`/api/network/password`，密码哈希用 werkzeug 兼容 scrypt（`scrypt:32768:8:1$salt$hex`），会话是 HMAC-SHA256 签名 cookie（`lb_lan`）。Flask 真值 28 条、Zig 28/28 全等（`tools/lanref.py` → `tools/lancmp.py`）。
- 踩实：Windows 上 `getpeername` 不可用（Zig 的 Io 走 AFD，句柄非 SOCKET，报 10038）；本机 IPv4 枚举前必须自己 `WSAStartup`，否则 10093。

- **备份 2 条 ✅（2026-12-24）** `GET /api/backups`、`POST /api/backups`：进程内已有 sqlite 连接当源（`sqlite3_backup_*` 在线备份）→ 临时 `.tmp` → `PRAGMA integrity_check` + 必需表 + 收藏/文件夹数量对账 → 改名落地 → 按 mtime 保留 3 份。启动先备一份、之后每 2 小时一次（`std.Thread` + `io.sleep`）。5/5 与 Flask 语义全等（`tools/bref.py` → `tools/bcmp.py`），含「空列表 / 立即备份 / 备份后状态 / 混入坏库触发 prune 与校验失败」四个场景。
- 踩实：Windows 上**不要为备份另开第二个 sqlite 连接**（同库再开 RO 会被 FileBusy 卡到 4 秒）。复用进程内连接即可，`store.raw()` 就是给它用的。

## v0.6 收口（2026-12-25）

Z-13 → Z-07 → Z-04 → Z-06 → Z-09 → Z-12 六张工单按用户拍板的顺序全部落地，框架总闸 3/3 PASS、产品总闸 7/7 PASS。

| 项 | 数字 |
|---|---|
| 框架总闸（`accept-20261225-1631.json`） | `/ping` P50 **36 µs**、JSON P95 **184 µs**、静态 P95 **509 µs**、684 KB 上传 P95 **731 µs**、8 并发 P95 **42 µs** |
| 表单（Z-04） | `bench/form_probe.py` 4/4（中文/`+`/重复键/非 urlencoded） |
| 头帮手（Z-06） | 单测逐字节；产品 `ecmp` 16/16 |
| 测试客户端（Z-09） | 2 个单测、7 条断言，零端口零 sleep |
| 运行时静态根（Z-12） | `bench/static_probe.py` 8/8（同进程两目录、穿越 403、前缀边界） |
| 产品体积 | 开发档 **4 023 296 B**、出包档 **2 301 952 B** |

### Z-15 错误页统一（已落地）

- 四类（404/405/413/500）各两套形态（JSON/HTML），默认 JSON；HTML 出固定模板、500 不带错误名。
- 坑：`Accept` 必须在 `readerExpectNone` 之前读（之后 `iterateHeaders` 会 assert panic），故 `Ctx.client_wants_html` 在请求开始时就快照。
- 顺手补的：`content-length > max_body` 在读 body 前直接 413（之前会把整个超限 body 读进来再报错）。

### Z-11 显式 App 上下文（已落地）

- 框架侧：`Config` 的 `user_data` 拆成 `app: ?*anyopaque` + `app_type: ?[]const u8`；新增 `Config.withApp(ptr)`，用 `std.meta.Child(@TypeOf(ptr))` 推目标类型、`@typeName(T)` 打标记；`Ctx.app(comptime T)` 比对类型名，不一致 `std.debug.print` 两端名字后 panic。
- 单测：`testclient.zig` 加 `test "ctx.app(T) 取回同一个对象"`——`Store{ n: u32 = 0, tag: []const u8 = "likebox" }`，先断言 `"n":42`，改 `store.n = 7` 再断言 `"n":7`，证明是同一指针而不是拷贝。
- 产品侧：`api/export/extra/folders/importapi/lan/pages/tagdetail/write` 9 处 `ctx.userData(store.Store)` → `ctx.app(store.Store)`；`main.zig` 的 `runWith` 配置改成 `(zhttp.Config{...}).withApp(&g_store)`。
- 踩坑：① 结构体字面量直接点方法要加括号——`zhttp.Config{...}.withApp()` 报 `expected 
 after argument`，写成 `(zhttp.Config{...}).withApp()`；② 幂等守卫不能用「子串在不在文件里」，注释里提过的函数名会让守卫误判跳过插入（`initWithApp` 就这么丢过一次），要锚定定义行。

| Z-17 | JSON 尾换行对齐 Flask | ✅ | `res.json`/`res.jsonRaw` 统一补 `\n`；`/api/bookmarks` 109 989 B 与 Flask 逐字节相同；产品总闸 `accept-20261225-1804` 7/7 PASS |

### Z-17 JSON 尾换行（已落地）

- 依据：Python 版 139 处 JSON 出口全部走 `jsonify`（`json.dumps(...) + "\n"`），`json.dumps` 直接调用的数量为 0，所以尾换行是系统性差异而不是某个接口的偶然。
- 落地：`Response.json` 的格式串改 `"{f}\n"`；`jsonRaw` 追加 `"\n"`；调用方不重复加。
- 自证：产品总闸 PASS，`bookmarks.bytes` 109 989（此前 109 988）、`counts.bytes` 190（此前 189）；对拍是语义比对（解析后比结构），不受影响，12 套仍全绿。

| Z-18 | `ctx.app(T)` 类型守卫自证 | ✅ | `examples/app_guard.zig` + `bench/app_guard_probe.py`：`/ok` 200 且 `{"n":5}`；`/bad` 触发 panic、退出码 3、stderr 打出 `app_guard.Store` 与 `app_guard.Wrong`，4/4 PASS |

### Z-18 类型守卫自证（已落地）

- 只测「写错类型会炸」这一条，不碰产品端口（示例监听 8790 回环）。
- 判据四条：正常取回值、错类型触发 panic（连接被重置）、进程退出码非 0、stderr 同时出现两端类型名。
- 实测输出：`zhttp: ctx.app(app_guard.Wrong) 类型不匹配，实际是 app_guard.Store` → `panic: zhttp: ctx.app() 类型不匹配`，exit=3。

## v0.10 收口（2026-12-26）：协议基线 + 静态缓存/分段

用户说「开始补充」，按上一轮评估的优先级先落地 P0 三件 + P1 两件（都在国土内、可自证），
TLS 与读超时仍然只做文档化建议（需反代前置 / 换 IO 模型）。

| 工单 | 内容 | 状态 | 自证 |
|---|---|---|---|
| Z-19 | Date 头 + 405 `Allow` + HEAD 自动降级 + 请求头快照 | ✅ | `bench/protocol_probe.py` G1/G2/G3 全绿 |
| Z-20 | 静态 ETag / Last-Modified / If-None-Match / If-Modified-Since → 304 | ✅ | 同探针 G4 全绿 |
| Z-21 | 静态单段 Range → 206 / 416，多段忽略 | ✅ | 同探针 G5 全绿（含 `bytes=-10` 后缀段） |
| Z-22 | 协议探针接入总闸（4/4）+ 文档 | ✅ | `accept-20261226-1107.json` PASS |

### Z-19 协议基线（已落地）

- `src/httpdate.zig`：RFC 1123 格式化器，`date` 与 `last-modified` 共用；单测锚定 3 个时刻（1970/2025/跨年）。
- `Router.allowedMethods`：按已注册路由算 `allow`，GET 在册自动补 HEAD；缓冲区不够时截到最后一个完整方法名。
- server：HEAD 用 GET 匹配；定长 HEAD 交给 std `respond()` 自己跳 body；流式 HEAD 已知长度用 eliding writer
  核销、未知长度报 `content-length: 0`（chunked 的终止块在 HEAD 里就是 body 字节）。
- **踩到两个真坑**：
  1. `req.header()` 在 `readerExpectNone` 之后会 panic（`std.http.Server.Reader.iterateHeaders` 断言
     `state == .received_head`）。修法：`Request.init` 时把全部头拷进 arena，`header()` 只读快照——
     顺带让「读完 body 还能读 cookie」成立，此前只是碰巧没炸。
  2. `respondStreaming(content_length = N)` 后不写满 N 字节，`end()` 会断言 `len == 0` 失败（连接被重置）。

### Z-20/Z-21 静态缓存与分段（已落地）

- 先 `statFile` 再 `readFileAlloc`：条件 GET 只凭 size+mtime 判 304，不必把文件读进内存。
- 强 ETag = `"<size>-<mtime秒>"`（hex）；同秒内改两次文件也会因 size 变化而不误判。
- 坑：`setHeader` 只存切片，`last-modified` 若指向栈上 `lm_buf`，响应写出时已成乱码（实测
  `last-modified` 值是一串二进制垃圾）——必须 `alloc.dupe` 进 arena。
- Range 单段三种形态 + 越界 416；多段按 RFC 忽略回 200（不实现 multipart/byteranges）。
- 单测：`static.zig` 加 Range 解析 7 条断言、ETag 匹配 4 条断言。

### 复测数字

| 闸 | 结果 |
|---|---|
| 框架总闸（`accept-20261226-1107.json`） | 4/4 PASS（编译 157.1 s、单测 10.1 s、服务端自证 10.4 s、协议探针 1.0 s） |
| `bench/protocol_probe.py` | 28/28 PASS |
| `zig build test` | 17/17 PASS |
