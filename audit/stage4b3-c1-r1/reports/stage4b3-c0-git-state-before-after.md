# 阶段 4B-3-C0 执行前后 Git 状态对比

- 工作副本：`E:/Zigrika-Work/zigrika`
- 固定 HEAD：`2f94ef5af65d4e8b3b09ab372d0bf576829cda81`
- 执行前快照：`E:/Zigrika-Work/reports/c0-logs/pre-snapshot.json`（2026-12-25T21:44:58.668717+08:00）
- 执行后快照：`E:/Zigrika-Work/reports/c0-logs/post-snapshot.json`（2026-12-25T21:48:47.577987+08:00）
- 执行前完整 diff：`E:/Zigrika-Work/reports/c0-logs/pre-git-diff.patch`
- 执行后完整 diff：`E:/Zigrika-Work/reports/c0-logs/post-git-diff.patch`

## 总览

| 项目 | 执行前 | 执行后 | 对比 |
|---|---|---|---|
| 执行时间 | 2026-12-25T21:44:58.668717+08:00 | 2026-12-25T21:48:47.577987+08:00 | — |
| Git HEAD | 2f94ef5af65d4e8b3b09ab372d0bf576829cda81 | 2f94ef5af65d4e8b3b09ab372d0bf576829cda81 | 一致 |
| 分支 | master | master | 一致 |
| git status --short | M gamesv/src/network/Connection.zig / M gamesv/src/network/Message.zig / ?? gamesv/src/network_reliability_p0_test.zig | M gamesv/src/network/Connection.zig / M gamesv/src/network/Message.zig / ?? gamesv/src/network_reliability_p0_test.zig | 一致 |
| 工作树 diff SHA-256 | 42a8cbabbafd962ec769099ae723b62bc2efd696a9d938e0319094d84c6d06cc | 42a8cbabbafd962ec769099ae723b62bc2efd696a9d938e0319094d84c6d06cc | 一致 |
| 源码/配置文件数（排除 assets/.git/缓存） | 379 | 379 | 无增删改 |
| state 文件数 / 字节 | 53 / 66716 | 53 / 66716 | 无增删改 |
| assets 文件数 / 字节 | 1914 / 782631018 | 1914 / 782631018 | 一致 |
| 相关进程（cfgsv/loginsv/gamesv/客户端/Helios/KRSDK/launcher） | 0 | 0 | 前后均为 0 |

## 三个 P0 文件 SHA-256（执行前 → 执行后）

| 文件 | 字节 | SHA-256（前后一致） |
|---|---:|---|
| `gamesv/src/network/Message.zig` | 5564 | `e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba`（一致） |
| `gamesv/src/network/Connection.zig` | 28719 | `5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3`（一致） |
| `gamesv/src/network_reliability_p0_test.zig` | 21588 | `4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5`（一致） |

## 工作树清单变化

- 源码/配置清单（排除 `assets/`、`.git/`、`.zig-cache/`、`zig-out/`）：共 379 个文件；新增 无；删除 无；修改 无。
- `state/`：共 53 个文件（66716 字节）；新增 无；删除 无；修改 无。
- `assets/`：1914 个文件（782631018 字节），前后统计一致。
- 说明：`zig build` 仅写入被 `.gitignore` 忽略的 `zig-out/` 与 `.zig-cache/`（默认缓存路径），未清理任何缓存；隔离缓存验证构建的输出全部位于 `E:/Zigrika-Work/reports/c0-logs/` 下（`c0-fresh-cache/`、`c0-fresh-global/`、`c0-fresh-out/`）。
- 未执行 `git commit`、`git add`、`git stash`、`git reset`、`git checkout`、`git clean`、`git rebase`、`git merge`。

## 相关进程快照

- 执行前匹配进程数：0；执行后匹配进程数：0（匹配关键字：zigrika/cfgsv/loginsv/gamesv/helios/krsdk/wuthering/client-win64/launcher/qingzhou/wuwa）。

判定：执行前后工作树、state、assets、进程均无变化，C0 为严格只读验证（除临时构建产物外无任何写入）。
