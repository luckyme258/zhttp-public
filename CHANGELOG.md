# 更新记录

公开仓从 v0.10.0 开始收录；之前 v0.6–v0.9 只存在于开发仓，未公开发布。

## v0.10.0 — 2026-12-26

第一个公开版本。定位：本机小工具 / 内网小服务的 HTTP 框架（不是通用 Web 框架，
边界见 [docs/LIMITS.md](docs/LIMITS.md)）。

**协议基线（Z-19）**
- 每个响应带 `date`（RFC 1123 GMT）
- 405 响应带 `allow`，按已注册路由计算，GET 在册自动补 HEAD
- HEAD 自动降级到 GET 路由，只发头：定长响应沿用真实 `content-length`，流式响应核销字节不写 body
- 请求头在 `Request.init` 时快照进 arena，读完 body 后仍可取 `header()` / cookie
- 修掉两个隐蔽坑：`readerExpectNone()` 之后读 head 会 assert panic；`setHeader` 存栈切片导致响应头乱码

**静态文件缓存（Z-20）**
- 强 `etag`（`"<size-hex>-<mtime-hex>"`）、`last-modified`、`cache-control: public, max-age=60`、`accept-ranges: bytes`
- `if-none-match`（支持 `*` / 多值 / `W/`）优先，其次 `if-modified-since` 逐字节比对 → 304 空 body
- 条件判断只 `stat`，不读文件

**静态 Range（Z-21）**
- 单段 `bytes=a-b` / `a-` / `-n` → 206 + `content-range`
- 越界、坏格式、空文件 → 416 + `bytes */size`
- 多段（含逗号）按 RFC 忽略，回 200 整份

**工程化**
- 新增 `src/httpdate.zig`（RFC 1123 格式化，Date / Last-Modified 共用，保证 IMS 逐字节命中）
- `bench/protocol_probe.py`：28 条协议判据（Date / HEAD / 405 / 304 / Range），并入总闸
- 探针与示例去硬编码，仓库可在任意路径构建
- 加 `LICENSE`（MIT）、`build.zig.zon`（可作依赖引入）、GitHub Actions（Windows + Linux）

实测（Windows x64 / Zig 0.17.1 / 双核 A4-5300）：`/ping` P95 47 µs，静态 105 KB P50 419 µs，
空载 RSS 5.6 MB，进程内冷启 33 ms。
