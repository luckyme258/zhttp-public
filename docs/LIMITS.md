# 能力边界（公开版）

zhttp 的定位是**「一台上网小工具/内网小服务」的 HTTP 框架**，不是通用 Web 框架，不对标 Django/Flask/Express。
这份文档只回答一个问题：**哪些能用、哪些别指望。**

> English: zhttp is a small, dependency-free HTTP server framework for Zig, aimed at
> personal tools and LAN services. It is NOT a general-purpose web framework.
> See "Not supported" below before deploying it on the public internet.

## 1. 已经能用的（都有实测自证）

| 能力 | 说明 |
|---|---|
| HTTP/1.1 | 请求/响应、keep-alive（名额制，默认关）、chunked 与定长流式响应 |
| 路由 | 静态段、`:param`、`*path` 通配；路由优先于静态目录 |
| 请求 | method / path / query（percent-decode）/ body / 表单（urlencoded）/ multipart / cookie / 全部请求头（init 时快照） |
| 响应 | 状态码、任意头、text / html / json / bytes、cookie 帮手、附件下载头、流式 |
| 静态文件 | 运行时多目录挂载、按扩展名 content-type、拒路径穿越、`etag`/`last-modified`、304 条件 GET、单段 Range → 206/416 |
| 协议正确性 | 每响应 `date`；405 带 `allow`；HEAD 自动降级 GET 只发头；错误页统一（JSON 默认 / HTML 可选） |
| 工程化 | 请求级 arena（用完整体释放）、错误→状态码映射、单 `before` 钩子、零端口测试客户端、`bench_timing` 自证钩子、优雅退出 |
| 资源占用（本机实测） | 空载 RSS 约 5.6 MB；进程内冷启 33 ms；`/ping` P50 几十 µs |

## 2. 明确不支持（不要指望）

| 不支持 | 现状 / 替代做法 |
|---|---|
| **TLS / HTTPS** | 无。要对外就前置 nginx/caddy 终止 TLS，zhttp 只监听回环。 |
| **读超时 / 慢连接防护** | 无。Windows 上没有可用的定时 socket 读，空闲连接只能占 worker 名额。公网暴露前必须有反代 timeout。 |
| 压缩（gzip / br / deflate） | 无。静态资源已靠 `etag`+304 避免重复传输。 |
| HTTP/2、WebSocket、SSE 专用封装 | 无（流式响应可以自己写 SSE，但没有封装）。 |
| 多段 Range（`multipart/byteranges`）、`If-Range` | 无。多段 Range 会被忽略，回 200 整份。 |
| 认证 / 会话 / CSRF / CORS | 无。用 `Config.before` 自己做；框架不提供。 |
| 中间件链、响应后钩子 | 只有一个 `before`；多个逻辑自己在一个函数里串。 |
| 请求体流式落盘 | 请求体全在内存，上限 `max_body`（默认 8 MB）。大文件上传请自己限流或拒绝。 |
| 配置文件 / CLI | `Config` 只能代码里写。 |
| 模板引擎 / ORM / 数据库 | 永不进框架。 |

## 3. 并发模型（决定了适用场景）

- **线程池 + 每连接一线程**，`Config.workers` 上限 8，默认 1。
- 没有异步事件循环；慢客户端会占住 worker。
- 适用：本机工具、家用/办公局域网、几十个并发以内的内部服务。
- 不适用：公网高并发、需要长连接海量并存的场景。

## 4. 平台与版本

- 实测：**Windows x64 + Zig 0.17.1**（本机双核 A4-5300）。
- Linux/macOS：代码只用 std 标准库，CI 会跑 `zig build test`，但**作者没有长期跑过**；
  发现平台问题请提 issue 并附 `zig version` + 平台。
- API 稳定性：**v0.x 不承诺兼容**，小版本之间可能改字段；v1.0 之后才谈稳定。

## 5. 安全默认值

- 默认监听 `127.0.0.1`（只本机），改成 `0.0.0.0` 就等于对内网开放，请自己加认证。
- `max_body` 默认 8 MB，超了在读 body 前直接 413。
- 静态路径含 `..`、反斜杠、NUL 一律 403，不做归一化尝试。
- 框架不做任何输入转义；HTML 拼接请调用方自己负责。

## 6. 部署到公网的推荐形态

```
client ──TLS──> nginx / caddy ──plain──> zhttp (127.0.0.1:8182)
```

反代侧至少要设：`proxy_read_timeout`、`client_max_body_size`（和 `max_body` 对齐）、
`limit_conn`、访问日志。这样能补上 zhttp 缺的 TLS、读超时与限流，且不用改一行框架代码。
