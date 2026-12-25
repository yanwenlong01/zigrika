# Stage 4B-3-C1 实施报告：FileSystem 一致性问题修复

- 阶段：4B-3-C1（仅 C1，不含 C2、不含客户端联调或战斗测试）
- 工作副本：`E:/Zigrika-Work/zigrika`
- 原始源码：`D:/Zigrika`（未触碰）
- 固定 HEAD / 分支：`2f94ef5af65d4e8b3b09ab372d0bf576829cda81` / `master`（执行前后一致）
- Zig：`0.16.0`（`E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe`）
- 执行窗口：`2026-12-25T22:08:09+08:00`（前快照）至 `2026-12-25T22:21:06+08:00`（后快照）；测试与构建原始运行时间 `22:15:37`–`22:20:59`
- 本报告判定：**PASS（自检结论，待 ChatGPT 独立审查）**

> 证据分类约定：本报告每项结论标注为 **【已执行通过】**、**【仅静态检查】**、**【设计推断】**、**【尚未验证】** 或 **【失败后已修复】**。标注为“设计推断/未验证”的内容不构成 PASS 依据。

---

## 1. 授权范围与边界

- 仅授权 C1：只读检查 FileSystem 及其调用链、修改经审计确认属于 FileSystem 一致性问题的源码、新增单元与故障注入测试、格式检查、构建与测试、备份与证据产出。**未 commit，未进入 C2。**
- 本阶段未启动 cfgsv / loginsv / gamesv，未启动任何客户端、Helios、KRSDK、Launcher；未执行 serve-all / run-* / clear-all；未运行任何会启动服务端监听的集成测试。
- 未修改客户端文件/配置/Saved/DeviceStorage/3.8.5 隔离文件；未修改 state 中账号/玩家/场景/实体存档；未修改代理/hosts/防火墙/注册表/虚拟机/网卡；未联网更新项目、未下载依赖、未升级 Zig。
- 未执行 git commit/add/stash/reset/checkout/clean/rebase/merge；仅执行只读查询（rev-parse / branch / status / diff）。
- 未修改第一批 P0 三文件；未删除原始备份、现有工作树修改或构建缓存；未清理缓存、备份与报告。
- 唯一的写入位置：工作副本中 3 个 C1 修改文件 + 2 个新增测试文件；`E:/Zigrika-Work/backups/stage4b3-c1-prechange/`（备份）；`E:/Zigrika-Work/reports/` 与 `reports/c1-logs/`（证据）；工作副本被 git 忽略的 `.zig-cache` / `zig-out` / 隔离构建缓存目录。

## 2. 执行前保护与基线核验

**【已执行通过】**

- 执行前快照 `c1-logs/pre-snapshot.json`：HEAD 正确、分支 `master`、`git status --short` 仅 C0 三 P0 改动、源码 379 文件、state 53 文件、运行进程 0。
- 三 P0 哈希执行前后一致（见第 9 节）。
- 修改前备份：`E:/Zigrika-Work/backups/stage4b3-c1-prechange/files/` 保留 3 个计划修改文件的原始路径结构，`backup-manifest.json` 记录原始路径、大小、SHA-256、备份路径与备份后 SHA-256；备份完成后与原文件逐一核验一致。
  - `common/src/FileSystem.zig`：12953 B，`9b5d57f645794f822626febf67067b3eae4d0b987d0d9dccbe5b1680666c5904`
  - `gamesv/src/logic/Scene.zig`：36587 B，`ef627158efb9df49222fd5732ccd8c1f2c5da4ca1e174493a095914ca1e22115`
  - `gamesv/src/logic/handlers/scene.zig`：27987 B，`190890a039c88a219f1597d5c3169855b33a52a9f218ae96660c383ce0225ab5`
  - 报告目录副本：`stage4b3-c1-prechange-backup-hashes.json`。
- 修改前调用链只读审计：`FileSystem.zig` 路径拼接/缓存/lockFile 实现，`Scene.zig` 的 `clear_entities`/`init`/`deinit`/`delete`，`handlers/scene.zig` 的 `has_scene_data`/`onInitialSceneJoin`，`EntityComponentStorage.zig` 的实体路径拼装，`incr.zig`/`special_item_incr.zig`/`Account.zig`/`comp_util.zig`/`PlayerEchoComponent.zig` 的 FileSystem 调用方式；与 P1 审计 P1-01..P1-06、P0-1 建议逐项对照，先形成 C1 实施清单，再修改代码。**【仅静态检查】**

## 3. 修复内容总览（逐文件）

C1 完整补丁：`E:/Zigrika-Work/reports/stage4b3-c1-git-diff.patch`（2359 行，SHA-256 见 `stage4b3-c1-file-hashes.json`）。逐文件位置：

| 文件 | 类型 | 变更行（numstat） | 补丁段（行号） |
| --- | --- | --- | --- |
| `common/src/FileSystem.zig` | 修改（核心重写） | +533 / -143 | 1–803 |
| `gamesv/src/logic/Scene.zig` | 修改 | +18 / -29 | 804–906 |
| `gamesv/src/logic/handlers/scene.zig` | 修改 | +20 / -10 | 907–956 |
| `common/src/filesystem_c1_test.zig` | 新增（33 用例） | +1154 | 957–2116 |
| `gamesv/src/filesystem_c1_integration_test.zig` | 新增（4 C1 用例 + 引入 13 个既有模块测试） | +237 | 2117–2359 |

### 3.1 `common/src/FileSystem.zig`

修改原因：原实现存在（1）state 路径各处自行拼接 `"state/..."` 并依赖 cwd；（2）`fs.map` 缓存与 `map_lock` / `file_lock` 锁协议混乱，`writeFile` 先改缓存后写盘、`deleteFile` 先删缓存后删盘；（3）`delete` 后缓存可能残留或误删前缀相邻项；（4）`lockFile` 失败分支未释放 `file_lock`、返回值/缓存项可能悬空且可被覆盖；（5）`deleteTree` 不失效缓存。修改要点（当前文件行号）：

- **统一状态根与路径语义**（9–190、201–212、425–439）：
  - `pub const max_state_path_bytes = 512`；`validateStatePath(path) StatePathError!void`：拒绝空路径（`EmptyPath`）、超长（`PathTooLong`）、首字符 `/`/`\` 或含 `:`（`AbsolutePath`）、含 NUL/`\`/尾 `/`/空组件/`.`（`InvalidPathComponent`）、`..`（`PathTraversal`）。
  - 规范化 state 内路径为“根相对、以 `/` 分隔”的键；`hasPathPrefix(path, prefix)` 只在 `path == prefix` 或 `path` 以 `prefix + "/"` 开头时成立，保证组件边界（`entity/1` 不匹配 `entity/10`）。
  - 共享路径构造器（唯一来源）：`sceneDataDirPath` → `player/{d}/scene`；`sceneDirPath` → `player/{d}/scene/{d}`；`sceneEntityDirPath` → `player/{d}/scene/{d}/entity`；`entityDirPath` → `player/{d}/scene/{d}/entity/{d}`。
  - `init`：空 root → `error.EmptyStateDir`；含 NUL → `error.InvalidStateDir`；绝对路径通过 `Io.Dir.openDirAbsolute` 打开，相对路径通过 `cwd().openDir` 打开后固定为 `root_dir`，所有操作只作用于该目录，**不再在缺失时回退 cwd 下的 `state/`**。
  - `readDir` 也先经过 `validateStatePath`；新增 `hasSubdirectory(fs, path) !bool`（`FileNotFound` → false，其余错误上抛）。
- **缓存所有权与锁协议**（86–112、233–339、340–389、441–561）：
  - `FileEntry` 改为堆分配 `*FileEntry`：`path`/`content`/`mtime_ns`（纳秒）/`file_lock`/`refs`（map 持 1，每个 `FileLock` lease 加 1）/`detached`/`active_lease_id`/`owner_thread`。
  - `map_lock` 是所有缓存/磁盘状态转换的唯一锁；`file_lock` 只在 `lockFile` 中获取。`readFile`/`writeFile`/`deleteFile`/`deleteTree` 只持 `map_lock`，同线程持有 `FileLock` 时再调用它们不会试图重入 `file_lock`（防止自死锁）。
  - `mtime` 改为纳秒级（`Io.Timestamp.toNanoseconds()`），磁盘变化检测精度更高。
  - `readFile`：缓存命中时 `statFile` 校验；`FileNotFound` → detach 并返回 null；mtime 不同才重读并原位/换新存储；缓存未命中才读盘建项。
  - `writeFile`：先持 `map_lock` 完成所有可能失败的缓存侧分配（dupe content、必要时 `ensureUnusedCapacity` + dupe key + 创建 pending entry），再写盘（`createDirPath` + `createFile` + `writeStreamingAll`），写盘成功取 mirror mtime 后才更新缓存；写盘失败不安装任何新缓存，并清理 pending 结构。空闲 entry（无 lease）可原位更新；存在活动 lease 时新建 entry 并 detach 旧 entry（旧 content 由 lease 的引用计数保留到解锁）。
  - `deleteFile`：`map_lock` 下先删盘（`FileNotFound` 幂等），成功后才 detach 缓存；删盘失败保留缓存。
  - `deleteTree`（新增公共 API）：`map_lock` 下对 `root_dir.deleteTree` 执行后**无论成功或失败**按组件边界 `dropCachePrefixLocked`，并返回原始 IO 错误（失败时缓存被清空但磁盘保留，后续读取可从磁盘恢复一致性）。
  - `deinit` 断言缓存项 `refs == 1`，避免仍有 lease 时释放。
- **`lockFile` / `FileLock` 生命周期**（673–797）：
  - `lockFile` 先持 `map_lock`；缺失文件且未缓存：stat → `FileNotFound` 时解锁并返回 `null`，不创建缓存也不持有 `file_lock`；未缓存但存在：读盘建项。
  - 同线程重入（已有活动 lease 且 `owner_thread == 当前线程`）返回 `error.FileLockReentrant`（避免死锁）；其他线程在 `file_lock` 上等待。
  - `stat` 失败、刷新读失败、刷新发现 `FileNotFound` 等失败分支均先 `file_lock.unlock` 再返回错误/`null`；刷新为 null 时 detach 缓存。成功获取后：`lease_id` 单调分配、`owner_thread` 记录、`refs` 加 1，返回 `FileLock{ .fs, .entry, .content, .mutex, .lease_id }`。
  - `unlock(lock, replace_with)`：先 `cmpxchgStrong` 清 `active_lease_id`，重复释放返回 `error.LockAlreadyReleased`；清 `owner_thread`；若调用方销毁了传入缓冲，仍使用 entry 自有 `path`（拷入栈缓冲）；释放 `file_lock`、更新计数、`releaseEntryRef`；最后如提供 `replace_with` 再调用 `fs.writeFile(path, new_content)`。此时锁已释放，若写入失败缓存不会宣称包含新内容。
- **故障注入与诊断接口（仅测试使用）**：`TestFault{open_file_fail, write_file_fail, delete_file_fail, delete_tree_fail, cache_update_fail, lock_fail}` 与 `setTestFault`；诊断 `debugLockStats`、`debugDiskReadCount`、`debugCacheCount`、`debugCacheContains`、`debugCacheRefs`、`debugIsFileLockHeld`。生产调用不设置故障时这些分支不生效（默认 `null`/计数 0）。

### 3.2 `gamesv/src/logic/Scene.zig`

修改原因：`clear_entities` 与 `Scene.delete` 原先绕开 `FileSystem` 直接拼 `"state/player/..."` 并调用 `std.Io.Dir.cwd().deleteTree`，既忽略自定义 `--state-dir`，又绕过缓存失效；`Scene.delete` 只从 map 移除目录键（缓存键是文件路径，通常不命中）；`Scene.init` 的 `errdefer scene.deinit` 位于加载之后导致既加载值泄漏；`Scene.deinit` 吞掉清理错误。

- `clear_entities`（198–203）：改用 `FileSystem.sceneEntityDirPath` 生成根相对路径并 `try fs.deleteTree(entity_dir)`。
- `init`（205–257）：`instance`/`formation_info`/`explore_tools_info` 加载后立即 `errdefer ...deinit(gpa)`；移除原先放在 `clear_entities` 之后的整体 `errdefer scene.deinit(...)`，修正失败路径的顺序与泄漏。
- `deinit`（258–285）：`clear_entities(...) catch |err|` 改为记录错误日志并继续释放（不再静默吞错，也不因清理失败跳过其余释放）。
- `delete`（739–）：改用 `FileSystem.entityDirPath(player_id, scene_id, net_id)` + `try fs.deleteTree(path)`，不再直接操作 cwd 或手工 `fetchSwapRemove` 目录键。

### 3.3 `gamesv/src/logic/handlers/scene.zig`

修改原因：`has_scene_data` 原先用 `std.Io.Dir.cwd().openDir(fs.io, "state/player/{d}/scene")`，与自定义 `--state-dir` 不一致，且任意 IO 错误都被当作“无数据”，存在覆盖旧存档风险。

- `has_scene_data`（189–195）：保持文件私有（原因见第 4 节），签名改为 `fn has_scene_data(fs, arena, player_id) !bool`；通过 `FileSystem.sceneDataDirPath` 得 `"player/{d}/scene"`，`return try fs.hasSubdirectory(path)`：`FileNotFound` → false，其余错误上抛（fail closed），不再吞错返回 false。
- 新增 `pub const TestHooks = struct { pub fn hasSceneData(...) !bool }`（199–203）供集成测试调用同一实现；嵌套命名空间不是顶层函数，不会被事件分发器反射当作事件处理器。
- `onInitialSceneJoin`（205+）：`const no_scene_data = !(try has_scene_data(fs, alloc.arena, scene_comp.player_id));`，错误向上传播。

### 3.4 新增测试

- `common/src/filesystem_c1_test.zig`（33 用例）：8 个路径用例（P01–P08）+ 12 个缓存/一致性用例（C01–C12）+ 7 个文件锁用例（L01–L07）+ 6 个故障/并发/分配/计数用例（F01、F02、F04、F06、F07、F08；F03/F05 未单独编号，写入失败与锁失败分别由 C09/L03/L05 与 L04 覆盖）。
- `gamesv/src/filesystem_c1_integration_test.zig`（4 个 C1 用例 I01–I04；该模块图还带入 13 个既有 `Scene` / `SceneTime` / `FsmWakeScheduler` 测试）。

## 4. 实施期间的修正记录（诚实记录）

**【失败后已修复 / 开发期修正】**

1. `C1-FIX-1`（`writeFile`）：`storeContentLocked` 失败时已消费 `new_content`，调用方 `errdefer` 会二次释放；改为传入前清 `content_owned`，错误分支只 detach 旧缓存并返回错误。
2. `C1-FIX-2`（`lockFile`）：`lock_fail` 注入原位于新建缓存项之后，会留下空缓存条目；移到持 `map_lock` 后立即返回 `error.AccessDenied`，失败后无缓存、无锁。
3. `C1-FIX-3`（构建失败 → 修复）：首次默认 `zig build`（`22:16:39`，exit 1）报错：
   `gamesv/src/logic/handlers.zig:48:43: error: expected struct, enum, union, or opaque; found '*FileSystem'`，原因是把 `has_scene_data` 改成顶层 `pub fn` 后，事件分发器 `dispatchLogicEvent` 反射该模块全部 `pub fn` 并对第一参数类型执行 `@hasDecl`。修复：恢复 `has_scene_data` 为私有 `fn`，增加嵌套 `TestHooks.hasSceneData` 供测试；集成测试同步改为调用 `TestHooks`。修复后重新运行集成测试（17/17）、默认构建（7/7）、隔离缓存构建（7/7），并重跑 P0 专项与四回归根全部通过。
   - **日志覆盖说明**：首次失败运行与随后成功重试使用了同一 runner 名称 `build_default`，失败原始日志被成功日志覆盖（未单独留存）；失败错误信息与发生时间保留在本报告与本会话记录中，不伪造“原始日志”。
4. 开发测试编写期修正（均在正式日志化运行前完成，不计入最终结果）：若干测试编译/断言笔误（`C1-F01` 变量类型、`C1-P08` 复用同一缓冲、`C1-L05` 期望值、`C1-F08` 二次加锁死锁写法、`C1-I03` 缺省文件期望）已修正；另在 Windows 观察 `openFile` 打开目录不返回 `IsDir` 而由 `readStreaming` 返回 `ReadFailed`，`C1-F01` 断言调整为“非 `FileNotFound` 且无缓存/锁污染”。

## 5. C1-1 至 C1-5 要求逐项对照

| 要求 | 实现位置 | 测试证据 | 结论 |
| --- | --- | --- | --- |
| C1-1 统一 `state_dir` 路径语义；三者不得各自拼接；不退回默认 state；Windows 分隔符；空/相对/根/异常路径规则；无穿越；自定义 state_dir 测试 | `FileSystem.zig`: 9–190、201–212、425–439；`Scene.zig`: 198–203、739–；`handlers/scene.zig`: 189–203 | P01（自定义绝对根，decoy 不受影响）、P02（相对根不落 cwd）、P03（默认 `state`）、P04（分隔符/驱动前缀/反斜杠）、P05（空路径）、P06（穿越与异常组件，诱饵保留）、P07（相邻前缀）、P08（构造器单源）、I01–I04（三者同层级） | **【已执行通过】** |
| C1-2 `fs.map` 缓存所有权/锁/失效；统一锁协议；同线程不重入死锁；无陈旧缓存；不释放仍被使用的 FileEntry；目录删除期间并发读取不回插旧缓存；磁盘失败不提前删缓存；全局锁竞争评估 | `FileSystem.zig`: 86–112、233–389、441–561、673–797；设计上 `map_lock` 为短临界区，磁盘 IO 期间持锁以保证顺序，未观测到竞争问题（单线程事件循环 + 少量并发测试） | C01、C02、C03、C04、C05、C06、C07（活动 lease 保旧内容）、C09、C10、C11（并发读写）、C12（并发 deleteTree/read 12 轮）、L07（同线程嵌套操作不死锁）、F06（OOM 泄漏检查）、F07（取消）、F08（refs 回落） | **【已执行通过】**；全局锁竞争影响 **【设计推断】**（未做长时间高并发压力基准） |
| C1-3 `lockFile` 缺失/创建失败/打开失败/锁定失败分支；成功必释放、失败不泄漏、不返回失效引用、不重复释放；句柄与缓存生命周期明确 | `FileSystem.zig`: 673–797 | L01（计数平衡）、L02（缺失返回 null 无缓存无锁）、L03（目录创建失败/写失败后重启获取）、L04（open/lock 失败分支释放）、L05（重复 unlock 报错、replace 写失败后锁已释放）、L06（同线程重入拒绝、等待者被唤醒）、L07、F01、F07 | **【已执行通过】** |
| C1-4 `writeFile`/`deleteFile` 顺序与缓存-磁盘一致 | `FileSystem.zig`: 441–561 | C02（写后读）、C03（删后才清缓存、幂等、外部删除自愈）、C05（删除失败缓存正确）、C09（写失败不安装新内容）、C10（写盘成功但缓存更新失败 → 旧缓存失效、再读得新盘内容）、L05、F04、F06 | **【已执行通过】** |
| C1-5 目录前缀失效遵守组件边界；并发不重新引入已删缓存；删除失败保留一致性 | `FileSystem.zig`: 169–173、259–278、547–561 | P07（`entity/1` 不匹配 `entity/10/11`）、C04（嵌套后代全部失效）、C05（`delete_tree_fail` 后缓存清除、盘可重读；缺目录幂等）、C06（相邻目录缓存保留）、C12（并发不残留旧缓存）、I01/I02 | **【已执行通过】** |

## 6. 测试执行结果（全部为真实运行）

执行顺序严格遵循：先 C1 新增专项 → C0 P0 专项 → 四回归根 → 默认构建 → 隔离缓存全量构建。首次默认构建因 `C1-FIX-3` 失败；修复后按同一顺序重跑 P0 与四回归根，最终结果如下（详见 `stage4b3-c1-test-results.json`）：

| 运行 | 命令（Zig 路径省略） | 用例数 | 退出码 | 耗时 | 结果 |
| --- | --- | --- | --- | --- | --- |
| C1 单元 `c1_unit_filesystem` | `test common/src/filesystem_c1_test.zig` | 33/33 | 0 | 2.05 s | **【已执行通过】** |
| C1 集成 `c1_integration_gamesv` | `test --dep common --dep proto -Mroot=gamesv/src/filesystem_c1_integration_test.zig -Mcommon=common/src/root.zig -Mproto=proto/src/root.zig` | 17/17（4 C1 + 13 既有） | 0 | 6.67 s | **【已执行通过】** |
| C0 P0 专项 | `test --dep common --dep proto -Mroot=gamesv/src/network_reliability_p0_test.zig ...` | 76/76（A-T1..C-T8 20 项 + 既有 56） | 0 | 8.06 s | **【已执行通过】** |
| Session Supervisor | `-Mroot=gamesv/src/session_supervisor_test.zig ...` | 61/61 | 0 | 7.63 s | **【已执行通过】** |
| Central Transport | `-Mroot=gamesv/src/central_transport_test.zig ...` | 8/8 | 0 | 6.10 s | **【已执行通过】** |
| KCP Transport | `-Mroot=gamesv/src/kcp_transport_test.zig ...` | 21/21 | 0 | 6.10 s | **【已执行通过】** |
| Buff Timer Scheduler | `-Mroot=gamesv/src/buff_timer_scheduler_test.zig ...` | 72/72 | 0 | 7.56 s | **【已执行通过】** |

### 6.1 测试覆盖矩阵（对应任务点名要求的测试类别）

- **路径类**：自定义 state_dir（P01/P02/I01–I04）、默认 state_dir（P03、decoy 不干扰）、相对路径（P02）、目录分隔符（P04）、空路径（P05）、路径穿越拒绝（P06）、相邻目录前缀不误删（P07/C06）、`has_scene_data` 与实际文件位置一致（I03）、`Scene.delete` 与 `clear_entities` 同一目录语义（I01/I02/I04）。**【已执行通过】**
- **缓存类**：命中（C01）、写入后读（C02）、删除后读（C03）、目录删除后子路径失效（C04）、删除失败缓存正确（C05/C09/C10）、相邻目录不受影响（C06/P07）、不悬空（C07/L05）、并发读写（C11）、并发目录删除与读取（C12）、锁获取释放次数一致（L01/L04/F06/F07/F08）。**【已执行通过】**
- **文件锁类**：存在（L01）、不存在（L02）、创建成功（L03）、创建失败（L03）、打开失败（L04/F01）、锁定失败（L04）、失败后可再次获取（L04）、不死锁（L06/L07/F07）。**【已执行通过】**
- **故障注入覆盖**：`open_file_fail`（F01、L04）、`write_file_fail`（C09、L03、L05）、`delete_file_fail`（C05、F04）、`delete_tree_fail`（C05、F04）、`cache_update_fail`（C10）、`lock_fail`（L04）；真实文件系统错误：以文件占位阻断目录创建（`NotDir`，L03/F02）、目录当文件读取（F01）、缺失文件/缺失目录幂等（L02/C03/C05）、外部删除自愈（C03）；分配失败 `FailingAllocator`（F06 扫描 `writeFile` fail_index 0..11、`lockFile` 0..7、`readFile` 0..2，检查 `allocated_bytes == freed_bytes`）；并发取消（F07：取消等待 `file_lock` 的锁任务与等待 `map_lock` 的写任务）。**【已执行通过】**
- **状态验证维度**：每项用例同时断言返回值、磁盘文件（读回/不存在）、缓存计数/引用计数/是否包含、锁计数（`acquired`/`released`/`active`）与分配器泄漏；不仅检查返回值。**【已执行通过】**

## 7. 构建与格式检查

| 运行 | 结果 | 证据 |
| --- | --- | --- |
| 默认 `zig build` | 首次失败（C1-FIX-3）；修复后 exit 0，7/7 steps | `c1-logs/build_default.*`（成功日志覆盖失败日志，见第 4 节） |
| `zig build --summary all` | exit 0，7/7 cached | `c1-logs/build_default_summary.*` |
| 隔离缓存全量构建（`--cache-dir reports/c1-logs/c1-fresh-cache --global-cache-dir .../c1-fresh-global --prefix .../c1-fresh-out --summary all`） | exit 0，7/7 success（3 个 exe 全新编译，59s） | `c1-logs/build_fresh_isolated.*` |
| `zig fmt --check` 新测试文件 2 份 | exit 0 | `c1-logs/fmt_check_new_*` |
| `zig fmt --check` 修改后 3 个源文件 | exit 1（CRLF，与修改前备份行为一致） | `c1-logs/fmt_check_cur_*` |
| `zig fmt --check` 修改前备份 3 个源文件 | exit 1（CRLF 基线同样） | `c1-logs/fmt_check_base_*` |
| `zig fmt --check` 当前/基线 **LF 归一化副本**（`c1-logs/fmt-check/lf_*`） | 全部 exit 0 | `c1-logs/fmt_check_lf_*` |

说明：工作树为 CRLF（`core.autocrlf=true`），Zig 0.16 `zig fmt --check` 对 CRLF 文件无论内容是否规范都返回 1；归一化副本证明 C1 修改未引入格式差异。**未执行任何自动格式化。**

## 8. 验收标准 14 条逐条核对

| # | 标准 | 结论 | 依据 |
| --- | --- | --- | --- |
| 1 | 自定义 state_dir 路径语义统一 | 满足 **【已执行通过】** | P01/P02/P04/P08、I01–I04；`FileSystem.init` 与所有 API 仅走 `root_dir` |
| 2 | `clear_entities`/`Scene.delete`/`has_scene_data` 一致 | 满足 **【已执行通过】** | I01–I04；三者均使用共享构造器 + `FileSystem` 根 |
| 3 | 缓存失效遵守路径组件边界 | 满足 **【已执行通过】** | P07、C04、C06 |
| 4 | 缓存与磁盘无已知竞态 | 满足（受测范围内）**【已执行通过】/【设计推断】** | C11/C12/F07 并发与取消测试通过；未做长时压力/多进程基准 |
| 5 | `FileEntry` 生命周期有保障 | 满足 **【已执行通过】** | refs/detached/active lease、C07/L05/F06/F08；`deinit` 断言 refs==1 |
| 6 | `lockFile` 所有失败路径正确释放 | 满足 **【已执行通过】** | L02–L04、F01、F07 计数平衡 |
| 7 | 写入/删除失败不产生错误缓存状态 | 满足 **【已执行通过】** | C05、C09、C10、F04、L03、L05 |
| 8 | 并发和故障注入测试通过 | 满足 **【已执行通过】** | C11/C12/F01/F02/F04/F06/F07/F08/L03–L07 覆盖 6 类注入 + OOM + 取消 |
| 9 | C0 P0 专项全过 | 满足 **【已执行通过】** | 76/76，A-T1..C-T8 20 项全部 OK |
| 10 | 四个 C0 回归根全过 | 满足 **【已执行通过】** | 61/61、8/8、21/21、72/72 |
| 11 | 默认构建与隔离缓存全量构建通过 | 满足 **【已执行通过】** | 7/7、7/7（首次失败已修复） |
| 12 | 三 P0 哈希与 C0 一致 | 满足 **【已执行通过】** | 见第 9 节；pre/post 一致 |
| 13 | Git HEAD 不变 | 满足 **【已执行通过】** | `2f94ef5a...` 前后一致，分支 `master` |
| 14 | 未修改 state/客户端/配置等禁止对象 | 满足 **【已执行通过】** | state 53 文件零变化、assets 统计完全一致、进程 0、无 commit |

## 9. Git 与禁止对象前后状态

- **Git HEAD**：执行前后均为 `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`，分支 `master`。
- **`git status --short`**：前 = C0 三 P0 项；后 = 前 + ` M common/src/FileSystem.zig`、` M gamesv/src/logic/Scene.zig`、` M gamesv/src/logic/handlers/scene.zig`、`?? common/src/filesystem_c1_test.zig`、`?? gamesv/src/filesystem_c1_integration_test.zig`。无其他文件变化。
- **三 P0 哈希（执行前 = 执行后）**：
  - `Message.zig`：`e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba`
  - `Connection.zig`：`5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3`
  - `network_reliability_p0_test.zig`：`4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5`
- **源码清单**：379 → 381（仅新增 2 个测试文件）；已修改 3、删除 0。
- **state**：53 文件、总字节不变、逐文件 SHA-256 无差异。
- **assets**：1914 文件 / 782631018 B / 最大 mtime `1794926611946534100` 前后完全一致。
- **进程**：前后均无匹配的服务端/客户端/Launcher 进程。
- 完整明细见 `stage4b3-c1-git-state-before-after.md`、`c1-logs/pre-post-compare.json`。

## 10. 证据分类汇总

- **【已执行通过】**：C1 单元 33/33、C1 集成 17/17、C0 P0 76/76、四回归 61/8/21/72、默认构建与摘要、隔离缓存全量构建、12 项格式检查、pre/post 快照对比、P0 哈希复核。
- **【失败后已修复】**：首次默认构建（`C1-FIX-3`）；`C1-FIX-1`、`C1-FIX-2`（正式日志化测试前修复）；开发期测试笔误修正。
- **【仅静态检查】**：FileSystem 调用链与调用点审计（`EntityComponentStorage.zig`、`incr.zig`、`special_item_incr.zig`、`Account.zig`、`comp_util.zig` 等仅阅读，未修改）、`handlers.zig` 反射约束定位、CRLF/LF 归一化副本对照。
- **【设计推断】**：`map_lock` 全局锁在真实高并发/多连接负载下的竞争影响未做基准；单线程事件循环假设下不会因外部持有 `map_lock` 调用 FileSystem 导致死锁（现有调用点均不跨调用持有该锁）。
- **【尚未验证 / 未执行】**：
  - 未启动服务端/客户端，未做真实登录进场景联调或战斗测试（本阶段明确禁止）。
  - 未做 Windows 断电/崩溃一致性、跨进程文件锁、ACL 拒绝访问、NTFS 时间戳回拨、网络盘/重解析点等 OS 级故障测试；本阶段故障注入由 `TestFault` 与真实局部文件系统错误（`NotDir`、目录当文件等）构成。
  - 未做真实多进程并发写同一 state 的测试。
  - 未运行 `build/clear-state.zig`、`serve-all`、`run-*` 等被禁止 step。
  - `readDir`/`waitForChanges`/`watch`/`isChangeAcknowledged` 仅由编译与间接路径覆盖，未新增专项 C1 用例（它们不在本次 P1 缺陷清单的修复范围内；`readDir` 增加了路径校验）。

## 11. 回滚方式（如审查不通过或需要回退）

1. 使用备份恢复 3 个修改文件（备份哈希见 `stage4b3-c1-prechange-backup-hashes.json`，均与修改前原文件一致）：
   - `backups/stage4b3-c1-prechange/files/common/src/FileSystem.zig` → `zigrika/common/src/FileSystem.zig`
   - `backups/stage4b3-c1-prechange/files/gamesv/src/logic/Scene.zig` → `zigrika/gamesv/src/logic/Scene.zig`
   - `backups/stage4b3-c1-prechange/files/gamesv/src/logic/handlers/scene.zig` → `zigrika/gamesv/src/logic/handlers/scene.zig`
2. 删除两个新增测试文件（未跟踪）：`common/src/filesystem_c1_test.zig`、`gamesv/src/filesystem_c1_integration_test.zig`。
3. 重新执行 `zig build` 即可验证回滚到 C0 基线；C1 未改变任何持久化格式、目录布局或 state 数据，无需数据迁移或状态回滚。
4. 回滚过程不应触碰 P0 三文件、`state/`、`assets/`、客户端配置与 Git 历史；备份与报告目录保留不清理。

## 12. 交付物清单

| 交付物 | 路径 |
| --- | --- |
| 实施报告（本文件） | `E:/Zigrika-Work/reports/stage4b3-c1-implementation-report.md` |
| 实施报告 JSON | `E:/Zigrika-Work/reports/stage4b3-c1-implementation-report.json` |
| C1 源码补丁（3 修改 + 2 新增） | `E:/Zigrika-Work/reports/stage4b3-c1-git-diff.patch` |
| 文件哈希 | `E:/Zigrika-Work/reports/stage4b3-c1-file-hashes.json` |
| 测试结果汇总 | `E:/Zigrika-Work/reports/stage4b3-c1-test-results.json` |
| 构建日志 | `E:/Zigrika-Work/reports/stage4b3-c1-build-log.txt` |
| 回归测试日志 | `E:/Zigrika-Work/reports/stage4b3-c1-regression-tests-log.txt` |
| 新增测试原始日志（合并） | `E:/Zigrika-Work/reports/stage4b3-c1-new-tests-log.txt` |
| Git 状态前后对比 | `E:/Zigrika-Work/reports/stage4b3-c1-git-state-before-after.md` |
| 修改前备份哈希清单 | `E:/Zigrika-Work/reports/stage4b3-c1-prechange-backup-hashes.json` |
| 修改前备份原件 | `E:/Zigrika-Work/backups/stage4b3-c1-prechange/` |
| 全部原始运行日志/runner/快照 | `E:/Zigrika-Work/reports/c1-logs/` |

## 13. 停止状态

C1 实施、测试、构建、证据整理完成。未执行 Git commit；未进入 C2；未启动任何服务端或客户端；未清理缓存、备份和报告；未做额外重构。当前立即停止，等待 ChatGPT 独立审查与用户下一步授权。
