# Stage 4B-3-C1 Git 状态前后对比

- 工作副本：`E:/Zigrika-Work/zigrika`
- 原始源码：`D:/Zigrika`（本轮未触碰）
- 固定 HEAD：`2f94ef5af65d4e8b3b09ab372d0bf576829cda81`
- 分支：`master`
- 快照生成：前快照 `2026-12-25T22:08:09+08:00`，后快照 `2026-12-25T22:21:06+08:00`
- 证据目录：`E:/Zigrika-Work/reports/c1-logs/`

## 1. HEAD 与分支

| 项目 | 执行前 | 执行后 | 结论 |
| --- | --- | --- | --- |
| HEAD | `2f94ef5af65d4e8b3b09ab372d0bf576829cda81` | `2f94ef5af65d4e8b3b09ab372d0bf576829cda81` | 不变 |
| 分支 | `master` | `master` | 不变 |

## 2. `git status --short` 前后对比

执行前（仅 C0 既有改动）：

```text
 M gamesv/src/network/Connection.zig
 M gamesv/src/network/Message.zig
?? gamesv/src/network_reliability_p0_test.zig
```

执行后（C0 既有改动 + C1 预期改动）：

```text
 M common/src/FileSystem.zig
 M gamesv/src/logic/Scene.zig
 M gamesv/src/logic/handlers/scene.zig
 M gamesv/src/network/Connection.zig
 M gamesv/src/network/Message.zig
?? common/src/filesystem_c1_test.zig
?? gamesv/src/filesystem_c1_integration_test.zig
?? gamesv/src/network_reliability_p0_test.zig
```

新增项与 C1 预期完全一致：

- 修改：`common/src/FileSystem.zig`、`gamesv/src/logic/Scene.zig`、`gamesv/src/logic/handlers/scene.zig`
- 新增：`common/src/filesystem_c1_test.zig`、`gamesv/src/filesystem_c1_integration_test.zig`
- C0 三 P0 文件状态与程序内容均未变化。

## 3. 三 P0 受保护文件哈希

| 文件 | 执行前 SHA-256 | 执行后 SHA-256 | 与 C0 基线比较 |
| --- | --- | --- | --- |
| `gamesv/src/network/Message.zig` | `e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba` | `e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba` | 一致 |
| `gamesv/src/network/Connection.zig` | `5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3` | `5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3` | 一致 |
| `gamesv/src/network_reliability_p0_test.zig` | `4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5` | `4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5` | 一致 |

三份 P0 文件的执行前/执行后哈希同时保存在 `stage4b3-c1-file-hashes.json` 的 `p0_protected_files` 与 `post-snapshot.json` 的 `p0_files` 中。

## 4. 完整跟踪 diff 哈希

| 项目 | 执行前 | 执行后 |
| --- | --- | --- |
| `git diff` SHA-256 | `42a8cbabbafd962ec769099ae723b62bc2efd696a9d938e0319094d84c6d06cc` | `7b2017d465df95d87c2e49cc12e17cfc8f468d357286c077a5034ebbfff3281f` |
| 跟踪文件 diff 统计 | `Connection.zig 83` / `Message.zig 4` | 增加 `FileSystem.zig 676`、`Scene.zig 47`、`handlers/scene.zig 21` 的 C1 变更 |
| diff 文件 | `c1-logs/pre-git-diff.patch` | `c1-logs/post-git-diff.patch` |

`post-git-diff.patch` 同时包含 C0 既有 P0 改动和 C1 改动。C1 自身补丁（仅 C1 三个修改文件 + 两个新测试文件）单独输出为 `stage4b3-c1-git-diff.patch`，避免把 C0 基线误算入 C1。

## 5. 源码清单（排除 `.git` / `.zig-cache` / `zig-out` / `assets`）

| 项目 | 数量 |
| --- | --- |
| 执行前 | 379 |
| 执行后 | 381（+2，即两份新增测试文件，符合预期） |
| 删除 | 0 |
| 已修改 | 3（`FileSystem.zig`、`Scene.zig`、`handlers/scene.zig`） |
| 新增 | 2（`filesystem_c1_test.zig`、`filesystem_c1_integration_test.zig`） |

## 6. 禁止修改对象检查

| 对象 | 执行前 | 执行后 | 结论 |
| --- | --- | --- | --- |
| `state/` 文件数 | 53 | 53 | 不变 |
| `state/` 总字节与逐文件 SHA-256 | 见 `pre-snapshot.json` | 见 `post-snapshot.json` | 无任何新增/删除/修改、无内容变化 |
| `assets/` 文件数 / 总字节 / 最大 mtime | 1914 / 782631018 / 1794926611946534100 | 1914 / 782631018 / 1794926611946534100 | 完全不变 |
| `D:/Zigrika` 原始源码 | 未读写 | 未写 | 未触碰 |
| 匹配的服务端/客户端/Launcher 进程 | 0 | 0 | 未启动任何进程 |
| Git 提交/索引/历史操作 | — | — | 执行 `rev-parse`/`branch`/`status`/`diff` 等只读查询，无 commit/add/stash/reset/checkout/clean/rebase/merge |

## 7. 原始快照与对比文件

- `E:/Zigrika-Work/reports/c1-logs/pre-snapshot.json`
- `E:/Zigrika-Work/reports/c1-logs/post-snapshot.json`
- `E:/Zigrika-Work/reports/c1-logs/pre-post-compare.json`
- `E:/Zigrika-Work/reports/c1-logs/pre-git-status.txt`
- `E:/Zigrika-Work/reports/c1-logs/post-git-status.txt`
- `E:/Zigrika-Work/reports/c1-logs/pre-git-diff.patch`
- `E:/Zigrika-Work/reports/c1-logs/post-git-diff.patch`
