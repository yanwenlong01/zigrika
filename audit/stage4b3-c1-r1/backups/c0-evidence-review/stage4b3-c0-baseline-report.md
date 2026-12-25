# 阶段 4B-3-C0 第一批 P0 基线固化与验证报告

| 项目 | 值 |
|---|---|
| 阶段 | 4B-3-C0（只授权 C0） |
| 工作副本 | `E:\Zigrika-Work\zigrika` |
| 原始源码 | `D:\Zigrika`（仅确认存在，未访问写入） |
| 固定 HEAD | `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`（执行前后一致） |
| 分支 | `master` |
| Zig | `0.16.0`（`E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe`） |
| 执行窗口 | 快照 `2026-12-25T21:44:58+08:00` → `2026-12-25T21:48:47+08:00`；命令运行 `21:46:18` → `21:48:40` |
| 结论 | **C0 PASS**。已立即停止，未执行 `git commit`，未开始 C1，未修改任何源码/配置/测试/state。 |

## 1. 结论摘要

1. **Git 基线一致**：HEAD 始终为固定值 `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`；`git status --short` 始终仅含三个 P0 路径（`M Connection.zig`、`M Message.zig`、`?? network_reliability_p0_test.zig`）；完整工作树 diff 前后 SHA-256 相同（`42a8cbab…`）。
2. **三文件哈希与历史证据完全一致，且 C0 期间未变化**：
   - `gamesv/src/network/Message.zig`：5,564 B，`e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba`
   - `gamesv/src/network/Connection.zig`：28,719 B，`5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3`
   - `gamesv/src/network_reliability_p0_test.zig`：21,588 B，`4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5`
3. **基线补丁已生成，且与历史补丁按字节完全一致**：`stage4b3-c0-p0-baseline.patch`，30,336 B，SHA-256 `4e5d615a3f72fd633689b9287e43fa19f8dea7c8d7b5bc5b22946aa631c99223`；仅含三个 P0 文件（`+48/-35`、`+2/-2`、`+464/0`）。
4. **构建通过**：默认 `zig build` 退出码 0（7/7 steps，缓存命中）；另以隔离缓存/输出目录重新全量编译验证，7/7 steps 成功，三个服务端程序均重新编译（各 58s），退出码 0，日志完整保存。
5. **专项测试与回归全部通过**：P0 专项测试根 **76/76 PASS**，其中 A-T1～A-T6（6）、B-T1～B-T6（6）、C-T1～C-T8（8）共 **20/20** 逐项在日志中为 OK；四个回归根 **61/61、8/8、21/21、72/72** 全部通过，退出码均为 0。
6. **只读保护有效**：执行前后 379 个源码/配置文件、53 个 `state` 文件、`assets` 统计、相关进程快照均无变化；未执行任何 Git 写操作、未启动任何服务端/客户端/Helios/KRSDK、未联网下载依赖、未清理任何缓存或临时文件。

## 2. 授权边界与禁止事项核对

**授权**：C0 基线固化与验证（Git 状态核验、文件哈希核验、生成基线补丁与哈希清单、工作副本内 `zig build`、专项/回归测试、`zig fmt --check`、交付报告）。

**明确未授权且未执行**：`git commit`、`git add`、`git stash`、`git reset`、`git checkout`、`git clean`、`git rebase`、`git merge`；C1 或任何后续代码修改。

| 禁止项 | 是否发生 | 证据 |
|---|---|---|
| 修改源码、配置、测试文件或 state | 否 | 前后源码/配置 379 文件清单、`state/` 53 文件清单逐文件哈希一致，无增删改 |
| `git commit`/`add`/`stash`/`reset`/`checkout`/`clean`/`rebase`/`merge` | 否 | 无任何此类命令；HEAD、status、diff 前后一致；HEAD 仍为固定提交 |
| 启动 cfgsv / loginsv / gamesv | 否 | 执行前后进程快照匹配数均为 0；仅运行了 `zig build`、`zig test`、`zig fmt --check` |
| 启动客户端 / Helios / KRSDK / launcher | 否 | 同上；未访问客户端目录 |
| 修改客户端文件 / 3.8.5 隔离文件 / BinData | 否 | 未触碰客户端与隔离目录 |
| 修改代理 / hosts / 防火墙 / 注册表 / 虚拟机 / 网卡 | 否 | 未执行任何此类操作 |
| 执行 `clear-all` / `serve-all` / `run-*` | 否 | 仅使用默认 install step 与直接 `zig test` |
| 联网下载依赖或更新项目 | 否 | 未执行下载/更新命令；`build.zig.zon` 无 dependencies；仅使用本地 Zig 0.16.0 |
| 清理构建缓存与临时文件 | 否 | 未删除 `.zig-cache/`、`zig-out/` 或任何临时文件 |
| 失败后自行改代码修复 | 否 | 无失败需要修复；未修改任何源码 |
| 移动/删除其他文件 | 否 | 仅新增 `E:/Zigrika-Work/reports/` 下交付物与 `c0-logs/` 证据 |

## 3. 执行前保护与 Git 状态核验

### 3.1 执行前快照（2026-12-25T21:44:58.668717+08:00）

- `git rev-parse HEAD` → `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`（与固定 HEAD 一致）
- `git branch --show-current` → `master`
- `git status --short`：

```
 M gamesv/src/network/Connection.zig
 M gamesv/src/network/Message.zig
?? gamesv/src/network_reliability_p0_test.zig
```

- 完整工作树 diff：`E:/Zigrika-Work/reports/c0-logs/pre-git-diff.patch`，8,058 B，SHA-256 `42a8cbabbafd962ec769099ae723b62bc2efd696a9d938e0319094d84c6d06cc`；`diff --stat` 显示仅上述两个修改文件（`50 insertions(+), 37 deletions(-)` 合计）。
- 三个 P0 文件均存在，且工作树仅包含这三个 P0 路径的改动，无其他源码/配置改动。
- 未覆盖、未清理任何现有工作树修改。

### 3.2 三文件 SHA-256 与历史证据对照

历史基线文件：`stage4b3-p0-file-hashes.json`（stage 4B-3 P0-1..P0-4，`baseline_head` 同上）。

| 文件 | 当前字节 / SHA-256 | 历史 after（字节 / SHA-256） | 一致 |
|---|---|---|---:|
| `gamesv/src/network/Message.zig`（P0-1，modified） | 5,564 / `e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba` | 5,564 / 同左 | 是 |
| `gamesv/src/network/Connection.zig`（P0-2/P0-3，modified） | 28,719 / `5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3` | 28,719 / 同左 | 是 |
| `gamesv/src/network_reliability_p0_test.zig`（P0-4 tests，added） | 21,588 / `4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5` | 21,588 / 同左 | 是 |

### 3.3 与历史补丁对照及补丁可复现性

- 历史补丁：`E:/Zigrika-Work/reports/stage4b3-p0-git-diff.patch`，30,336 B，SHA-256 `4e5d615a3f72fd633689b9287e43fa19f8dea7c8d7b5bc5b22946aa631c99223`，与 `stage4b3-p0-file-hashes.json` 记录一致。
- 本次用 `git diff`（两个已跟踪修改文件）拼接 `git diff --no-index -- /dev/null gamesv/src/network_reliability_p0_test.zig`（未跟踪新文件）重新生成，**合并结果与历史补丁 30,336 字节逐字节相同**，SHA-256 同为 `4e5d615a…`。
- 三段逐段比对：

| 段 | 文件 | 历史段字节 / SHA-256 | 本次段字节 / SHA-256 | 一致 |
|---|---|---|---:|
| 1 | `gamesv/src/network/Connection.zig` | 7,170 / `22c3858ca961a395e9ce326dc68faa404691ef13bf219f0761eaac511ac71cb0` | 7,170 / 同左 | 是 |
| 2 | `gamesv/src/network/Message.zig` | 888 / `251b40d19d3e152ca8859c4b7448986811feedd6a4756c94baa740e58dea45fd` | 888 / 同左 | 是 |
| 3 | `gamesv/src/network_reliability_p0_test.zig` | 22,278 / `ac5c2bd155850461398d1c81951b483131df36a8fff6276e5dd47e58910c2c2e` | 22,278 / 同左 | 是 |

- 新文件从历史补丁逐行还原后为 21,588 字节，SHA-256 `41545695…`，与当前工作树文件内容完全一致。

### 3.4 行尾差异澄清（未构成证据缺口）

初次核对时发现 `git show HEAD:<path>` 的字节数与历史 `before_bytes` 不同：

| 文件 | HEAD blob（LF，仓库存储） | 修改前工作区备份（CRLF） | 历史 before | 结论 |
|---|---|---|---|---|
| `Message.zig` | 5,407 B / SHA-256 `1dbdabafc0bbe33a91a54d854e10a5451ccbef57421e83beb2c9f1aac52d0c87`；blob `4a1267fb31c1ce49d581657305d21cdb4a0f850e` | 5,583 B / SHA-256 `51896096188d0620198d0122cd4255eb45c0b7a293cebe7eb2e9af1594950275` | 5,583 B / `51896096…` | 备份哈希与历史 before 一致；备份 CRLF→LF 后与 HEAD blob 逐字节相等 |
| `Connection.zig` | 27,363 B / SHA-256 `3ce8ac97d97565a77c9e01420e1a9c842cd551234a9eb14eb031e9ab3db51897`；blob `b8027d1260a8b1376b2d7b2402a717d80402b51e` | 28,057 B / SHA-256 `e6fc2a627be040830f052d3b3a86dc75987bae5f1604159300781603f6da70b4` | 28,057 B / `e6fc2a62…` | 备份哈希与历史 before 一致；备份 CRLF→LF 后与 HEAD blob 逐字节相等 |

原因：工作副本 `core.autocrlf=true`，HEAD blob 以 LF 存储，工作区检出/修改文件为 CRLF；历史 `before_sha256` 记录的是修改前 CRLF 工作区文件（即备份文件）。证据链完整闭合：

```
HEAD blob (LF) ──autocrlf 检出/备份──► 修改前工作区文件 (CRLF, sha=历史 before)
        │                                        │
        └── 与备份 CRLF→LF 后逐字节相等              ├── P0 修改后工作区文件 (CRLF, sha=历史 after=当前)
                                                     └── 历史补丁 / 当前补丁逐字节一致
```

不存在历史记录无法对应的缺口；`stage4b3-c0-p0-baseline-hashes.json` 已分别记录 HEAD blob（LF）与修改前备份（CRLF）两组字段及验证结果。

## 4. 基线补丁与哈希清单

| 交付物 | 路径 | 大小 | SHA-256 |
|---|---|---:|---|
| C0 基线补丁 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-baseline.patch` | 30,336 B | `4e5d615a3f72fd633689b9287e43fa19f8dea7c8d7b5bc5b22946aa631c99223` |
| C0 哈希清单 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-baseline-hashes.json` | 5,499 B | `ce31c85b678a9a630f65d3beee55c9c30557e8da3f721e30149c58d51e939a03` |

补丁内容验证：

- 仅含 3 个 P0 文件，未混入其他工作树修改：
  - `gamesv/src/network/Connection.zig`：+48 / -35
  - `gamesv/src/network/Message.zig`：+2 / -2
  - `gamesv/src/network_reliability_p0_test.zig`：+464 / -0（新文件 `new file mode 100644`）
- `git apply --check --reverse` 退出码 0（只读校验，未执行 apply），说明补丁与当前工作树完全匹配。
- 补丁 SHA-256 与历史 `stage4b3-p0-git-diff.patch` 相同，同时说明本次重新生成未引入任何偏差。
- 历史提交/修改前状态：两个修改文件旧 blob 为 `b8027d1…`、`4a1267f…`，与 `git rev-parse HEAD:<path>` 一致。

## 5. 构建验证

所有命令工作目录为 `E:/Zigrika-Work/zigrika`，Zig 0.16.0。完整日志：`E:/Zigrika-Work/reports/stage4b3-c0-build-log.txt`（2,304 B，SHA-256 `f4fc5ce3e5d78941eb7cfc6ba1572a0340a77df55fe3320f61994377b3850584`）。

| # | 命令 | 开始（+08:00） | 结束（+08:00） | 耗时 | 退出码 | 结果 |
|---|---|---|---|---:|---:|---|
| 1 | `zig.exe build` | 2026-12-25T21:46:18.515711 | 2026-12-25T21:46:19.283329 | 0.768 s | 0 | 成功，无 stdout/stderr |
| 2 | `zig.exe build --summary all` | 2026-12-25T21:46:23.355151 | 2026-12-25T21:46:24.052888 | 0.698 s | 0 | `Build Summary: 7/7 steps succeeded`（全部 cached） |
| 3 | `zig.exe build --cache-dir E:/Zigrika-Work/reports/c0-logs/c0-fresh-cache --global-cache-dir E:/Zigrika-Work/reports/c0-logs/c0-fresh-global --prefix E:/Zigrika-Work/reports/c0-logs/c0-fresh-out --summary all` | 2026-12-25T21:47:09.010059 | 2026-12-25T21:48:40.286428 | 91.276 s | 0 | `Build Summary: 7/7 steps succeeded`；install success；cfgsv/loginsv/gamesv 均 `Debug native success`（各 58s） |

说明：

- 默认 `zig build` 命中已有缓存（7/7 cached：install + `zigrika-cfgsv`、`zigrika-loginsv`、`zigrika-gamesv`）。为排除“仅命中旧缓存”的疑虑，额外执行了隔离缓存的全量编译：使用 `reports/c0-logs/` 下独立的 cache/global-cache/prefix，不清理也不改动工作副本 `.zig-cache/` 与 `zig-out/`，未修改任何源码；三个程序均从源码重新编译成功。
- 隔离输出产物（`E:/Zigrika-Work/reports/c0-logs/c0-fresh-out/bin/`）：

| 产物 | 字节 | SHA-256 |
|---|---:|---|
| `zigrika-cfgsv.exe` | 2,066,432 | `020521096484fbf50eb943983127e591138ea2e8f036dce16e874a2b378e2ebd` |
| `zigrika-gamesv.exe` | 19,624,960 | `3ce5f37f36ba68622581a3df9af012f5666d0aaaecfd960111cc04fe41a3dfec` |
| `zigrika-loginsv.exe` | 2,673,664 | `a689495f10bb0f47963acd1af125a614e6ed9dc9b55e84c8de97c9da38d0bd47` |

- 构建未修改源码/配置；`build.zig` 无 test step（见 §6）。未启动任何服务；`install` 默认 step 不运行 `run-*`/`serve-all`。
- 构建失败时不得自行修复：本次无失败，未修改任何代码。

## 6. P0 专项测试

### 6.1 测试入口确认

- `build.zig` 未定义 test step；`zig build --help` 列出的步骤仅有：`install (default)`、`uninstall`、`run-cfgsv`、`run-loginsv`、`run-gamesv`、`serve-all`、`clear-all`。因此 `zig build test` 不存在、未执行。
- `gamesv/src/` 下现有测试根共 5 个：`network_reliability_p0_test.zig`（P0 专项）、`session_supervisor_test.zig`、`central_transport_test.zig`、`kcp_transport_test.zig`、`buff_timer_scheduler_test.zig`。
- 按前一阶段 P0 报告已记录的入口，直接调用 `zig test`（不经过服务端进程，不会启动 cfgsv/loginsv/gamesv 监听）：

```
"E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe" test --dep common --dep proto ^
  -Mroot=gamesv/src/network_reliability_p0_test.zig ^
  -Mcommon=common/src/root.zig -Mproto=proto/src/root.zig
```

### 6.2 执行结果

| 项目 | 值 |
|---|---|
| 命令 | `"E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe" test --dep common --dep proto -Mroot=gamesv/src/network_reliability_p0_test.zig -Mcommon=common/src/root.zig -Mproto=proto/src/root.zig` |
| 开始 / 结束（+08:00） | 2026-12-25T21:46:24.277010 / 2026-12-25T21:46:24.748666 |
| 耗时 | 0.472 s |
| 退出码 | 0 |
| 实际执行 / 通过 / 失败 / 跳过 | **76 / 76 / 0 / 0** |
| 测试运行器末行 | `All 76 tests passed.` |
| 新增 P0 用例 | 要求 20（A-T1～A-T6、B-T1～B-T6、C-T1～C-T8），日志中检出 20，OK 20，缺失 0 |
| 完整日志 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-tests-log.txt`（7,687 B，SHA-256 `e5994dfc3150a088ab7dc0b43bb11b6107944c87061d4b0da258a1e1b92f9031`） |

与历史报告对照：前一阶段记录 P0 测试根 76/76、新增 20 项全部通过；本次实测 76/76、20/20，**一致**。日志中无 FAIL、无 error、无 skip。

### 6.3 A-T1～C-T8 逐项结果（日志行逐条核验）

| 用例 | 组 | 测试名称（日志） | 结果 |
|---|---|---|---|
| A-T1 | P0-1 | protobuf encode allocation failure is not swallowed | PASS |
| A-T2 | P0-1 | encryption scratch buffer OOM returns OutOfMemory | PASS |
| A-T3 | P0-1 | encryption write allocation failure returns error | PASS |
| A-T4 | P0-1 | finalize-stage output growth failure returns error | PASS |
| A-T5 | P0-1 | every allocation failure returns an error without leaks | PASS |
| A-T6 | P0-1 | encoded encrypted frame remains protocol compatible | PASS |
| B-T1 | P0-2 | production Connection requires a non-optional handle | PASS |
| B-T2 | P0-2 | gameplay state binds and sends through the provided handle | PASS |
| B-T3 | P0-2 | send after handle close is rejected | PASS |
| B-T4 | P0-2 | gameplay connection does not own or outlive the handle | PASS |
| B-T5 | P0-2 | independent handles do not share close state | PASS |
| B-T6 | P0-2 | test fixture initializes explicit close state | PASS |
| C-T1 | P0-3 | putOne Closed fails closed and records send_failed | PASS |
| C-T2 | P0-3 | putOne Canceled closes an active handle | PASS |
| C-T3 | P0-3 | closing handle wakes blocked producer and keeps first reason | PASS |
| C-T4 | P0-3 | queued frame persists after immediate close without new sends | PASS |
| C-T5 | P0-3 | frame taken by transport is unaffected by later close | PASS |
| C-T6 | P0-3 | death response encode failure rejects later EntityRemoveNotify | PASS |
| C-T7 | P0-3 | first close reason is never overwritten | PASS |
| C-T8 | P0-3 | failure on player A does not close player B | PASS |

## 7. 回归测试（含此前报告各回归根核验）

命令模式均为 `"E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe" test --dep common --dep proto -Mroot=<root> -Mcommon=common/src/root.zig -Mproto=proto/src/root.zig`，工作目录 `E:/Zigrika-Work/zigrika`。汇总见 `stage4b3-c0-regression-results.json`（13,755 B，SHA-256 `0b189eaa73d95979ba77dde4605e3884a1e46ed0490e7282e5477352093e1b95`）与完整原始日志 `stage4b3-c0-regression-tests-log.txt`（17,154 B，SHA-256 `53bd8b79a5b93c1e306311e554f46194c02c5eacea5156ce403081e0e4d8dce0`）；各根独立 stdout/stderr 日志位于 `reports/c0-logs/regression_*.{stdout,stderr}.log`。

| 测试根 | 开始 / 结束（+08:00） | 耗时 | 执行 | 通过 | 失败 | 退出码 | 历史报告值 | 对照 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `gamesv/src/session_supervisor_test.zig` | 21:46:29.166998 / 21:46:29.659163 | 0.492 s | 61 | 61 | 0 | 0 | 61 | 一致 |
| `gamesv/src/central_transport_test.zig` | 21:46:29.886564 / 21:46:30.365863 | 0.479 s | 8 | 8 | 0 | 0 | 8 | 一致 |
| `gamesv/src/kcp_transport_test.zig` | 21:46:30.595033 / 21:46:31.059727 | 0.465 s | 21 | 21 | 0 | 0 | 21 | 一致 |
| `gamesv/src/buff_timer_scheduler_test.zig` | 21:46:31.332135 / 21:46:32.021964 | 0.690 s | 72 | 72 | 0 | 0 | 72 | 一致 |
| **回归小计** | — | 2.126 s | **162** | **162** | **0** | 0 | 162 | 一致 |
| P0 专项根 `gamesv/src/network_reliability_p0_test.zig` | 21:46:24.277010 / 21:46:24.748666 | 0.472 s | 76 | 76 | 0 | 0 | 76 | 一致 |
| **合计（5 个根）** | — | 2.598 s | **238** | **238** | **0** | 0 | 238 | 一致 |

说明：

- 每个根末行分别为 `All 61 tests passed.`、`All 8 tests passed.`、`All 21 tests passed.`、`All 72 tests passed.`、`All 76 tests passed.`；均退出码 0，无 FAIL/error。
- 多个测试根共享被导入模块，因此同一底层测试可能在多个根重复出现（与上一阶段说明一致）；以上为各根运行器计数，合计 238 含重叠，不代表 238 个唯一测试函数。
- `kcp_transport_test.zig` 第 20 项（`ikcp` 默认测试）的 `OK` 打印在下一行（其内部输出），运行器计数为 21/21，末行 `All 21 tests passed.`；非跳过或失败。
- **未执行**任何会启动 cfgsv/loginsv/gamesv 监听进程的集成测试；未启动客户端/Helios/KRSDK。

## 8. 格式检查（`zig fmt --check`）

| 被检查文件 | 退出码 | 输出 | 分类 |
|---|---:|---|---|
| `gamesv/src/network_reliability_p0_test.zig`（当前） | 0 | 无 | PASS |
| `gamesv/src/network/Message.zig`（当前） | 1 | 列出该文件路径 | 基线既有不匹配（非本次引入） |
| `gamesv/src/network/Connection.zig`（当前） | 1 | 列出该文件路径 | 基线既有不匹配（非本次引入） |
| 修改前备份 `Message.zig`（基线对照） | 1 | 列出该文件路径 | 与当前同样返回 1 |
| 修改前备份 `Connection.zig`（基线对照） | 1 | 列出该文件路径 | 与当前同样返回 1 |

与前一阶段报告比较：**结果一致**。上一阶段已记录“新测试文件 `zig fmt --check` 退出码 0；`Message.zig`/`Connection.zig` 在当前 Zig 0.16 formatter 下基线即返回 1，修改前备份副本同样返回 1，为避免无关全文件重排未做格式化，修改 hunk 遵循现有风格”。本次独立复核再次确认两文件在修改前基线即不通过格式检查，**不属于 C0 引入的回归，不列为失败项**；未对任何源码执行格式化或重排。

## 9. 执行前后状态对比

完整对比文档：`E:/Zigrika-Work/reports/stage4b3-c0-git-state-before-after.md`（3,229 B，SHA-256 `317dd9174a52bc23c8dc771eb94c34958922c47bbb0971a5ddc81278a81660e5`）；机器可读对比：`c0-logs/pre_post_compare.json`。

| 项目 | 执行前（21:44:58） | 执行后（21:48:47） | 对比 |
|---|---|---|---|
| Git HEAD | `2f94ef5af65d4e8b3b09ab372d0bf576829cda81` | 同左 | 一致 |
| 分支 | `master` | `master` | 一致 |
| `git status --short` | 3 项（M Connection、M Message、?? test） | 同左 | 一致 |
| 完整 diff SHA-256 | `42a8cbabbafd962ec769099ae723b62bc2efd696a9d938e0319094d84c6d06cc` | 同左 | 一致 |
| 三 P0 文件 SHA-256 | 见 §1/§3.2 | 逐项相同 | 一致 |
| 源码/配置清单（排除 assets/.git/缓存） | 379 个文件 | 379 个文件 | 新增 0、删除 0、修改 0 |
| `state/` | 53 个文件 / 66,716 字节 | 同左 | 新增 0、删除 0、修改 0 |
| `assets/` 统计 | 1,914 个文件 / 782,631,018 字节 | 同左 | 一致 |
| 相关进程 | 0 | 0 | 前后均为 0 |

说明：允许的 `zig build` 仅使用/可能触及被 `.gitignore` 忽略的 `zig-out/`、`.zig-cache/`；本次默认缓存命中，未删除或清理任何缓存/临时文件；隔离验证构建产物全部位于 `E:/Zigrika-Work/reports/c0-logs/` 下。未执行任何 Git 写操作，因此工作树修改与未跟踪测试文件均原样保留。

## 10. 证据分类、失败项与未验证事项

### 10.1 历史证据（本次仅比对/引用，不声称本次重新执行）

- `stage4b3-p0-implementation-report.md`：P0-1～P0-4 实施记录、修改前后哈希、20 项测试与 76/76、61/8/21/72 的历史结果。
- `stage4b3-p0-test-results.json`：A-T1～C-T8 历史逐项记录。
- `stage4b3-p0-file-hashes.json`：修改前后哈希清单。
- `stage4b3-p0-git-diff.patch`：历史补丁（本次实测与现场重生成补丁逐字节相同）。
- `E:/Zigrika-Work/backups/stage4b3-p0-pre-20261224-231010`：修改前备份（本次实测 SHA-256 与历史 before 一致，CRLF→LF 后与 HEAD blob 一致）。

### 10.2 本次实际执行结果

- Git 状态与完整 diff 前后核验（HEAD、分支、status、diff SHA、无额外改动）。
- 三文件 SHA-256 现场计算及与历史/补丁/备份交叉核验（含行尾证据链）。
- 基线补丁现场重新生成（与历史补丁 30,336 B 完全相同）；哈希清单生成。
- `zig build`（默认，退出码 0）、`zig build --summary all`（7/7 cached）、隔离缓存全量 `zig build`（7/7 success，三个 exe 重新编译，退出码 0）。
- P0 专项测试 76/76（20/20 个 A/B/C 用例逐项 OK，退出码 0）。
- 4 个回归根 61/61、8/8、21/21、72/72（均退出码 0）。
- `zig fmt --check` 5 次调用（3 个当前文件 + 2 个基线备份）。
- 前后快照、源码/配置/state/assets/进程对比。

### 10.3 失败项目

- **构建失败：无。测试失败：无。被阻塞项：无。**
- 非零退出项（已分类为基线既有条件，不计为失败）：`zig fmt --check` 对 `Message.zig`、`Connection.zig` 返回 1；其修改前备份同样返回 1，与历史报告一致，未执行格式化。

### 10.4 未验证事项

- 真实客户端/服务端联调、登录、进场景、战斗、网络送达与持久化运行行为（C0 禁止启动监听与客户端，未执行）。
- cfgsv/loginsv/gamesv 运行时行为（未启动）。
- 客户端 3.8.2、launcher、Helios、KRSDK、3.8.5 隔离相关行为（未触碰）。
- `zig build test`：`build.zig` 不存在该 step，不适用。
- Release/其他优化模式、非 Windows 目标（仅验证默认 Debug native 构建）。
- Git 提交、推送、C1 及后续阶段（未授权，未执行）。

## 11. C0 停止条件核对

| 停止条件 | 状态 | 证据 |
|---|---|---|
| 固定 HEAD 有充分证据 | PASS | 执行前后 `git rev-parse HEAD` = `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`；status 仅 3 个 P0 路径；diff SHA 前后一致 |
| 三个 P0 文件哈希有充分证据 | PASS | 当前 SHA-256 与 `stage4b3-p0-file-hashes.json` 三个 after 值全部匹配；HEAD blob/修改前备份链路闭合；执行前后哈希不变 |
| 构建有充分证据 | PASS | 默认 `zig build` 退出码 0、7/7 cached；隔离缓存全量构建 7/7 success，3 个 exe 重新编译；日志 `stage4b3-c0-build-log.txt` |
| P0 专项测试有充分证据 | PASS | 76/76 passed，退出码 0；A-T1～A-T6、B-T1～B-T6、C-T1～C-T8 共 20/20 OK；原始日志 `stage4b3-c0-p0-tests-log.txt` |
| 回归测试有充分证据 | PASS | 4 个根 61/61、8/8、21/21、72/72，均退出码 0；与历史报告计数一致；结果 JSON 与原始日志已保存 |
| 只读边界/保护要求 | PASS | 源码/配置/state/assets/进程前后无变化；无 Git 写操作；无服务/客户端启动；无联网下载；未清理缓存 |

**C0 判定：PASS。** 已满足“固定 HEAD、三个 P0 文件哈希、构建、专项测试和回归测试均有充分证据”的停止条件。

## 12. 交付物清单

| # | 交付物 | 路径 | 大小 | SHA-256 |
|---|---|---|---:|---|
| 1 | C0 基线报告（Markdown，本文件） | `E:/Zigrika-Work/reports/stage4b3-c0-baseline-report.md` | 见最终汇报 | 见最终汇报 |
| 2 | C0 基线报告（JSON） | `E:/Zigrika-Work/reports/stage4b3-c0-baseline-report.json` | 见最终汇报 | 见最终汇报 |
| 3 | C0 基线补丁 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-baseline.patch` | 30,336 B | `4e5d615a3f72fd633689b9287e43fa19f8dea7c8d7b5bc5b22946aa631c99223` |
| 4 | C0 哈希清单 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-baseline-hashes.json` | 5,499 B | `ce31c85b678a9a630f65d3beee55c9c30557e8da3f721e30149c58d51e939a03` |
| 5 | 完整构建日志 | `E:/Zigrika-Work/reports/stage4b3-c0-build-log.txt` | 2,304 B | `f4fc5ce3e5d78941eb7cfc6ba1572a0340a77df55fe3320f61994377b3850584` |
| 6 | 完整专项测试日志 | `E:/Zigrika-Work/reports/stage4b3-c0-p0-tests-log.txt` | 7,687 B | `e5994dfc3150a088ab7dc0b43bb11b6107944c87061d4b0da258a1e1b92f9031` |
| 7 | 回归测试结果（JSON） | `E:/Zigrika-Work/reports/stage4b3-c0-regression-results.json` | 13,755 B | `0b189eaa73d95979ba77dde4605e3884a1e46ed0490e7282e5477352093e1b95` |
| 7b | 回归测试完整原始日志 | `E:/Zigrika-Work/reports/stage4b3-c0-regression-tests-log.txt` | 17,154 B | `53bd8b79a5b93c1e306311e554f46194c02c5eacea5156ce403081e0e4d8dce0` |
| 8 | 执行前后 Git 状态对比 | `E:/Zigrika-Work/reports/stage4b3-c0-git-state-before-after.md` | 3,229 B | `317dd9174a52bc23c8dc771eb94c34958922c47bbb0971a5ddc81278a81660e5` |

辅助证据目录 `E:/Zigrika-Work/reports/c0-logs/`（非工作副本，均为本次 C0 只读/验证产物）：

- `evidence-check.json`（3,563 B，`64c82031…`）：三文件/补丁/新文件内容的三重比对结果。
- `pre-snapshot.json`（81,183 B，`efca641b…`）与 `post-snapshot.json`（81,184 B，`621eac74…`）：前后 Git/源码清单/state/assets/进程快照。
- `pre-git-diff.patch` 与 `post-git-diff.patch`（均 8,058 B，`42a8cbab…`）：执行前后完整 tracked diff。
- `pre-git-status.txt` 与 `post-git-status.txt`（均 `1f13e40b…`）：执行前后 `git status --short`。
- `pre_post_compare.json`、`p0_test_breakdown.json`、`p0_cases.json`、`steps_summary.json`：机器可读对比与逐项统计。
- `*.result.json` / `*.stdout.log` / `*.stderr.log`：每条构建、测试、格式检查命令的退出码、时间、完整 stdout/stderr；`timeline.jsonl` 为执行顺序时间线。
- `c0-fresh-cache/`、`c0-fresh-global/`、`c0-fresh-out/`：隔离缓存全量构建的缓存与输出（不触碰工作副本缓存与源码）。

## 13. 后续

C0 已完成并立即停止。等待 ChatGPT 复核与本用户下一次明确授权。**未执行 `git commit`；未开始 C1；未修改任何源码、配置、测试、state；未开始任何 P1R-4 设计实现。**
