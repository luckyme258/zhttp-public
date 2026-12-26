# 文档地图（先看这一页）

> 这个仓库里文档有五份，各有**唯一职责**，互相不重复。要写东西时先确认该进哪一份，别新建第六份。
> 最后校对：2026-12-25（每次落地后顺手校一遍数字与路径，过期数字只该出现在"历史段"里）。

## 1. 分层

| 层 | 文档 | 唯一职责（只它说了算） | 谁在什么时候读 |
|---|---|---|---|
| 入口 | `README.md` | 这是什么、怎么跑起来、当前能力一览（✅/❌） | 第一次接触仓库、想知道能不能用 |
| 契约 | `CONTRACT.md` | **接口真源**：类型形状、生命周期、错误映射、红线、已知限制、版本沿革 | 动 `src/` 之前必读；改公开签名必须先改这里的版本号 |
| 工单 | `TICKETS.md` | 还剩什么没做、每条怎么验收、现在到哪一步（状态总览在开头） | 决定下一步做什么、判断某能力算不算完成 |
| 产品 | `luckyme258/likebox\README.md`（独立仓） | 产品目录结构、跑法、三条规矩（只用公开接口 / 数字来自 fixture / 先补真值） | 碰产品（`luckyme258/likebox`）之前 |
| 真值 | `luckyme258/likebox\docs\BASELINE.md`（独立仓） | 数据真值表、指纹、性能基线（含阈值与结论）、0.17 兼容坑 | 写业务代码、量性能、对拍前定口径 |

外部依赖的一份：`luckyme258/likebox-python\docs\ZIG-ACCEPTANCE.md`（产品级验收阈值），属于 Python 原版仓库，不在本仓维护，`TICKETS.md` 只引用不复制。

## 2. 按任务找文档

| 我要做的事 | 先读 | 再读 |
|---|---|---|
| 加/改一个框架公开 API | `CONTRACT.md` 一～五 | `TICKETS.md` 对应 Z 编号 → 改版本号 → 跑三个示例 |
| 抄一条 Flask 路由到 Zig | 独立仓 `README.md` 规矩 | `BASELINE.md` 第 1 节拿真值 → `luckyme258/likebox\tools\` 找同类 `*ref.py` 样板 |
| 判断"这块算写完了吗" | `TICKETS.md` 状态总览 | 对拍脚本退出码 + `bench/results/` 最新归档 |
| 量性能 / 报数字 | `BASELINE.md` 第 3、4 节 | 阈值在 `TICKETS.md` Z-00，口径以服务端自证为准 |
| 查 Zig 0.17 某个 API 怎么用 | `BASELINE.md` 第 6 节（兼容坑表） | 代码里现成用法（`store.zig` / `backups.zig` / `sync.zig` / `shell.zig`） |
| 拆仓 / 给仓库改名 | `TICKETS.md` Z-16 | 三个仓的名字表 + 六步顺序（两个大小写坑） |
| 改「关服务 / Ctrl-C / 退出收尾」 | `CONTRACT.md` 十六 | `TICKETS.md` Z-05（自连唤醒的原因 + 实测数字） |
| 改「连接模型 / keep-alive / 一连接多请求」 | `CONTRACT.md` 十七 | `TICKETS.md` Z-13（为什么定时关连接在 Windows 上做不到、名额制怎么算） |
| 改「响应怎么发 / 大响应 / 导出 / 附件」 | `CONTRACT.md` 十八 | `TICKETS.md` Z-07（流式三条路径、头发出去之后为什么改不了状态码、计时口径） |
| 产品桌面化（双击自动开浏览器 / 二次启动不报错） | 独立仓 `README.md` 「双击启动」一节 | `BASELINE.md` 3.1（体积增量）+ 第 6 节（kernel32 extern 与 connect timeout 坑） |

## 3. 证据在哪（不在文档里，在文件里）

- **真值**：独立仓 `luckyme258/likebox\fixtures\expected_*/`（`steps.json` 是 Flask 侧答案，`zig_*.json` 是 Zig 侧实测）。
- **对拍套件**：独立仓 `luckyme258/likebox\tools\` 下成对出现 —— `xxxref.py` 用 Flask `test_client` 产真值，`xxxcmp.py` 打 Zig 版逐字段比。现有：

| 能力 | 真值脚本 | 对拍脚本 | 结果 |
|---|---|---|---|
| 只读/写接口 · 导入 · 批量 | `cases.py` `wref.py` `iref.py` … | `compare.py` `wcmp.py` `ircmp.py` | 全绿 |
| 文件夹与移动 | `fref.py` | `fcmp.py` | 18/18 |
| 标签页 `/tags`、`/tags/<tag>` | `pagesref.py` | `pagescmp.py` | 9/9 |
| 导出（文本 + HTML） | `eref.py` | `ecmp.py` | 16/16 |
| 重名检测 `/duplicates` | `fref.py` | `fcmp.py` | 9/9 |
| 页面标题抓取 | `tref.py` + `titlesrv.py` | `tecmp.py` | 12/12 |
| 局域网守卫与登录 | `lanref.py` | `lancmp.py` | 28/28 |
| 备份 | `bref.py` | `bcmp.py` | 5/5 |
| 双向同步 | `syncref.py` | `synccmp.py` | 12/12 |
| 网络检测（含本地测试站） | `checkref.py` + `checksrv.py` | `checkcmp.py` | 10/10 |

- **性能归档**：`bench/results/*.json`（`accept-*` 总闸、`server-*` 服务端自证、`product-*` 产品级）。同目录的 `*.log` 是跑测残渣，不进文档、不进提交。
- **一键总闸**：框架 `scripts/accept.ps1` **3 步**（编译 → `zig build test` → 服务端自证含 8 并发；冷缓存约 180 s，热缓存实测 **58 s**（40.5 + 8.0 + 9.3））；产品仓同名脚本 **7 步**（约 75 s，第 7 步把导出/页面/标题/局域网/备份/同步/检测七套对拍串起来）。UTF-8 BOM + LF。文档只说"全绿"，具体数字看它产出的 json。

## 4. 文档纪律

1. **一份职责只写一处**：接口写 `CONTRACT.md`、数字写 `BASELINE.md`、状态写 `TICKETS.md`、地图写这里。其它文档链接过去，不复述。
2. **改签名先改版本**：`CONTRACT.md` 顶部版本号先动，再动代码；`TICKETS.md` 的条目标 ✅ 必须附证据（脚本名 + 用例数）。
3. **数字要能追溯**：任何写进文档的毫秒/字节，都要能指到 `bench/results/` 里某份 json 或某次对拍输出；量不到就写"未量"，不估算。
4. **进行中的东西标状态**：已验证的写 ✅，跑一半的写"进行中 + 当前分子"，别为了好看提前写完成。
5. **一次性脚本用完即删**：`_probe*.py` / `_patch*.py` 这类临时脚本不进仓库；需要长期留的改造成 `tools/` 里的正式工具。

- `CONTRACT.md` 十九～二十二：表单（Z-04）、头帮手（Z-06）、运行时静态根（Z-12）、测试客户端（Z-09）
- `bench/form_probe.py`、`bench/static_probe.py`：Z-04 / Z-12 的真机自证脚本
- `src/testclient.zig`：Z-09 测试客户端，自带 2 个单测

- `CONTRACT.md` 二十三：错误页统一（Z-15，JSON/HTML 两套 + 超限早拒）
- `bench/error_probe.py`：Z-15 真机自证（四类错误 × 两种 Accept，20 条判据）

- `CONTRACT.md` 二十四、应用上下文（Z-11）：`withApp` / `ctx.app(T)` / 类型名比对 panic

- `CONTRACT.md` 二十五、JSON 尾换行（Z-17）：`json`/`jsonRaw` 补 `\n`，对齐 Flask `jsonify`
- `bench/app_guard_probe.py`：`ctx.app(T)` 类型守卫自证 4 判据（Z-18）
