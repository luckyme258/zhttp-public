# 公开发布与同步（维护者内部说明）

## 两个仓的分工

| 仓 | 可见性 | 角色 |
|---|---|---|
| `luckyme258/zhttp` | 私有 | **唯一开发源**，日常提交、工单、完整历史都在这里 |
| `luckyme258/zhttp-public` | 公开 | **发布镜像**，只做干净导入，不含开发历史 |

硬规矩：

1. **只允许私有仓 → 公开仓单向同步**，公开仓不接受任何直接提交（含网页上改 README）。
2. 公开仓的历史从 v0.10.0 起算，用「新目录 + `git archive` + 单提交」导入，不搬旧历史。
3. 每次同步后在公开仓打 tag，并在 GitHub Releases 写清变更。

## 同步步骤

```bash
# 1) 在私有仓确认干净
cd <repo> && git status --short && git log --oneline -1

# 2) 导出到临时目录（只包含被跟踪文件）
rm -rf ../_zhttp_public && mkdir ../_zhttp_public
git archive HEAD -o ../_zhttp_public/src.tar
cd ../_zhttp_public && tar -xf src.tar && rm src.tar

# 3) 剔除不能公开的内容：产品对拍结果、本机日志
rm -f bench/results/*product*.json bench/results/*python*.json bench/bench.*.log

# 4) 全新历史 + 打 tag + 推送
git init -b master && git add -A && git commit -m "zhttp vX.Y.Z（干净导入）"
git tag -a vX.Y.Z -m "zhttp vX.Y.Z"
git remote add origin git@github.com:luckyme258/zhttp-public.git
git push -u origin master && git push origin vX.Y.Z
```

## 白名单 / 黑名单

- **可以公开**：`src/`、`examples/`、`bench/*.py`（框架自身通道）、`bench/results/{server,accept}-*.json`、`docs/`、`README` / `CONTRACT` / `DOCS` / `TICKETS` / `CHANGELOG` / `LICENSE` / `build.zig*`。
- **不能公开**：任何带真实书签数据的 `*.db`、`fixtures/`、`bench/results/*product*.json`（内含私有产品路径与数据口径）、`bench/bench.out.log` / `bench.err.log`、`_ac*.txt`、`__pycache__/`。
- 文档里不写本机绝对路径：仓库路径写 `<repo>`，工具链写 `zig` / `python`。

## 私有仓的 CI

私有仓的 GitHub Actions 会因账号自带额度用尽而直接失败（"recent account payments have failed"），
所以私有仓的 Actions 已在仓库设置里关闭；**CI 只在公开仓跑**（Windows + Linux 两个矩阵）。
私有仓的验证靠本机 `scripts/accept.ps1` 总闸。
