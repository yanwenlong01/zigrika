# Stage 4B-3-C1-R1 实施报告：FileSystem 锁与缓存一致性修复

- 阶段：4B-3-C1-R1（仅修复独立审查发现的 R1-01/R1-02/R1-03，不含 C2、不含客户端联调或战斗测试）
- 工作副本：`E:/Zigrika-Work/zigrika`
- 原始源码：`D:/Zigrika`（严禁修改，本阶段未触碰）
- 固定 HEAD / 分支：`2f94ef5af65d4e8b3b09ab372d0bf576829cda81` / `master`（执行前后一致）
- Zig：`0.16.0`（`E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe`）
- 执行窗口：`2026-12-25T22:35:48.192937+08:00`（前快照）至 `2026-12-25T22:49:25.379203+08:00`（后快照）
- 本报告判定：**PASS（自检结论，待独立审查）**

> 证据分类约定：每项结论标注 **【已执行通过】**、**【仅静态检查】**、**【设计推断】**、**【尚未验证】** 或 **【失败后已修复】**。

---

## 1. 授权范围与边界

- 仅基于已完成 C1 补丁修复 ChatGPT 独立审查发现的三个问题及其直接关联测试；未重做 C1，未进入 C2。
- 实际修改文件：`common/src/FileSystem.zig`、`common/src/filesystem_c1_test.zig`。授权允许但未修改：`gamesv/src/logic/Scene.zig`、`gamesv/src/logic/handlers/scene.zig`。
- 未修改三 P0 受保护文件、D:/Zigrika、客户端文件、state 数据、代理/hosts/防火墙/VM/网卡/注册表。
- 未联网下载或更新依赖；未启动游戏客户端/Helios/KRSDK/Launcher；未启动 cfgsv/loginsv/gamesv 监听进程；未执行 clear-all；未 commit/push/切换分支；未开始 C2。
- 写入位置仅：工作副本两个文件、`E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/`、`E:/Zigrika-Work/reports/` 与 `reports/c1R1-logs/` 及隔离构建目录。

## 2. 执行前保护与基线核验

**【已执行通过】**

- 修改前备份：`E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/files/` 保存 C1 版本两文件，`backup-manifest.json` 记录路径、大小、SHA-256（备份与原文件一致）：
  - `common/src/FileSystem.zig`（C1 基线）：28212 B，`2aa0d723e857d7d5264c5e8ad805fae41913fa83a04227e912c6bea63d685c21`
  - `common/src/filesystem_c1_test.zig`（C1 基线）：45884 B，`78373531280d2a02f65df076ce87306af1dc33e19ff1006a97ee11d5fa10124c`
- 报告目录副本：`stage4b3-c1R1-prechange-backup-hashes.json`。
- 前快照 `c1R1-logs/pre-snapshot.json`：HEAD 正确、分支 master、源码 381 文件、state 53 文件、进程 0；三 P0 哈希与 C0/C1 既定值一致。

## 3. 三个问题的修复内容（逐项）

### 3.1 R1-01 消除 `map_lock` 与文件锁死锁

**【已执行通过】+【仅静态检查】**

- 对象拆分：`FileEntry` 只承载缓存内容与引用计数（`*FileEntry` 堆分配，`refs` = map 1 + 每个 lease 1，`detached` 原子标记）；新增独立每路径锁记录 `PathLock`（`path`、`mutex: Io.Mutex`、`refs`、`active_lease_id`、`owner_thread`）。
- 锁顺序（全文件审查）：**`PathLock.mutex` → `io_lock` → `map_lock`**。
  - `PathLock.mutex` 只在 `lockFile` 获取，且在获取 `io_lock` / `map_lock` 之前完成；任何代码都不会在持有 `io_lock` 或 `map_lock` 时等待 `PathLock.mutex`。
  - `lockFile` 主路径：`acquirePathLock`（短 `map_lock`，仅查表/建记录）→ 同线程重入检查（返回 `error.FileLockReentrant`）→ `path_lock.mutex.lock(io)` → `io_lock.lock` → 缓存快照/建条目/刷新 → `map_lock` 注册 lease；期间 `map_lock` 只用于短临界区。
  - `readFile`/`writeFile`/`deleteFile`/`deleteTree` 只取 `io_lock`，随后只取短 `map_lock`；它们从不获取 `PathLock.mutex`，因此持锁者（FileLock holder）在持锁期间调用它们不会被等待同一路径锁的线程阻塞。
  - 磁盘 IO（stat/open/read/write/delete）全部在 `io_lock` 下、`map_lock` 之外执行；`map_lock` 下不做任何磁盘 IO。
  - `FileLock.unlock`：先在 `map_lock` 下从 `active_leases(lease_id → *PathLock)` 解析 lease；随后先 `releaseEntryRef(entry)` 释放 lease 引用，再 `path_lock.mutex.unlock`，最后 `releasePathLockRef`；保证下一个持锁者看到最新 refs；若带 `replace_with`，在释放后调用 `writeFile`（不持路径锁）。
  - `PathLock` refs = 表查找 + 每个等待者/活动 lease；`releasePathLockRef` 在最后一个 ref 时断言 `active_lease_id==0` 后从表移除并释放；`deinit` 断言 `path_locks`/`active_leases` 空。
- 生命周期与竞争：每个 `FileEntry` 仅在 `detached && refs==0` 时销毁（`releaseEntryRef` 在 `prev==1` 时断言 `detached` 后 `destroyEntry`），保证活动 lease 使用中的 Entry 不会被释放；重复 `unlock`/stale `FileLock` 通过 `active_leases` 注册表在解引用任何指针前返回 `error.LockAlreadyReleased`（不依赖悬空内存）；`io_lock` 串行化所有缓存/磁盘状态转换，`map_lock` 下所有转换均为内存操作。

### 3.2 R1-02 `writeFile` 失败后的缓存一致性

**【已执行通过】+【仅静态检查】**

- 分阶段实现：先在 `map_lock` 下预分配所有缓存结构（新内容 dup、所需 entry、必要时 `ensureUnusedCapacity`），释放 `map_lock` 后再写盘（`createDirPath` → 可测试钩子 → `createFile` → `writeStreamingAll`）。
- 磁盘写失败（包括 `createFile` 截断旧文件后失败、部分写入后失败）：在 `map_lock` 下**无条件 detach 该路径现有缓存条目**（`detachEntryLocked` 为纯内存释放引用，不分配内存，不依赖 mtime 变化，不会因 OOM 无法完成）；预分配资源由 defer 释放。之后 `readFile` 不可能命中旧缓存，必须回读磁盘。
- 磁盘写成功：读磁盘 mtime 后在 `map_lock` 下发布缓存——有活动 lease 时 detach 旧 entry 并挂入预建 fresh entry（旧内容由 lease 保活），无 lease 时原位替换内容与 mtime；未命中路径挂入预建 pending entry。`cache_update_fail` 注入时 detach 现有条目并返回 OOM。
- 未采用 sleep/延迟重试/提高时间精度；失效是确定性的。

### 3.3 R1-03 `lockFile` 错误路径

**【已执行通过】+【仅静态检查】**

- `path_ref_owned` defer 守卫 `PathLock` 引用（覆盖 `return null` 等非 error 退出）；`mutex_held` defer 解锁路径锁；`io_lock` defer 解锁。
- `created_entry` 记录本次新建并插入 map 的条目；非成功退出时 defer 在 `map_lock` 下若该条目仍映射且未 detach 则 `detachEntryLocked`，随后释放引用并销毁。
- `lock_fail` 注入点移到缓存条目创建之后（`before_lock_refresh` 之前），用于验证“新建缓存条目后锁失败”的清理。
- 覆盖失败路径：路径校验失败、重入拒绝、路径锁获取取消、`io_lock` 获取取消、初次 stat 返回缺失（`return null`）、读盘失败、`lock_fail`、刷新 stat 报错/文件消失、刷新读盘失败/消失、`storeContentLocked` OOM、`active_leases.ensureUnusedCapacity` OOM。
- `lockFile` 刷新发现文件 mtime 变化时通过 `storeContentLocked` 更新缓存（有 activity lease 时替换 entry），若返回的 `stored != entry` 同步更新 `created_entry` 以便失败时清理正确对象。

## 4. 测试：新增、修改与覆盖矩阵

新增 16 个 R1 用例（`R1-T01`..`R1-T16`），总数从 C1 的 33 增至 49；未删除任何已有 C1 测试。

### 4.1 同步机制（不使用 sleep 碰运气）**【已执行通过】**

- `PathWaitSignal`：测试钩子在 `.path_lock_wait_begin` post 信号量，主线程 `wait` 确认等待者已到达且阻塞在路径锁之前、不持有 `map_lock`。
- `BlockingWriteHook`：在 `.before_write_disk` post 并阻塞写者，主线程检查 `map_lock` 可用性。
- `DeleteOnLockRefreshHook`：在 `.before_lock_refresh` 从磁盘删除目标文件，精确模拟“锁获取期间文件消失”。
- `R1MixedCtx` + `Io.Semaphore` 起跑屏障：4 线程同时开始混合 lock/read/write。
- `C1-F07`：原有 `Io.sleep(io, 30ms)` 同步移除，改为 `PathWaitSignal` 事件同步；旧断言“writer 阻塞在 map_lock 上被取消”编码了有死锁隐患的旧设计，更新为“等待者不持 map_lock，writer 可完成”。

### 4.2 用例矩阵

| 用例 | 覆盖问题 | 验证内容 | 结果 |
| --- | --- | --- | --- |
| `R1-T01` | R1-01 | B 持 FileLock，A 等同一路径锁；B 执行 readFile 必须完成（钩子事件同步） | **PASS** |
| `R1-T02` | R1-01 | B 持 FileLock，A 等待；B 执行 writeFile 必须完成 | **PASS** |
| `R1-T03` | R1-01 | B 持 FileLock，A 等待；B 执行 deleteFile 完成，随后等待者 lockFile 得 null | **PASS** |
| `R1-T04` | R1-01/03 | 多线程（4×15 次）对同路径并发 lockFile/readFile/writeFile，计数与内容一致 | **PASS** |
| `R1-T05` | R1-01/03 | 持 FileLock 期间 deleteTree：entry detach 不销毁，unlock 后恰好销毁一次 | **PASS** |
| `R1-T06` | R1-01/03 | 并发锁获取、取消、删除与重建交错（同步屏障，取消后无 lease 泄漏） | **PASS** |
| `R1-T07` | R1-02 | 写失败（截断+1 字节）后缓存已删除，后续读取返回磁盘部分内容而非旧缓存 | **PASS** |
| `R1-T08` | R1-02 | 写失败且人为还原 mtime 与旧缓存相同，仍识别失效并返回磁盘新内容 | **PASS** |
| `R1-T09` | R1-02 | 写成功后盘与缓存一致，后续读命中新内容 | **PASS** |
| `R1-T10` | R1-02 | 活动 lease 下缓存更新失败：map 中无旧条目，lease 内容保持旧值，无泄漏 | **PASS** |
| `R1-T11` | R1-02 | deleteFile 失败保留缓存；deleteTree 失败清空缓存且盘可重读（明确契约） | **PASS** |
| `R1-T12` | R1-03 | 新建缓存条目后注入锁失败：cacheCount=0、pathLockCount=0、created==destroyed==1 | **PASS** |
| `R1-T13` | R1-03 | 文件锁获取期间文件消失（fresh 与 cached 两子场景）：返回 null，锁与引用全释放 | **PASS** |
| `R1-T14` | R1-03 | 重复 unlock（含带 replace_with 的复制 FileLock）：返回 LockAlreadyReleased、不写盘、计数不变 | **PASS** |
| `R1-T15` | R1-03 | detach 后最后一个 lease 释放时 Entry 恰好销毁一次 | **PASS** |
| `R1-T16` | R1-01 | 磁盘写被钩子阻塞期间 map_lock 可用（诊断调用成功返回） | **PASS** |

既有 C1 测试的修改：`C1-F07` 改为事件同步并更新断言（见 4.1）；`C1-F06` 的 OOM 分配失败扫描由 8 个点扩展到 14 个点并新增失败后 `debugCacheCount()==0`、`debugPathLockCount()==0`、`created==destroyed` 断言（覆盖 `lockFile` 新建条目后 OOM 清理）。其余 C1 测试未改动。

## 5. 测试与构建结果

### 5.1 测试组（全部最终代码状态）**【已执行通过】**

| 测试组 | 期望 | 实际 | 退出码 | 日志 |
| --- | --- | --- | --- | --- |
| c1r1_unit_filesystem | 49 | 49 | 0 | `c1r1_unit_filesystem.stderr.log` |
| c1r1_integration_gamesv | 17 | 17 | 0 | `c1r1_integration_gamesv.stderr.log` |
| c0_p0_reliability | 76 | 76 | 0 | `c1r1_c0_p0_reliability.stderr.log` |
| regression_session_supervisor | 61 | 61 | 0 | `regression_session_supervisor.stderr.log` |
| regression_central_transport | 8 | 8 | 0 | `regression_central_transport.stderr.log` |
| regression_kcp_transport | 21 | 21 | 0 | `regression_kcp_transport.stderr.log` |
| regression_buff_timer_scheduler | 72 | 72 | 0 | `regression_buff_timer_scheduler.stderr.log` |

### 5.2 并发/新测试重复运行 **【已执行通过】**

- 总计 25 次，全部通过（all_passed=True）：
  - `--test-filter R1-T`（16 个 R1 用例）：10 次，每次 16/16 通过。
  - `--test-filter C1-F07`：10 次，每次 1/1 通过。
  - 完整 49 用例：5 次，每次 49/49 通过。
- 记录文件：`c1R1-logs/repeat-runs.json`；每次原始输出：`c1R1-logs/repeat-<group>-NN.log`。

### 5.3 构建 **【已执行通过】**

- 普通 `zig build`：exit=0，耗时 60.215s，
- `zig build --summary all`：exit=0，耗时 0.685s，Build Summary: 7/7 steps succeeded
- 隔离缓存完整构建（空 cache/global-cache，输出到 c1r1-fresh-out）：exit=0，耗时 75.186s，Build Summary: 7/7 steps succeeded
  - 隔离构建输出：3 个可执行均从空缓存真实重新编译（`compile exe ... success 57s`），未用缓存命中冒充构建。

### 5.4 格式检查 **【已执行通过】**

- `common/src/FileSystem.zig`（工作树 CRLF）：`zig fmt --check` exit 1；C1 基线备份（同为 CRLF）也 exit 1；两者 LF 归一化副本均 exit 0 → 失败仅由仓库 CRLF 行尾导致，R1 未引入格式漂移。
- `common/src/filesystem_c1_test.zig`（LF）：`zig fmt --check` exit 0；C1 基线备份（LF）exit 0。
- 未修改的 `Scene.zig`、`handlers/scene.zig`（CRLF）exit 1 与基线一致；`filesystem_c1_integration_test.zig` exit 0。

## 6. 实现期间的失败与修正（如实记录）

- **R1-FIX-1**（fixed during implementation; C1-F07/R1-T13 passed afterwards）：lockFile path_lock ref defer — errdefer 只在 error 返回时触发，而 lockFile 在文件缺失时 return null（非 error），会泄漏 PathLock 引用并触发 deinit 断言失败。改为 var path_ref_owned = true; defer if (path_ref_owned) fs.releasePathLockRef(path_lock); 成功前置 false。
- **R1-FIX-2**（updated test, no C1 coverage deleted; 10x repeat passed）：C1-F07 同步方式与断言更新 — 原测试依赖 Io.sleep(io, 30ms) 同步竞态，且断言 writer 阻塞在 map_lock 上被取消——该断言编码了有死锁隐患的旧锁设计。R1 要求不允许仅靠 sleep，且新锁序下等待者不持 map_lock。改为 PathWaitSignal 钩子事件同步，断言 writer 可完成而等待者保持阻塞，并保留取消等待路径覆盖。
- **R1-FIX-3**（fixed; R1-T08 passed）：R1-T08 mtime 还原 API — 初始用 Io.Dir.setTimestamps 在 Zig 0.16 Windows 上触发 @panic("TODO implement dirSetTimestamps windows")；改用 root.tmp.dir.openFile(..., .{ .mode = .read_write }) 得到的 Io.File.setTimestamps（Windows 已实现 NtSetInformationFile）还原 modify_timestamp，access_timestamp 保持 unchanged。
- **R1-FIX-4**（implemented; R1-T14/R1-T15 passed）：重复 unlock 与 PathLock 生命周期设计 — 最初通过 retired_path_locks 永久保留已释放的 PathLock 以避免 stale FileLock 的 unlock 解引用已释放内存，但这会让 PathLock 泄漏。改为 active_leases 注册表（lease_id -> *PathLock，map_lock 保护）：unlock 先在注册表查找 lease_id，找不到立即返回 error.LockAlreadyReleased，不触碰任何 Entry/PathLock 指针，因此 PathLock 可在最后一个 ref 释放时安全销毁，deinit 以 path_locks/active_leases 为空断言校验。
- **R1-FIX-5**（implemented; R1-T12/C1-F06 passed）：lock_fail 注入点后移 — C1 的 lock_fail 在函数入口检查，无法验证“新建缓存条目后锁获取失败”的清理路径。R1 移到缓存条目创建之后（before_lock_refresh 之前），由 defer 清理新条目；R1-T12 验证 cache 与 path lock 全部清零，C1-F06 OOM 扫描也加入对应断言。

> 正式日志化运行中未出现失败：所有 49+17+76+61+8+21+72 用例、3 次构建、格式检查与 25 次重复运行均按预期结束。

## 7. 必须明确回答的 8 个问题

### 1. 是否彻底消除了 `map_lock` 与文件锁的死锁条件？

**答案：是（在本次修改范围内）。**

PathLock.mutex 只在 lockFile 中获取，且在获取 io_lock / map_lock 之前完成；任何函数都不会在持有 io_lock 或 map_lock 时等待 PathLock.mutex。原先 FileLock 持有期间调用 readFile/writeFile/deleteFile 会阻塞的原因是写/读路径也会进入同一把锁/共享锁；现在 holder 的 readFile/writeFile/deleteFile 只取 io_lock（不取 PathLock.mutex），等待者阻塞在 PathLock.mutex 上且不持有 io_lock/map_lock，因此 holder 可完成操作并最终 unlock，等待者随后前进。R1-T01/T02/T03 验证 readFile/writeFile/deleteFile 在等待者存在时完成；R1-T04/T06 验证多线程与取消/删除交错；R1-T16 验证磁盘 IO 期间 map_lock 可用。

证据：R1-T01, R1-T02, R1-T03, R1-T04, R1-T06, R1-T16, C1-F07(updated)。

### 2. 是否所有磁盘 IO 都避免了不必要的全局锁持有？

**答案：是。所有磁盘 IO 只持有 io_lock，不持有 map_lock；map_lock 仅用于短小的内存元数据临界区。**

readFile/writeFile/deleteFile/deleteTree/lockFile 的磁盘 stat/open/read/write/delete 均在 io_lock 下、map_lock 之外完成。io_lock 是串行化磁盘与缓存一致性转换所必需的全局锁；没有在持有 map_lock 时做任何磁盘 IO。R1-T16 用 before_write_disk 钩子阻塞写者，期间 debugCacheCount 等需要 map_lock 的诊断调用成功返回，直接证明 map_lock 未被磁盘 IO 持有。

证据：R1-T16, code inspection of readFile/writeFile/deleteFile/deleteTree/lockFile/makeDirAndWriteFile/statFileMtimeNs/readEntireFileAlloc。

### 3. FileEntry 是否可能在仍被使用时销毁？

**答案：是。FileEntry 引用计数为 map 引用 1 + 每个活动 lease 1；只有 detached 且 refs 降到 0 才销毁。**

detachEntryLocked/dropCachePrefixLocked/storeContentLocked 先从 map 移除并置 detached=true，再 releaseEntryRef 释放 map 引用；releaseEntryRef 在 prev==1 时断言 detached 后才 destroyEntry。活动 FileLock 持有额外 ref（lockFile 成功时 fetchAdd(1)，unlock 时 releaseEntryRef），因此写/删替换缓存时旧 entry 及内容不会被释放，lock.content 保持有效（C1-C07、R1-T05、R1-T15）。PathLock 有独立 refs（表查找 + 等待者 + 活动 lease）；unlock 经 active_leases 注册表解析 lease，释放 entry lease、解锁 mutex 后再 releasePathLockRef；无引用时才从 path_locks 移除并释放，deinit 断言 path_locks/active_leases 为空与 entry refs==1 且未 detached。

证据：R1-T05, R1-T14, R1-T15, C1-C07, C1-F08, deinit assertions。

### 4. 写入失败后是否可能继续读取旧缓存？

**答案：否，不可能再返回旧缓存。**

写盘失败时 map_lock 下无条件 detach 该路径现有缓存条目（纯内存操作，不分配内存，不会因 OOM 半途失败），并且该失效不依赖 mtime 变化。之后的 readFile 缓存未命中，只能读磁盘。R1-T07 注入写失败（旧文件被截断并只写入 1 字节 'n'），验证缓存已不存在且再次读取得到 'n'；R1-T08 额外把磁盘 mtime 写回缓存前的旧值，验证即使 mtime 等于旧缓存 mtime 也不会命中，仍返回 'n'。R1-T10 验证成功写盘但缓存更新失败（含活动 lease）时 map 中不保留旧条目、lease 内容保持旧值；R1-T09 验证成功写后盘/缓存一致。

证据：R1-T07, R1-T08, R1-T09, R1-T10, C1-C09, C1-C10。

### 5. `lockFile` 所有错误路径是否释放完整？

**答案：是。所有 lockFile 失败路径释放路径锁、路径锁 ref、io_lock、map_lock，并清理本次新建的缓存条目，不留无效缓存条目。**

lockFile 中 path_ref_owned 由 defer 守卫（先前 errdefer 在 return null 路径泄漏已修正）；mutex_held 由 defer 解锁；io_lock 由 defer 解锁；非成功退出时 defer 检查 created_entry：若仍映射且未 detach 则 detachEntryLocked。失败覆盖：validateStatePath 失败、FileLockReentrant、path mutex lock 取消、io_lock lock 取消、初次 stat/文件缺失（return null）、读盘失败、lock_fail 注入（在建条目之后）、刷新 stat 报错/文件消失、刷新读盘失败/消失、storeContentLocked OOM、active_leases.ensureUnusedCapacity OOM。R1-T12 验证 lock_fail 后 cacheCount==0、pathLockCount==0、created==destroyed；R1-T13 用钩子在锁获取期间从磁盘删除文件，覆盖全新条目与已有缓存两子场景，均返回 null 且无残留；R1-T14 重复 unlock（包括带 replace_with）返回 LockAlreadyReleased、不重复释放、不写盘；R1-T15 detach 后最后一个 lease 释放恰好销毁一次；C1-F06 的 OOM 扫描加入 cacheCount/pathLockCount/created==destroyed 断言。

证据：R1-T12, R1-T13, R1-T14, R1-T15, C1-F06(extended), C1-L04, C1-L05。

### 6. 新增并发测试是否真正验证了指定竞争时序？

**答案：是。新增并发测试全部通过显式同步屏障/钩子事件协调线程时序，不使用 sleep 碰运气。**

同步机制：PathWaitSignal（在 .path_lock_wait_begin 钩子中 post 信号量，主线程 wait 确认等待者已到达且阻塞在路径锁之前）；BlockingWriteHook（在 .before_write_disk 钩子中 post 并 waitUncancelable 阻塞写者，主线程此时检查 map_lock 可用性）；DeleteOnLockRefreshHook（在 .before_lock_refresh 钩子中直接删除磁盘文件，精确模拟锁获取期间文件消失）；R1MixedCtx 使用 Io.Semaphore 作为起跑屏障让 4 个线程同时开始。线程通过 io.concurrent 创建并用 await/cancel 控制完成或取消。C1-F07 原有 Io.sleep(io, 30ms) 同步已被替换为 PathWaitSignal 事件同步，其断言也从“writer 阻塞在 map_lock 上被取消”（编码了死锁隐患的旧设计）改为“等待者不持 map_lock，writer 可完成”。

证据：R1-T01..R1-T16 source, C1-F07 updated, 16/16 x 10 repeat runs + 1/1 C1-F07 x 10 + 49/49 x 5 = 25 runs all passed。

### 7. C0 三文件是否字节级不变？

**答案：是。**

三文件执行前后与 C0/C1 既定 SHA-256 完全一致：gamesv/src/network/Message.zig=e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba; gamesv/src/network/Connection.zig=5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3; gamesv/src/network_reliability_p0_test.zig=4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5

证据：pre-snapshot.json, post-snapshot.json, pre-post-compare.json。

### 8. 是否存在任何超出 C1-R1 授权范围的改动？

**答案：未发现越权改动。**

相对 R1 前快照，源码清单仅 common/src/FileSystem.zig 与 common/src/filesystem_c1_test.zig 内容变化，无新增/删除文件；Scene.zig、handlers/scene.zig、filesystem_c1_integration_test.zig 字节不变；D:/Zigrika、客户端、state、assets、代理/网络配置均未触碰；未 commit、未切分支、未启动服务端/客户端、未进 C2。

证据：pre-post-compare.json, file-hashes.json, post-snapshot.json processes=0, state unchanged, assets unchanged。

## 8. 修改文件、哈希与回滚

| 文件 | C1 基线（大小 / SHA-256） | R1 后（大小 / SHA-256） |
| --- | --- | --- |
| `common/src/FileSystem.zig` | 28212 B / `2aa0d723e857d7d5264c5e8ad805fae41913fa83a04227e912c6bea63d685c21` | 41097 B / `baa4b8f9e81e999f400de65cf1c3e4b414d78f90a10e714e6e1c72edf1b618f1` |
| `common/src/filesystem_c1_test.zig` | 45884 B / `78373531280d2a02f65df076ce87306af1dc33e19ff1006a97ee11d5fa10124c` | 73529 B / `062b4a1dd031814528c5cceebba85137dcee3922ecff0f0bb1af3584d620c2e1` |

- 纯 R1 补丁：`stage4b3-c1R1-git-diff.patch`（基线为 C1 版本，非相对 HEAD；完整哈希见 `stage4b3-c1R1-file-hashes.json`）。
- 回滚：从 `E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/files/` 复制两文件覆盖工作副本即可回到 C1 基线；无其他 R1 新增文件、无数据迁移。

## 9. 执行前后状态与证据分类

**【已执行通过】**

- HEAD 不变、分支不变、`git status` 项集合不变；三 P0 SHA-256 前后一致；state 清单 53 文件零变化；assets 统计零变化；进程匹配前后均为 0；源码清单仅两文件内容变化。详见 `stage4b3-c1R1-git-state-before-after.md` 与 `c1R1-logs/pre-post-compare.json`。

- 【已执行通过】：全部测试组、重复运行、三次构建、格式检查、前后快照对比。
- 【仅静态检查】：锁顺序审查、引用计数/生命周期推导、各错误路径代码审查。
- 【尚未验证】：真实客户端/游戏联调、长时间压力测试、OS 崩溃/掉电级磁盘一致性（均超出本阶段范围）。

## 10. 已知限制与停止状态

- 本报告为自检结论，最终接受取决于独立审查。
- `io_lock` 仍为串行化磁盘 IO 与缓存转换的全局锁；本次修复解决锁序循环并把 `map_lock` 移出磁盘 IO，不声称引入细粒度每路径 IO 并发（超出 R1 范围）。
- 并发验证限于已记录的重复运行与故障注入，未做 OS 级崩溃测试。
- **已停止**：交付物已生成；未 commit/add/stash/checkout/切分支；未启动任何服务端或客户端；未清理缓存/备份/报告；未进入 C2。等待 ChatGPT 审查与用户授权。

## 11. 交付物清单

- `E:/Zigrika-Work/reports/stage4b3-c1R1-implementation-report.md`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-implementation-report.json`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-git-diff.patch`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-file-hashes.json`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-git-state-before-after.md`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-new-tests-log.txt`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-regression-tests-log.txt`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-build-log.txt`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-prechange-backup-hashes.json`
- `E:/Zigrika-Work/reports/stage4b3-c1R1-test-results.json`
- `E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/ (backup files + backup-manifest.json)`
- `E:/Zigrika-Work/reports/c1R1-logs/ (raw runner logs, snapshots, repeat-runs.json, pre-post-compare.json)`
