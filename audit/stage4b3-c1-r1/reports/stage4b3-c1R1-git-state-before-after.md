# Stage 4B-3-C1-R1 git 状态执行前后对照

- 生成时间：`2026-12-25T22:52:05.741597+08:00`
- 工作副本：`E:/Zigrika-Work/zigrika`；原始源码 `D:/Zigrika` 未触碰；HEAD 固定 `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`
- 前快照：`2026-12-25T22:35:48.192937+08:00`（label `pre-c1R1`）
- 后快照：`2026-12-25T22:49:25.379203+08:00`（label `post-c1R1`）

## 1. 前后一致项【已执行通过】

- HEAD：`2f94ef5af65d4e8b3b09ab372d0bf576829cda81` → `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`，一致：**True**
- 分支：`master` → `master`（未 commit、未 add、未 stash、未切分支）
- `git status --short` 前后完全相同（均为 C0 三 P0 修改 + C1 三修改 + 两个 C1 新增测试文件，R1 未新增或删除文件）：

```
 M common/src/FileSystem.zig
 M gamesv/src/logic/Scene.zig
 M gamesv/src/logic/handlers/scene.zig
 M gamesv/src/network/Connection.zig
 M gamesv/src/network/Message.zig
?? common/src/filesystem_c1_test.zig
?? gamesv/src/filesystem_c1_integration_test.zig
?? gamesv/src/network_reliability_p0_test.zig
```

- 三 P0 受保护文件前后 SHA-256 一致：

  - `gamesv/src/network/Message.zig`：`e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba` → unchanged=True
  - `gamesv/src/network/Connection.zig`：`5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3` → unchanged=True
  - `gamesv/src/network_reliability_p0_test.zig`：`4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5` → unchanged=True

## 2. 发生的变化【已执行通过】

- worktree diff 哈希（`git diff` 相对 HEAD，含全部 C0+C1+R1 累积修改）：`7b2017d465df95d87c2e49cc12e17cfc8f468d357286c077a5034ebbfff3281f` → `6d35c0fd10f5c612c95f635c8e9db04b0604b8d3cbf2ac7a5715bf8f17dd83c0`
- 源码清单（排除 `.git`/`.zig-cache`/`zig-out`/`assets`）：前 381 文件 → 后 381 文件；新增 []；删除 []；内容变化 ['common/src/FileSystem.zig', 'common/src/filesystem_c1_test.zig']
- 即 R1 仅改动 `common/src/FileSystem.zig` 与 `common/src/filesystem_c1_test.zig`；`Scene.zig`、`handlers/scene.zig`、`filesystem_c1_integration_test.zig` 相对 R1 前快照字节不变（见 file-hashes.json `not_modified_by_r1_verified_vs_pre_snapshot`）。

## 3. 工作区外状态

- state 清单：前 53 / 后 53 文件，新增 []、删除 []、变化 []
- assets 统计前后一致：**True**（file_count=1914, total_bytes=782631018）
- 测试后进程匹配（`tasklist` + 关键词 `zigrika/cfgsv/loginsv/gamesv/helios/krsdk/wuthering/client-win64/launcher/qingzhou/wuwa`）：前 0 / 后 0，无遗留进程
- Zig 版本前后：`0.16.0` / `0.16.0`

> 说明：`post-git-diff.patch` 是相对 HEAD 的工作树累积 diff（包含 C0 与 C1 阶段先前已交付且未提交的改动）；纯 R1 增量补丁是 `stage4b3-c1R1-git-diff.patch`（基线为 `backups/stage4b3-c1R1-prechange/files/` 保存的 C1 版本）。
