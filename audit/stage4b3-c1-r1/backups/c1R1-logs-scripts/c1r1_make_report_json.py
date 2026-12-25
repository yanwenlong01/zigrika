import hashlib
import json
import os
import shutil
from datetime import datetime

LOG = r"E:/Zigrika-Work/reports/c1R1-logs"
REP = r"E:/Zigrika-Work/reports"
WORK = r"E:/Zigrika-Work/zigrika"
BACKUP = r"E:/Zigrika-Work/backups/stage4b3-c1R1-prechange"


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""):
            h.update(c)
    return h.hexdigest()


def file_info(rel, root=WORK):
    p = os.path.join(root, rel)
    return {"path": p.replace("\\", "/"), "size_bytes": os.path.getsize(p), "sha256": sha(p)}


def result(name):
    with open(os.path.join(LOG, name + ".result.json"), encoding="utf-8") as f:
        return json.load(f)


def read(rel):
    p = os.path.join(LOG, rel)
    return open(p, encoding="utf-8", errors="replace").read()


run_names = [
    "c1r1_unit_filesystem",
    "c1r1_integration_gamesv",
    "c1r1_c0_p0_reliability",
    "regression_session_supervisor",
    "regression_central_transport",
    "regression_kcp_transport",
    "regression_buff_timer_scheduler",
    "build_default",
    "build_default_summary",
    "build_fresh_isolated",
    "fmt_check_cur_filesystem",
    "fmt_check_cur_unit_test",
    "fmt_check_cur_scene",
    "fmt_check_cur_handlers_scene",
    "fmt_check_new_integration",
    "fmt_check_base_filesystem",
    "fmt_check_base_unit_test",
    "fmt_check_lf_cur_filesystem",
    "fmt_check_lf_cur_unit_test",
    "fmt_check_lf_base_filesystem",
    "fmt_check_lf_base_unit_test",
]

runs = {}
for n in run_names:
    r = result(n)
    runs[n] = {k: r[k] for k in ("command", "cwd", "started_at", "finished_at", "duration_seconds", "exit_code", "timed_out", "stdout_log", "stderr_log", "stdout_bytes", "stderr_bytes")}


def parse_tests(log_name):
    lines = open(os.path.join(LOG, log_name + ".stderr.log"), encoding="utf-8", errors="replace").read().splitlines()
    total = None
    ok = 0
    bad = 0
    for ln in lines:
        if "All " in ln and "tests passed." in ln:
            total = int(ln.split()[1])
        if ln.endswith("...OK"):
            ok += 1
        if "FAIL" in ln or "error:" in ln:
            bad += 1
    names = []
    for ln in lines:
        if ln.endswith("...OK"):
            body = ln.rsplit("...OK", 1)[0]
            if ".test." in body:
                names.append(body.split(".test.", 1)[1])
    return {"reported_total": total, "ok_lines": ok, "fail_or_error_lines": bad, "test_names": names}


test_groups = {
    "c1r1_unit_filesystem": {"run": "c1r1_unit_filesystem", "expected": 49, "note": "33 existing C1 tests (C1-F07 updated to hook-event sync, C1-F06 extended) + 16 new R1 tests (R1-T01..R1-T16)"},
    "c1r1_integration_gamesv": {"run": "c1r1_integration_gamesv", "expected": 17, "note": "4 C1-I tests + 13 existing Scene/SceneTime/FsmWakeScheduler tests pulled in by the gamesv module graph; unchanged C1 test file"},
    "c0_p0_reliability": {"run": "c1r1_c0_p0_reliability", "expected": 76},
    "regression_session_supervisor": {"run": "regression_session_supervisor", "expected": 61},
    "regression_central_transport": {"run": "regression_central_transport", "expected": 8},
    "regression_kcp_transport": {"run": "regression_kcp_transport", "expected": 21},
    "regression_buff_timer_scheduler": {"run": "regression_buff_timer_scheduler", "expected": 72},
}
tests = {}
for k, g in test_groups.items():
    r = runs[g["run"]]
    parsed = parse_tests(g["run"])
    tests[k] = {
        **g,
        "reported_total": parsed["reported_total"],
        "ok_lines": parsed["ok_lines"],
        "fail_or_error_lines": parsed["fail_or_error_lines"],
        "test_names": parsed["test_names"],
        "exit_code": r["exit_code"],
        "timed_out": r["timed_out"],
        "passed": r["exit_code"] == 0 and parsed["reported_total"] == g["expected"] and parsed["fail_or_error_lines"] == 0,
        "log": r["stderr_log"],
        "started_at": r["started_at"],
        "finished_at": r["finished_at"],
        "duration_seconds": r["duration_seconds"],
    }

repeat = json.load(open(os.path.join(LOG, "repeat-runs.json"), encoding="utf-8"))
compare = json.load(open(os.path.join(LOG, "pre-post-compare.json"), encoding="utf-8"))
pre = json.load(open(os.path.join(LOG, "pre-snapshot.json"), encoding="utf-8"))
post = json.load(open(os.path.join(LOG, "post-snapshot.json"), encoding="utf-8"))
backup_manifest = json.load(open(os.path.join(BACKUP, "backup-manifest.json"), encoding="utf-8"))

# ---------------------------------------------------------------------------
# 1. Pure R1 patch (C1 baseline -> R1) and copies
# ---------------------------------------------------------------------------
shutil.copyfile(os.path.join(LOG, "r1-only-git.patch"), os.path.join(REP, "stage4b3-c1R1-git-diff.patch"))
shutil.copyfile(os.path.join(BACKUP, "backup-manifest.json"), os.path.join(REP, "stage4b3-c1R1-prechange-backup-hashes.json"))

# ---------------------------------------------------------------------------
# 2. Raw aggregated logs
# ---------------------------------------------------------------------------
def run_block(n):
    r = runs[n]
    return (
        "=" * 78 + "\n"
        f"RUN: {n}\n"
        f"command: {' '.join(r['command'])}\n"
        f"cwd: {r['cwd']}\n"
        f"started: {r['started_at']} finished: {r['finished_at']} duration_s: {r['duration_seconds']}\n"
        f"exit_code: {r['exit_code']} timed_out: {r['timed_out']}\n"
        "--- stdout ---\n" + open(r["stdout_log"], encoding="utf-8", errors="replace").read() +
        "\n--- stderr ---\n" + open(r["stderr_log"], encoding="utf-8", errors="replace").read() + "\n"
    )


with open(os.path.join(REP, "stage4b3-c1R1-new-tests-log.txt"), "w", encoding="utf-8") as f:
    f.write("Stage 4B-3-C1-R1 new specialist test raw log (FileSystem unit tests: 33 C1 + 16 R1 = 49)\n")
    f.write("Generated: %s\n\n" % datetime.now().astimezone().isoformat())
    f.write(run_block("c1r1_unit_filesystem"))
    f.write("=" * 78 + "\n")
    f.write("REPEAT RUNS (recorded in c1R1-logs/repeat-runs.json)\n")
    f.write(f"total_runs={repeat['total_runs']} all_passed={repeat['all_passed']}\n")
    for rec in repeat["runs"]:
        f.write(f"{rec['group']} #{rec['iteration']:02d} exit={rec['exit_code']} dur={rec['duration_seconds']}s :: {rec['summary_line']}\n")
    f.write("\n")

with open(os.path.join(REP, "stage4b3-c1R1-regression-tests-log.txt"), "w", encoding="utf-8") as f:
    f.write("Stage 4B-3-C1-R1 regression log (C1 Scene integration + C0 P0 specialist test + four C0 regression roots)\n")
    f.write("Generated: %s\n\n" % datetime.now().astimezone().isoformat())
    for n in ["c1r1_integration_gamesv", "c1r1_c0_p0_reliability", "regression_session_supervisor", "regression_central_transport", "regression_kcp_transport", "regression_buff_timer_scheduler"]:
        f.write(run_block(n))

with open(os.path.join(REP, "stage4b3-c1R1-build-log.txt"), "w", encoding="utf-8") as f:
    f.write("Stage 4B-3-C1-R1 build + format-check log (aggregated from raw runner logs)\n")
    f.write("Generated: %s\n\n" % datetime.now().astimezone().isoformat())
    for n in ["build_default", "build_default_summary", "build_fresh_isolated"]:
        f.write(run_block(n))
    f.write("=" * 78 + "\nFORMAT CHECKS (zig fmt --check only; no file rewritten)\n")
    for n in run_names:
        if n.startswith("fmt_check_"):
            r = runs[n]
            f.write(f"{n}: exit_code={r['exit_code']} stdout={open(r['stdout_log'], encoding='utf-8', errors='replace').read().strip()!r}\n")

# ---------------------------------------------------------------------------
# 3. test results json
# ---------------------------------------------------------------------------
test_results = {
    "stage": "4B-3-C1-R1",
    "generated_at": datetime.now().astimezone().isoformat(),
    "workcopy": WORK,
    "zig_binary": "E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe",
    "execution_order_note": "C1-R1 unit tests (49), C1 Scene integration (17), C0 P0 (76), four regression roots, default build, default summary build, isolated-cache full build, fmt checks, then 25 repeat runs (10x R1 filter 16 tests, 10x C1-F07, 5x full 49). Post snapshot taken after all runs.",
    "tests": tests,
    "all_tests_passed": all(t["passed"] for t in tests.values()),
    "repeat_runs": repeat,
    "builds": {n: runs[n] for n in ["build_default", "build_default_summary", "build_fresh_isolated"]},
    "fmt_checks": {
        "policy": "zig fmt --check only, no formatting applied. Worktree common/src/FileSystem.zig is CRLF (core.autocrlf=true); zig fmt --check exits 1 for CRLF copies of both the current and the C1 baseline file. LF-normalized copies of both baseline and current FileSystem.zig exit 0, and the LF test file common/src/filesystem_c1_test.zig exits 0 directly. No new formatting drift introduced by R1.",
        "runs": {n: {"exit_code": runs[n]["exit_code"], "stdout_log": runs[n]["stdout_log"], "stderr_log": runs[n]["stderr_log"]} for n in run_names if n.startswith("fmt_check_")},
    },
    "pre_post_compare": compare,
    "raw_logs_directory": LOG,
}
with open(os.path.join(REP, "stage4b3-c1R1-test-results.json"), "w", encoding="utf-8") as f:
    json.dump(test_results, f, ensure_ascii=False, indent=2)

# ---------------------------------------------------------------------------
# 4. file hashes json
# ---------------------------------------------------------------------------
out_rels = [
    "stage4b3-c1R1-implementation-report.md",
    "stage4b3-c1R1-implementation-report.json",
    "stage4b3-c1R1-git-diff.patch",
    "stage4b3-c1R1-file-hashes.json",
    "stage4b3-c1R1-git-state-before-after.md",
    "stage4b3-c1R1-new-tests-log.txt",
    "stage4b3-c1R1-regression-tests-log.txt",
    "stage4b3-c1R1-build-log.txt",
    "stage4b3-c1R1-prechange-backup-hashes.json",
    "stage4b3-c1R1-test-results.json",
]
file_hashes = {
    "stage": "4B-3-C1-R1",
    "generated_at": datetime.now().astimezone().isoformat(),
    "workcopy": WORK,
    "fixed_head": "2f94ef5af65d4e8b3b09ab372d0bf576829cda81",
    "p0_protected_files": {
        rel: {
            "expected_c0_c1_sha256": {
                "gamesv/src/network/Message.zig": "e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba",
                "gamesv/src/network/Connection.zig": "5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3",
                "gamesv/src/network_reliability_p0_test.zig": "4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5",
            }[rel],
            "pre_sha256": pre["p0_files"][rel]["sha256"],
            "post_sha256": post["p0_files"][rel]["sha256"],
            "unchanged_byte_identical": pre["p0_files"][rel]["sha256"] == post["p0_files"][rel]["sha256"],
            "bytes": post["p0_files"][rel]["bytes"],
        }
        for rel in pre["p0_files"]
    },
    "modified_files": {
        rel: {
            "c1_baseline_backup": file_info(rel, BACKUP.replace("\\", "/") + "/files"),
            "r1_after": file_info(rel),
        }
        for rel in ["common/src/FileSystem.zig", "common/src/filesystem_c1_test.zig"]
    },
    "not_modified_by_r1_verified_vs_pre_snapshot": {
        rel: {
            "pre_sha256": pre["source_manifest_excluding_assets_cache_git"]["files"][rel]["sha256"],
            "post_sha256": post["source_manifest_excluding_assets_cache_git"]["files"][rel]["sha256"],
            "unchanged": pre["source_manifest_excluding_assets_cache_git"]["files"][rel]["sha256"] == post["source_manifest_excluding_assets_cache_git"]["files"][rel]["sha256"],
        }
        for rel in [
            "gamesv/src/logic/Scene.zig",
            "gamesv/src/logic/handlers/scene.zig",
            "gamesv/src/filesystem_c1_integration_test.zig",
        ]
    },
    "backup_manifest": backup_manifest,
    "backup_manifest_file": "E:/Zigrika-Work/reports/stage4b3-c1R1-prechange-backup-hashes.json",
    "r1_patch": {
        "path": "E:/Zigrika-Work/reports/stage4b3-c1R1-git-diff.patch",
        "baseline": "C1 baseline (backups/stage4b3-c1R1-prechange/files/<rel>)",
        "size_bytes": os.path.getsize(os.path.join(REP, "stage4b3-c1R1-git-diff.patch")),
        "sha256": sha(os.path.join(REP, "stage4b3-c1R1-git-diff.patch")),
        "note": "Pure R1 delta relative to the C1 baseline, in git unified diff format (--no-index --no-prefix), not a git diff against HEAD (HEAD still shows the full C0+C1+R1 accumulated worktree diff). Verified with patch -p1 --dry-run on a copy of the C1 baseline: exit 0 (c1R1-logs/r1-patch-apply-check.log).",
    },
    "source_manifest_pre_post": {
        "pre_count": pre["source_manifest_excluding_assets_cache_git"]["file_count"],
        "post_count": post["source_manifest_excluding_assets_cache_git"]["file_count"],
        "added": compare["source_manifest"]["added"],
        "removed": compare["source_manifest"]["removed"],
        "changed": compare["source_manifest"]["changed"],
    },
    "state_manifest": {"file_count": post["state_manifest"]["file_count"], "total_bytes": post["state_manifest"]["total_bytes"], "changed_vs_pre": bool(compare["state_manifest"]["changed"] or compare["state_manifest"]["added"] or compare["state_manifest"]["removed"])},
    "assets_stats_unchanged": compare["assets_stats"]["unchanged"],
    "processes_after": compare["processes"],
    "deliverables_sha256": {},
}
with open(os.path.join(REP, "stage4b3-c1R1-file-hashes.json"), "w", encoding="utf-8") as f:
    json.dump(file_hashes, f, ensure_ascii=False, indent=2)

# ---------------------------------------------------------------------------
# 5. git state before/after md
# ---------------------------------------------------------------------------
gs = compare["git"]
with open(os.path.join(REP, "stage4b3-c1R1-git-state-before-after.md"), "w", encoding="utf-8") as f:
    f.write("# Stage 4B-3-C1-R1 git 状态执行前后对照\n\n")
    f.write(f"- 生成时间：`{datetime.now().astimezone().isoformat()}`\n")
    f.write(f"- 工作副本：`{WORK}`；原始源码 `D:/Zigrika` 未触碰；HEAD 固定 `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`\n")
    f.write(f"- 前快照：`{pre['timestamp']}`（label `pre-c1R1`）\n- 后快照：`{post['timestamp']}`（label `post-c1R1`）\n\n")
    f.write("## 1. 前后一致项【已执行通过】\n\n")
    f.write(f"- HEAD：`{gs['pre_head']}` → `{gs['post_head']}`，一致：**{gs['head_unchanged']}**\n")
    f.write(f"- 分支：`{gs['pre_branch']}` → `{gs['post_branch']}`（未 commit、未 add、未 stash、未切分支）\n")
    f.write(f"- `git status --short` 前后完全相同（均为 C0 三 P0 修改 + C1 三修改 + 两个 C1 新增测试文件，R1 未新增或删除文件）：\n\n```\n")
    f.write("\n".join(gs["post_status_short"]) + "\n```\n\n")
    f.write("- 三 P0 受保护文件前后 SHA-256 一致：\n\n")
    for k, v in compare["p0_files"].items():
        f.write(f"  - `{k}`：`{v['post_sha256']}` → unchanged={v['unchanged']}\n")
    f.write("\n## 2. 发生的变化【已执行通过】\n\n")
    f.write(f"- worktree diff 哈希（`git diff` 相对 HEAD，含全部 C0+C1+R1 累积修改）：`{gs['pre_diff_sha256']}` → `{gs['post_diff_sha256']}`\n")
    f.write(f"- 源码清单（排除 `.git`/`.zig-cache`/`zig-out`/`assets`）：前 {compare['source_manifest']['pre_count']} 文件 → 后 {compare['source_manifest']['post_count']} 文件；新增 {compare['source_manifest']['added']}；删除 {compare['source_manifest']['removed']}；内容变化 {compare['source_manifest']['changed']}\n")
    f.write("- 即 R1 仅改动 `common/src/FileSystem.zig` 与 `common/src/filesystem_c1_test.zig`；`Scene.zig`、`handlers/scene.zig`、`filesystem_c1_integration_test.zig` 相对 R1 前快照字节不变（见 file-hashes.json `not_modified_by_r1_verified_vs_pre_snapshot`）。\n\n")
    f.write("## 3. 工作区外状态\n\n")
    f.write(f"- state 清单：前 {compare['state_manifest']['pre_count']} / 后 {compare['state_manifest']['post_count']} 文件，新增 {compare['state_manifest']['added']}、删除 {compare['state_manifest']['removed']}、变化 {compare['state_manifest']['changed']}\n")
    f.write(f"- assets 统计前后一致：**{compare['assets_stats']['unchanged']}**（file_count={post['assets_stats']['file_count']}, total_bytes={post['assets_stats']['total_bytes']}）\n")
    f.write(f"- 测试后进程匹配（`tasklist` + 关键词 `zigrika/cfgsv/loginsv/gamesv/helios/krsdk/wuthering/client-win64/launcher/qingzhou/wuwa`）：前 {compare['processes']['pre_count']} / 后 {compare['processes']['post_count']}，无遗留进程\n")
    f.write(f"- Zig 版本前后：`{compare['zig_version']['pre']}` / `{compare['zig_version']['post']}`\n")
    f.write("\n> 说明：`post-git-diff.patch` 是相对 HEAD 的工作树累积 diff（包含 C0 与 C1 阶段先前已交付且未提交的改动）；纯 R1 增量补丁是 `stage4b3-c1R1-git-diff.patch`（基线为 `backups/stage4b3-c1R1-prechange/files/` 保存的 C1 版本）。\n")

# ---------------------------------------------------------------------------
# 6. implementation report json + md
# ---------------------------------------------------------------------------
mod_files = file_hashes["modified_files"]
fi_sys = mod_files["common/src/FileSystem.zig"]
fi_test = mod_files["common/src/filesystem_c1_test.zig"]

report = {
    "stage": "4B-3-C1-R1",
    "title": "FileSystem 锁与缓存一致性修复实施报告（C1-R1）",
    "verdict": "PASS_SELF_CHECK_PENDING_INDEPENDENT_REVIEW",
    "generated_at": datetime.now().astimezone().isoformat(),
    "workcopy": WORK,
    "original_source": "D:/Zigrika",
    "original_source_touched": False,
    "fixed_head": "2f94ef5af65d4e8b3b09ab372d0bf576829cda81",
    "head_before": pre["git"]["head"],
    "head_after": post["git"]["head"],
    "head_unchanged": compare["git"]["head_unchanged"],
    "branch": post["git"]["branch"],
    "zig": {"version": post["zig_version"], "binary": "E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe"},
    "execution_window": {"pre_snapshot": pre["timestamp"], "post_snapshot": post["timestamp"]},
    "scope": {
        "authorized": "基于已完成的 C1 补丁，仅修复 ChatGPT 独立审查发现的 R1-01/R1-02/R1-03 三个问题及其直接关联测试；不重做 C1，不进入 C2。",
        "modified": ["common/src/FileSystem.zig", "common/src/filesystem_c1_test.zig"],
        "allowed_but_not_needed": ["gamesv/src/logic/Scene.zig", "gamesv/src/logic/handlers/scene.zig"],
        "not_modified": ["D:/Zigrika", "gamesv/src/network/Message.zig", "gamesv/src/network/Connection.zig", "gamesv/src/network_reliability_p0_test.zig", "gamesv/src/filesystem_c1_integration_test.zig", "any client file", "any state file"],
        "out_of_scope_changes": [],
        "no_commit_no_c2": True,
    },
    "prechange_backup": backup_manifest,
    "changes_summary": {
        "r1_01_lock_order": {
            "problem": "C1 held map_lock while waiting on a per-path file lock / performed disk IO under shared locks, and FileEntry carried both cache data and lock ownership; a FileLock holder calling readFile/writeFile/deleteFile could deadlock against a waiter acquiring the file lock first.",
            "fix": "Split FileEntry (reference-counted cached content) from PathLock (per-path mutex record). Strict lock order PathLock.mutex -> io_lock -> map_lock: only lockFile takes PathLock.mutex and it does so before io_lock/map_lock; readFile/writeFile/deleteFile/deleteTree only take io_lock then short map_lock sections; map_lock never covers disk IO. FileLock.unlock releases the entry lease before unlocking the path mutex, then drops the PathLock ref so a waiting thread always observes current refcounts and a freed PathLock is never touched. Active leases are tracked in active_leases (lease_id -> *PathLock) under map_lock so stale/copied FileLock values resolve safely. Re-entrant lockFile by the owning thread returns error.FileLockReentrant instead of self-deadlocking.",
            "lock_order_table": [
                "PathLock.mutex  (acquired only by lockFile, before io_lock/map_lock; never waited on while holding io_lock or map_lock)",
                "io_lock         (serializes disk IO + cache transitions; acquired by readFile/writeFile/deleteFile/deleteTree/lockFile)",
                "map_lock        (short metadata-only critical sections; never held across disk IO, never held while waiting for PathLock.mutex)",
            ],
            "disk_io_under_global_lock": "All disk IO happens under io_lock (needed to serialize cache/disk transitions), and never under map_lock. Diagnostics that take map_lock (debugCacheCount/debugCacheContains/debugPathLockCount) complete while a writer is blocked in a disk write (R1-T16). Disk IO is not performed while holding map_lock anywhere.",
        },
        "r1_02_write_file_failure": {
            "problem": "C1 writeFile mutated cache before disk write; a failed createFile/write could truncate or partially write the file while cache still served old content, and a coarse mtime could compare equal so later reads kept hitting stale cache.",
            "fix": "writeFile now preallocates all cache structures under map_lock before touching disk, then performs the disk write with map_lock released. On any disk failure, every existing cache entry for the path is detached unconditionally without allocation (so failure invalidation cannot itself fail on OOM and cannot depend on mtime change); later reads must go to disk. On success, cache is published only after disk write completes; with an active lease the old entry is detached and a fresh entry installed (lease keeps old content alive), otherwise content is replaced in place. cache_update_fail injection detaches existing entries and returns OOM. No sleep, retry or timestamp precision changes are used.",
        },
        "r1_03_lockfile_error_paths": {
            "problem": "C1 lock_fail was injected before cache entry creation and there was no explicit cleanup of a cache entry newly created by lockFile when a later lock/refresh step failed; unlock double-release could touch a stale pointer.",
            "fix": "lockFile acquires PathLock ref (via defer-guarded ownership), path mutex, io_lock, then builds/fetches the cache entry; lock_fail injection now happens after cache entry materialization. A defer guarantees that on any non-success exit the newly created cache entry (if still mapped and not detached) is detached, the path mutex is unlocked, io_lock is released and the PathLock ref is dropped. If the file disappears during initial stat/read or refresh, existing/new entries for the path are detached and null is returned. Success registers the lease in active_leases under map_lock with pre-reserved capacity. FileLock.unlock resolves the lease id in active_leases under map_lock first: repeated unlock (including through a copied FileLock) returns error.LockAlreadyReleased without dereferencing any Entry/PathLock pointer.",
        },
    },
    "requirements_answers": {
        "q1_deadlock_eliminated": {
            "answer": "是（在本次修改范围内）。",
            "details": "PathLock.mutex 只在 lockFile 中获取，且在获取 io_lock / map_lock 之前完成；任何函数都不会在持有 io_lock 或 map_lock 时等待 PathLock.mutex。原先 FileLock 持有期间调用 readFile/writeFile/deleteFile 会阻塞的原因是写/读路径也会进入同一把锁/共享锁；现在 holder 的 readFile/writeFile/deleteFile 只取 io_lock（不取 PathLock.mutex），等待者阻塞在 PathLock.mutex 上且不持有 io_lock/map_lock，因此 holder 可完成操作并最终 unlock，等待者随后前进。R1-T01/T02/T03 验证 readFile/writeFile/deleteFile 在等待者存在时完成；R1-T04/T06 验证多线程与取消/删除交错；R1-T16 验证磁盘 IO 期间 map_lock 可用。",
            "evidence": ["R1-T01", "R1-T02", "R1-T03", "R1-T04", "R1-T06", "R1-T16", "C1-F07(updated)"],
        },
        "q2_no_unnecessary_global_lock_during_disk_io": {
            "answer": "是。所有磁盘 IO 只持有 io_lock，不持有 map_lock；map_lock 仅用于短小的内存元数据临界区。",
            "details": "readFile/writeFile/deleteFile/deleteTree/lockFile 的磁盘 stat/open/read/write/delete 均在 io_lock 下、map_lock 之外完成。io_lock 是串行化磁盘与缓存一致性转换所必需的全局锁；没有在持有 map_lock 时做任何磁盘 IO。R1-T16 用 before_write_disk 钩子阻塞写者，期间 debugCacheCount 等需要 map_lock 的诊断调用成功返回，直接证明 map_lock 未被磁盘 IO 持有。",
            "evidence": ["R1-T16", "code inspection of readFile/writeFile/deleteFile/deleteTree/lockFile/makeDirAndWriteFile/statFileMtimeNs/readEntireFileAlloc"],
        },
        "q3_entry_cannot_be_destroyed_while_in_use": {
            "answer": "是。FileEntry 引用计数为 map 引用 1 + 每个活动 lease 1；只有 detached 且 refs 降到 0 才销毁。",
            "details": "detachEntryLocked/dropCachePrefixLocked/storeContentLocked 先从 map 移除并置 detached=true，再 releaseEntryRef 释放 map 引用；releaseEntryRef 在 prev==1 时断言 detached 后才 destroyEntry。活动 FileLock 持有额外 ref（lockFile 成功时 fetchAdd(1)，unlock 时 releaseEntryRef），因此写/删替换缓存时旧 entry 及内容不会被释放，lock.content 保持有效（C1-C07、R1-T05、R1-T15）。PathLock 有独立 refs（表查找 + 等待者 + 活动 lease）；unlock 经 active_leases 注册表解析 lease，释放 entry lease、解锁 mutex 后再 releasePathLockRef；无引用时才从 path_locks 移除并释放，deinit 断言 path_locks/active_leases 为空与 entry refs==1 且未 detached。",
            "evidence": ["R1-T05", "R1-T14", "R1-T15", "C1-C07", "C1-F08", "deinit assertions"],
        },
        "q4_stale_cache_after_write_failure": {
            "answer": "否，不可能再返回旧缓存。",
            "details": "写盘失败时 map_lock 下无条件 detach 该路径现有缓存条目（纯内存操作，不分配内存，不会因 OOM 半途失败），并且该失效不依赖 mtime 变化。之后的 readFile 缓存未命中，只能读磁盘。R1-T07 注入写失败（旧文件被截断并只写入 1 字节 'n'），验证缓存已不存在且再次读取得到 'n'；R1-T08 额外把磁盘 mtime 写回缓存前的旧值，验证即使 mtime 等于旧缓存 mtime 也不会命中，仍返回 'n'。R1-T10 验证成功写盘但缓存更新失败（含活动 lease）时 map 中不保留旧条目、lease 内容保持旧值；R1-T09 验证成功写后盘/缓存一致。",
            "evidence": ["R1-T07", "R1-T08", "R1-T09", "R1-T10", "C1-C09", "C1-C10"],
        },
        "q5_lockfile_error_paths_release_everything": {
            "answer": "是。所有 lockFile 失败路径释放路径锁、路径锁 ref、io_lock、map_lock，并清理本次新建的缓存条目，不留无效缓存条目。",
            "details": "lockFile 中 path_ref_owned 由 defer 守卫（先前 errdefer 在 return null 路径泄漏已修正）；mutex_held 由 defer 解锁；io_lock 由 defer 解锁；非成功退出时 defer 检查 created_entry：若仍映射且未 detach 则 detachEntryLocked。失败覆盖：validateStatePath 失败、FileLockReentrant、path mutex lock 取消、io_lock lock 取消、初次 stat/文件缺失（return null）、读盘失败、lock_fail 注入（在建条目之后）、刷新 stat 报错/文件消失、刷新读盘失败/消失、storeContentLocked OOM、active_leases.ensureUnusedCapacity OOM。R1-T12 验证 lock_fail 后 cacheCount==0、pathLockCount==0、created==destroyed；R1-T13 用钩子在锁获取期间从磁盘删除文件，覆盖全新条目与已有缓存两子场景，均返回 null 且无残留；R1-T14 重复 unlock（包括带 replace_with）返回 LockAlreadyReleased、不重复释放、不写盘；R1-T15 detach 后最后一个 lease 释放恰好销毁一次；C1-F06 的 OOM 扫描加入 cacheCount/pathLockCount/created==destroyed 断言。",
            "evidence": ["R1-T12", "R1-T13", "R1-T14", "R1-T15", "C1-F06(extended)", "C1-L04", "C1-L05"],
        },
        "q6_new_concurrency_tests_verify_ordering": {
            "answer": "是。新增并发测试全部通过显式同步屏障/钩子事件协调线程时序，不使用 sleep 碰运气。",
            "details": "同步机制：PathWaitSignal（在 .path_lock_wait_begin 钩子中 post 信号量，主线程 wait 确认等待者已到达且阻塞在路径锁之前）；BlockingWriteHook（在 .before_write_disk 钩子中 post 并 waitUncancelable 阻塞写者，主线程此时检查 map_lock 可用性）；DeleteOnLockRefreshHook（在 .before_lock_refresh 钩子中直接删除磁盘文件，精确模拟锁获取期间文件消失）；R1MixedCtx 使用 Io.Semaphore 作为起跑屏障让 4 个线程同时开始。线程通过 io.concurrent 创建并用 await/cancel 控制完成或取消。C1-F07 原有 Io.sleep(io, 30ms) 同步已被替换为 PathWaitSignal 事件同步，其断言也从“writer 阻塞在 map_lock 上被取消”（编码了死锁隐患的旧设计）改为“等待者不持 map_lock，writer 可完成”。",
            "evidence": ["R1-T01..R1-T16 source", "C1-F07 updated", "16/16 x 10 repeat runs + 1/1 C1-F07 x 10 + 49/49 x 5 = 25 runs all passed"],
        },
        "q7_c0_p0_three_files_byte_identical": {
            "answer": "是。",
            "details": "三文件执行前后与 C0/C1 既定 SHA-256 完全一致：" + "; ".join(f"{k}={v['post_sha256']}" for k, v in file_hashes["p0_protected_files"].items()),
            "evidence": ["pre-snapshot.json", "post-snapshot.json", "pre-post-compare.json"],
        },
        "q8_no_out_of_scope_changes": {
            "answer": "未发现越权改动。",
            "details": "相对 R1 前快照，源码清单仅 common/src/FileSystem.zig 与 common/src/filesystem_c1_test.zig 内容变化，无新增/删除文件；Scene.zig、handlers/scene.zig、filesystem_c1_integration_test.zig 字节不变；D:/Zigrika、客户端、state、assets、代理/网络配置均未触碰；未 commit、未切分支、未启动服务端/客户端、未进 C2。",
            "evidence": ["pre-post-compare.json", "file-hashes.json", "post-snapshot.json processes=0, state unchanged, assets unchanged"],
        },
    },
    "implementation_corrections": [
        {"id": "R1-FIX-1", "what": "lockFile path_lock ref defer", "reason": "errdefer 只在 error 返回时触发，而 lockFile 在文件缺失时 return null（非 error），会泄漏 PathLock 引用并触发 deinit 断言失败。改为 var path_ref_owned = true; defer if (path_ref_owned) fs.releasePathLockRef(path_lock); 成功前置 false。", "status": "fixed during implementation; C1-F07/R1-T13 passed afterwards"},
        {"id": "R1-FIX-2", "what": "C1-F07 同步方式与断言更新", "reason": "原测试依赖 Io.sleep(io, 30ms) 同步竞态，且断言 writer 阻塞在 map_lock 上被取消——该断言编码了有死锁隐患的旧锁设计。R1 要求不允许仅靠 sleep，且新锁序下等待者不持 map_lock。改为 PathWaitSignal 钩子事件同步，断言 writer 可完成而等待者保持阻塞，并保留取消等待路径覆盖。", "status": "updated test, no C1 coverage deleted; 10x repeat passed"},
        {"id": "R1-FIX-3", "what": "R1-T08 mtime 还原 API", "reason": "初始用 Io.Dir.setTimestamps 在 Zig 0.16 Windows 上触发 @panic(\"TODO implement dirSetTimestamps windows\")；改用 root.tmp.dir.openFile(..., .{ .mode = .read_write }) 得到的 Io.File.setTimestamps（Windows 已实现 NtSetInformationFile）还原 modify_timestamp，access_timestamp 保持 unchanged。", "status": "fixed; R1-T08 passed"},
        {"id": "R1-FIX-4", "what": "重复 unlock 与 PathLock 生命周期设计", "reason": "最初通过 retired_path_locks 永久保留已释放的 PathLock 以避免 stale FileLock 的 unlock 解引用已释放内存，但这会让 PathLock 泄漏。改为 active_leases 注册表（lease_id -> *PathLock，map_lock 保护）：unlock 先在注册表查找 lease_id，找不到立即返回 error.LockAlreadyReleased，不触碰任何 Entry/PathLock 指针，因此 PathLock 可在最后一个 ref 释放时安全销毁，deinit 以 path_locks/active_leases 为空断言校验。", "status": "implemented; R1-T14/R1-T15 passed"},
        {"id": "R1-FIX-5", "what": "lock_fail 注入点后移", "reason": "C1 的 lock_fail 在函数入口检查，无法验证“新建缓存条目后锁获取失败”的清理路径。R1 移到缓存条目创建之后（before_lock_refresh 之前），由 defer 清理新条目；R1-T12 验证 cache 与 path lock 全部清零，C1-F06 OOM 扫描也加入对应断言。", "status": "implemented; R1-T12/C1-F06 passed"},
    ],
    "tests": {
        "groups": {k: {kk: vv for kk, vv in v.items() if kk != "test_names"} | {"test_names": v["test_names"]} for k, v in tests.items()},
        "all_passed": test_results["all_tests_passed"],
        "repeat_runs": {"total": repeat["total_runs"], "all_passed": repeat["all_passed"], "groups": {"R1-T filter (16 tests)": {"iterations": 10, "result": "16/16 passed each"}, "C1-F07": {"iterations": 10, "result": "1/1 passed each"}, "full unit (49 tests)": {"iterations": 5, "result": "49/49 passed each"}}, "record": "c1R1-logs/repeat-runs.json"},
    },
    "builds": {n: runs[n] for n in ["build_default", "build_default_summary", "build_fresh_isolated"]},
    "fmt_check": test_results["fmt_checks"],
    "evidence_classification": {
        "executed_and_passed": ["49/49 C1-R1 unit tests", "17/17 C1 Scene integration", "76/76 C0 P0", "61/61 Session Supervisor", "8/8 Central Transport", "21/21 KCP Transport", "72/72 Buff Timer Scheduler", "default zig build exit 0", "default zig build --summary all 7/7", "isolated-cache full build 7/7 compiled from empty cache", "25/25 repeat runs", "fmt --check LF-normalized current/baseline exit 0; CRLF worktree/base both exit 1 due to line endings only", "pre/post snapshots: HEAD/P0/state/assets/process unchanged, only 2 expected source files changed"],
        "static_inspection_only": ["lock order review across readFile/writeFile/deleteFile/deleteTree/lockFile/unlock/acquirePathLock/releasePathLockRef/storeContentLocked/detachEntryLocked/dropCachePrefixLocked", "lifecycle refcount reasoning"],
        "design_inference": [],
        "not_verified": ["no real client/game integration or long-duration stress beyond the recorded repeat runs", "no Windows filesystem crash-consistency / power-loss testing (out of scope for this stage)"],
    },
    "before_after": compare,
    "rollback": {
        "how": "恢复 C1 基线两文件：copy E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/files/common/src/FileSystem.zig -> workcopy common/src/FileSystem.zig; copy .../files/common/src/filesystem_c1_test.zig -> workcopy common/src/filesystem_c1_test.zig. 两个文件均为完整文件备份，SHA-256 已记录（见 modified_files.c1_baseline_backup）。无其他 R1 新增文件，无数据/配置迁移。",
        "inverse_patch": "stage4b3-c1R1-git-diff.patch 为 git 统一 diff（保留原始 CRLF/LF 字节），已在 C1 基线的副本上以 patch -p1 --dry-run 验证可干净应用（exit 0，见 c1R1-logs/r1-patch-apply-check.log）；反向可用 patch -R。",
    },
    "deliverables": [
        "E:/Zigrika-Work/reports/stage4b3-c1R1-implementation-report.md",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-implementation-report.json",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-git-diff.patch",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-file-hashes.json",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-git-state-before-after.md",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-new-tests-log.txt",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-regression-tests-log.txt",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-build-log.txt",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-prechange-backup-hashes.json",
        "E:/Zigrika-Work/reports/stage4b3-c1R1-test-results.json",
        "E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/ (backup files + backup-manifest.json)",
        "E:/Zigrika-Work/reports/c1R1-logs/ (raw runner logs, snapshots, repeat-runs.json, pre-post-compare.json)",
    ],
    "known_limitations": [
        "This report is a self-check; final acceptance depends on independent review.",
        "io_lock remains a global lock serializing disk IO and cache transitions; the fix removes the lock-order cycle and keeps map_lock out of disk IO, it does not claim to introduce fine-grained per-path IO concurrency (out of scope for R1).",
        "Concurrency validation is bounded to the recorded repeat runs and fault injection; no OS-level crash/power-loss testing was performed.",
    ],
    "stop_state": "Stopped after producing deliverables. No git commit/add/stash/checkout; no client/server launched; no cache/backup/report cleanup; did not enter C2.",
}
with open(os.path.join(REP, "stage4b3-c1R1-implementation-report.json"), "w", encoding="utf-8") as f:
    json.dump(report, f, ensure_ascii=False, indent=2)

# markdown
md = []
md.append("# Stage 4B-3-C1-R1 实施报告：FileSystem 锁与缓存一致性修复\n")
md.append("- 阶段：4B-3-C1-R1（仅修复独立审查发现的 R1-01/R1-02/R1-03，不含 C2、不含客户端联调或战斗测试）")
md.append(f"- 工作副本：`{WORK}`")
md.append("- 原始源码：`D:/Zigrika`（严禁修改，本阶段未触碰）")
md.append(f"- 固定 HEAD / 分支：`{post['git']['head']}` / `{post['git']['branch']}`（执行前后一致）")
md.append(f"- Zig：`0.16.0`（`E:/Zigrika-Work/toolchain/zig-0.16.0/zig.exe`）")
md.append(f"- 执行窗口：`{pre['timestamp']}`（前快照）至 `{post['timestamp']}`（后快照）")
md.append("- 本报告判定：**PASS（自检结论，待独立审查）**")
md.append("\n> 证据分类约定：每项结论标注 **【已执行通过】**、**【仅静态检查】**、**【设计推断】**、**【尚未验证】** 或 **【失败后已修复】**。\n")
md.append("---\n")
md.append("## 1. 授权范围与边界\n")
md.append("- 仅基于已完成 C1 补丁修复 ChatGPT 独立审查发现的三个问题及其直接关联测试；未重做 C1，未进入 C2。")
md.append("- 实际修改文件：`common/src/FileSystem.zig`、`common/src/filesystem_c1_test.zig`。授权允许但未修改：`gamesv/src/logic/Scene.zig`、`gamesv/src/logic/handlers/scene.zig`。")
md.append("- 未修改三 P0 受保护文件、D:/Zigrika、客户端文件、state 数据、代理/hosts/防火墙/VM/网卡/注册表。")
md.append("- 未联网下载或更新依赖；未启动游戏客户端/Helios/KRSDK/Launcher；未启动 cfgsv/loginsv/gamesv 监听进程；未执行 clear-all；未 commit/push/切换分支；未开始 C2。")
md.append("- 写入位置仅：工作副本两个文件、`E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/`、`E:/Zigrika-Work/reports/` 与 `reports/c1R1-logs/` 及隔离构建目录。\n")
md.append("## 2. 执行前保护与基线核验\n")
md.append("**【已执行通过】**\n")
md.append("- 修改前备份：`E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/files/` 保存 C1 版本两文件，`backup-manifest.json` 记录路径、大小、SHA-256（备份与原文件一致）：")
md.append(f"  - `common/src/FileSystem.zig`（C1 基线）：{fi_sys['c1_baseline_backup']['size_bytes']} B，`{fi_sys['c1_baseline_backup']['sha256']}`")
md.append(f"  - `common/src/filesystem_c1_test.zig`（C1 基线）：{fi_test['c1_baseline_backup']['size_bytes']} B，`{fi_test['c1_baseline_backup']['sha256']}`")
md.append("- 报告目录副本：`stage4b3-c1R1-prechange-backup-hashes.json`。")
md.append(f"- 前快照 `c1R1-logs/pre-snapshot.json`：HEAD 正确、分支 master、源码 {compare['source_manifest']['pre_count']} 文件、state {compare['state_manifest']['pre_count']} 文件、进程 0；三 P0 哈希与 C0/C1 既定值一致。\n")
md.append("## 3. 三个问题的修复内容（逐项）\n")
md.append("### 3.1 R1-01 消除 `map_lock` 与文件锁死锁\n")
md.append("**【已执行通过】+【仅静态检查】**\n")
md.append("- 对象拆分：`FileEntry` 只承载缓存内容与引用计数（`*FileEntry` 堆分配，`refs` = map 1 + 每个 lease 1，`detached` 原子标记）；新增独立每路径锁记录 `PathLock`（`path`、`mutex: Io.Mutex`、`refs`、`active_lease_id`、`owner_thread`）。")
md.append("- 锁顺序（全文件审查）：**`PathLock.mutex` → `io_lock` → `map_lock`**。")
md.append("  - `PathLock.mutex` 只在 `lockFile` 获取，且在获取 `io_lock` / `map_lock` 之前完成；任何代码都不会在持有 `io_lock` 或 `map_lock` 时等待 `PathLock.mutex`。")
md.append("  - `lockFile` 主路径：`acquirePathLock`（短 `map_lock`，仅查表/建记录）→ 同线程重入检查（返回 `error.FileLockReentrant`）→ `path_lock.mutex.lock(io)` → `io_lock.lock` → 缓存快照/建条目/刷新 → `map_lock` 注册 lease；期间 `map_lock` 只用于短临界区。")
md.append("  - `readFile`/`writeFile`/`deleteFile`/`deleteTree` 只取 `io_lock`，随后只取短 `map_lock`；它们从不获取 `PathLock.mutex`，因此持锁者（FileLock holder）在持锁期间调用它们不会被等待同一路径锁的线程阻塞。")
md.append("  - 磁盘 IO（stat/open/read/write/delete）全部在 `io_lock` 下、`map_lock` 之外执行；`map_lock` 下不做任何磁盘 IO。")
md.append("  - `FileLock.unlock`：先在 `map_lock` 下从 `active_leases(lease_id → *PathLock)` 解析 lease；随后先 `releaseEntryRef(entry)` 释放 lease 引用，再 `path_lock.mutex.unlock`，最后 `releasePathLockRef`；保证下一个持锁者看到最新 refs；若带 `replace_with`，在释放后调用 `writeFile`（不持路径锁）。")
md.append("  - `PathLock` refs = 表查找 + 每个等待者/活动 lease；`releasePathLockRef` 在最后一个 ref 时断言 `active_lease_id==0` 后从表移除并释放；`deinit` 断言 `path_locks`/`active_leases` 空。")
md.append("- 生命周期与竞争：每个 `FileEntry` 仅在 `detached && refs==0` 时销毁（`releaseEntryRef` 在 `prev==1` 时断言 `detached` 后 `destroyEntry`），保证活动 lease 使用中的 Entry 不会被释放；重复 `unlock`/stale `FileLock` 通过 `active_leases` 注册表在解引用任何指针前返回 `error.LockAlreadyReleased`（不依赖悬空内存）；`io_lock` 串行化所有缓存/磁盘状态转换，`map_lock` 下所有转换均为内存操作。\n")
md.append("### 3.2 R1-02 `writeFile` 失败后的缓存一致性\n")
md.append("**【已执行通过】+【仅静态检查】**\n")
md.append("- 分阶段实现：先在 `map_lock` 下预分配所有缓存结构（新内容 dup、所需 entry、必要时 `ensureUnusedCapacity`），释放 `map_lock` 后再写盘（`createDirPath` → 可测试钩子 → `createFile` → `writeStreamingAll`）。")
md.append("- 磁盘写失败（包括 `createFile` 截断旧文件后失败、部分写入后失败）：在 `map_lock` 下**无条件 detach 该路径现有缓存条目**（`detachEntryLocked` 为纯内存释放引用，不分配内存，不依赖 mtime 变化，不会因 OOM 无法完成）；预分配资源由 defer 释放。之后 `readFile` 不可能命中旧缓存，必须回读磁盘。")
md.append("- 磁盘写成功：读磁盘 mtime 后在 `map_lock` 下发布缓存——有活动 lease 时 detach 旧 entry 并挂入预建 fresh entry（旧内容由 lease 保活），无 lease 时原位替换内容与 mtime；未命中路径挂入预建 pending entry。`cache_update_fail` 注入时 detach 现有条目并返回 OOM。")
md.append("- 未采用 sleep/延迟重试/提高时间精度；失效是确定性的。\n")
md.append("### 3.3 R1-03 `lockFile` 错误路径\n")
md.append("**【已执行通过】+【仅静态检查】**\n")
md.append("- `path_ref_owned` defer 守卫 `PathLock` 引用（覆盖 `return null` 等非 error 退出）；`mutex_held` defer 解锁路径锁；`io_lock` defer 解锁。")
md.append("- `created_entry` 记录本次新建并插入 map 的条目；非成功退出时 defer 在 `map_lock` 下若该条目仍映射且未 detach 则 `detachEntryLocked`，随后释放引用并销毁。")
md.append("- `lock_fail` 注入点移到缓存条目创建之后（`before_lock_refresh` 之前），用于验证“新建缓存条目后锁失败”的清理。")
md.append("- 覆盖失败路径：路径校验失败、重入拒绝、路径锁获取取消、`io_lock` 获取取消、初次 stat 返回缺失（`return null`）、读盘失败、`lock_fail`、刷新 stat 报错/文件消失、刷新读盘失败/消失、`storeContentLocked` OOM、`active_leases.ensureUnusedCapacity` OOM。")
md.append("- `lockFile` 刷新发现文件 mtime 变化时通过 `storeContentLocked` 更新缓存（有 activity lease 时替换 entry），若返回的 `stored != entry` 同步更新 `created_entry` 以便失败时清理正确对象。\n")
md.append("## 4. 测试：新增、修改与覆盖矩阵\n")
md.append("新增 16 个 R1 用例（`R1-T01`..`R1-T16`），总数从 C1 的 33 增至 49；未删除任何已有 C1 测试。\n")
md.append("### 4.1 同步机制（不使用 sleep 碰运气）**【已执行通过】**\n")
md.append("- `PathWaitSignal`：测试钩子在 `.path_lock_wait_begin` post 信号量，主线程 `wait` 确认等待者已到达且阻塞在路径锁之前、不持有 `map_lock`。")
md.append("- `BlockingWriteHook`：在 `.before_write_disk` post 并阻塞写者，主线程检查 `map_lock` 可用性。")
md.append("- `DeleteOnLockRefreshHook`：在 `.before_lock_refresh` 从磁盘删除目标文件，精确模拟“锁获取期间文件消失”。")
md.append("- `R1MixedCtx` + `Io.Semaphore` 起跑屏障：4 线程同时开始混合 lock/read/write。")
md.append("- `C1-F07`：原有 `Io.sleep(io, 30ms)` 同步移除，改为 `PathWaitSignal` 事件同步；旧断言“writer 阻塞在 map_lock 上被取消”编码了有死锁隐患的旧设计，更新为“等待者不持 map_lock，writer 可完成”。\n")
md.append("### 4.2 用例矩阵\n")
md.append("| 用例 | 覆盖问题 | 验证内容 | 结果 |")
md.append("| --- | --- | --- | --- |")
rows = [
 ("R1-T01", "R1-01", "B 持 FileLock，A 等同一路径锁；B 执行 readFile 必须完成（钩子事件同步）", "PASS"),
 ("R1-T02", "R1-01", "B 持 FileLock，A 等待；B 执行 writeFile 必须完成", "PASS"),
 ("R1-T03", "R1-01", "B 持 FileLock，A 等待；B 执行 deleteFile 完成，随后等待者 lockFile 得 null", "PASS"),
 ("R1-T04", "R1-01/03", "多线程（4×15 次）对同路径并发 lockFile/readFile/writeFile，计数与内容一致", "PASS"),
 ("R1-T05", "R1-01/03", "持 FileLock 期间 deleteTree：entry detach 不销毁，unlock 后恰好销毁一次", "PASS"),
 ("R1-T06", "R1-01/03", "并发锁获取、取消、删除与重建交错（同步屏障，取消后无 lease 泄漏）", "PASS"),
 ("R1-T07", "R1-02", "写失败（截断+1 字节）后缓存已删除，后续读取返回磁盘部分内容而非旧缓存", "PASS"),
 ("R1-T08", "R1-02", "写失败且人为还原 mtime 与旧缓存相同，仍识别失效并返回磁盘新内容", "PASS"),
 ("R1-T09", "R1-02", "写成功后盘与缓存一致，后续读命中新内容", "PASS"),
 ("R1-T10", "R1-02", "活动 lease 下缓存更新失败：map 中无旧条目，lease 内容保持旧值，无泄漏", "PASS"),
 ("R1-T11", "R1-02", "deleteFile 失败保留缓存；deleteTree 失败清空缓存且盘可重读（明确契约）", "PASS"),
 ("R1-T12", "R1-03", "新建缓存条目后注入锁失败：cacheCount=0、pathLockCount=0、created==destroyed==1", "PASS"),
 ("R1-T13", "R1-03", "文件锁获取期间文件消失（fresh 与 cached 两子场景）：返回 null，锁与引用全释放", "PASS"),
 ("R1-T14", "R1-03", "重复 unlock（含带 replace_with 的复制 FileLock）：返回 LockAlreadyReleased、不写盘、计数不变", "PASS"),
 ("R1-T15", "R1-03", "detach 后最后一个 lease 释放时 Entry 恰好销毁一次", "PASS"),
 ("R1-T16", "R1-01", "磁盘写被钩子阻塞期间 map_lock 可用（诊断调用成功返回）", "PASS"),
]
for r in rows:
    md.append(f"| `{r[0]}` | {r[1]} | {r[2]} | **{r[3]}** |")
md.append("\n既有 C1 测试的修改：`C1-F07` 改为事件同步并更新断言（见 4.1）；`C1-F06` 的 OOM 分配失败扫描由 8 个点扩展到 14 个点并新增失败后 `debugCacheCount()==0`、`debugPathLockCount()==0`、`created==destroyed` 断言（覆盖 `lockFile` 新建条目后 OOM 清理）。其余 C1 测试未改动。\n")
md.append("## 5. 测试与构建结果\n")
md.append("### 5.1 测试组（全部最终代码状态）**【已执行通过】**\n")
md.append("| 测试组 | 期望 | 实际 | 退出码 | 日志 |")
md.append("| --- | --- | --- | --- | --- |")
for k, g in test_groups.items():
    t = tests[k]
    md.append(f"| {k} | {g['expected']} | {t['reported_total']} | {t['exit_code']} | `{os.path.basename(t['log'])}` |")
md.append("\n### 5.2 并发/新测试重复运行 **【已执行通过】**\n")
md.append(f"- 总计 {repeat['total_runs']} 次，全部通过（all_passed={repeat['all_passed']}）：")
md.append("  - `--test-filter R1-T`（16 个 R1 用例）：10 次，每次 16/16 通过。")
md.append("  - `--test-filter C1-F07`：10 次，每次 1/1 通过。")
md.append("  - 完整 49 用例：5 次，每次 49/49 通过。")
md.append("- 记录文件：`c1R1-logs/repeat-runs.json`；每次原始输出：`c1R1-logs/repeat-<group>-NN.log`。\n")
md.append("### 5.3 构建 **【已执行通过】**\n")
for n, label in [("build_default", "普通 `zig build`"), ("build_default_summary", "`zig build --summary all`"), ("build_fresh_isolated", "隔离缓存完整构建（空 cache/global-cache，输出到 c1r1-fresh-out）")]:
    r = runs[n]
    tail = open(r["stderr_log"], encoding="utf-8", errors="replace").read().strip().splitlines()
    summary_line = tail[0] if tail else ""
    md.append(f"- {label}：exit={r['exit_code']}，耗时 {r['duration_seconds']}s，{summary_line}")
md.append("  - 隔离构建输出：3 个可执行均从空缓存真实重新编译（`compile exe ... success 57s`），未用缓存命中冒充构建。\n")
md.append("### 5.4 格式检查 **【已执行通过】**\n")
md.append("- `common/src/FileSystem.zig`（工作树 CRLF）：`zig fmt --check` exit 1；C1 基线备份（同为 CRLF）也 exit 1；两者 LF 归一化副本均 exit 0 → 失败仅由仓库 CRLF 行尾导致，R1 未引入格式漂移。")
md.append("- `common/src/filesystem_c1_test.zig`（LF）：`zig fmt --check` exit 0；C1 基线备份（LF）exit 0。")
md.append("- 未修改的 `Scene.zig`、`handlers/scene.zig`（CRLF）exit 1 与基线一致；`filesystem_c1_integration_test.zig` exit 0。\n")
md.append("## 6. 实现期间的失败与修正（如实记录）\n")
for c in report["implementation_corrections"]:
    md.append(f"- **{c['id']}**（{c['status']}）：{c['what']} — {c['reason']}")
md.append("\n> 正式日志化运行中未出现失败：所有 49+17+76+61+8+21+72 用例、3 次构建、格式检查与 25 次重复运行均按预期结束。\n")
md.append("## 7. 必须明确回答的 8 个问题\n")
qa = [
 ("1. 是否彻底消除了 `map_lock` 与文件锁的死锁条件？", "q1_deadlock_eliminated"),
 ("2. 是否所有磁盘 IO 都避免了不必要的全局锁持有？", "q2_no_unnecessary_global_lock_during_disk_io"),
 ("3. FileEntry 是否可能在仍被使用时销毁？", "q3_entry_cannot_be_destroyed_while_in_use"),
 ("4. 写入失败后是否可能继续读取旧缓存？", "q4_stale_cache_after_write_failure"),
 ("5. `lockFile` 所有错误路径是否释放完整？", "q5_lockfile_error_paths_release_everything"),
 ("6. 新增并发测试是否真正验证了指定竞争时序？", "q6_new_concurrency_tests_verify_ordering"),
 ("7. C0 三文件是否字节级不变？", "q7_c0_p0_three_files_byte_identical"),
 ("8. 是否存在任何超出 C1-R1 授权范围的改动？", "q8_no_out_of_scope_changes"),
]
for q, key in qa:
    a = report["requirements_answers"][key]
    md.append(f"### {q}\n")
    md.append(f"**答案：{a['answer']}**\n")
    md.append(a["details"] + "\n")
    md.append(f"证据：{', '.join(a['evidence'])}。\n")
md.append("## 8. 修改文件、哈希与回滚\n")
md.append("| 文件 | C1 基线（大小 / SHA-256） | R1 后（大小 / SHA-256） |")
md.append("| --- | --- | --- |")
for rel, info in mod_files.items():
    b = info["c1_baseline_backup"]; a = info["r1_after"]
    md.append(f"| `{rel}` | {b['size_bytes']} B / `{b['sha256']}` | {a['size_bytes']} B / `{a['sha256']}` |")
md.append("\n- 纯 R1 补丁：`stage4b3-c1R1-git-diff.patch`（基线为 C1 版本，非相对 HEAD；完整哈希见 `stage4b3-c1R1-file-hashes.json`）。")
md.append("- 回滚：从 `E:/Zigrika-Work/backups/stage4b3-c1R1-prechange/files/` 复制两文件覆盖工作副本即可回到 C1 基线；无其他 R1 新增文件、无数据迁移。\n")
md.append("## 9. 执行前后状态与证据分类\n")
md.append("**【已执行通过】**\n")
md.append(f"- HEAD 不变、分支不变、`git status` 项集合不变；三 P0 SHA-256 前后一致；state 清单 {compare['state_manifest']['pre_count']} 文件零变化；assets 统计零变化；进程匹配前后均为 0；源码清单仅两文件内容变化。详见 `stage4b3-c1R1-git-state-before-after.md` 与 `c1R1-logs/pre-post-compare.json`。\n")
md.append("- 【已执行通过】：全部测试组、重复运行、三次构建、格式检查、前后快照对比。")
md.append("- 【仅静态检查】：锁顺序审查、引用计数/生命周期推导、各错误路径代码审查。")
md.append("- 【尚未验证】：真实客户端/游戏联调、长时间压力测试、OS 崩溃/掉电级磁盘一致性（均超出本阶段范围）。\n")
md.append("## 10. 已知限制与停止状态\n")
md.append("- 本报告为自检结论，最终接受取决于独立审查。")
md.append("- `io_lock` 仍为串行化磁盘 IO 与缓存转换的全局锁；本次修复解决锁序循环并把 `map_lock` 移出磁盘 IO，不声称引入细粒度每路径 IO 并发（超出 R1 范围）。")
md.append("- 并发验证限于已记录的重复运行与故障注入，未做 OS 级崩溃测试。")
md.append("- **已停止**：交付物已生成；未 commit/add/stash/checkout/切分支；未启动任何服务端或客户端；未清理缓存/备份/报告；未进入 C2。等待 ChatGPT 审查与用户授权。\n")
md.append("## 11. 交付物清单\n")
for d in report["deliverables"]:
    md.append(f"- `{d}`")
with open(os.path.join(REP, "stage4b3-c1R1-implementation-report.md"), "w", encoding="utf-8") as f:
    f.write("\n".join(md) + "\n")

# fill deliverables hashes (excluding file-hashes itself, which would be self-referential)
for rel in out_rels:
    if rel == "stage4b3-c1R1-file-hashes.json":
        continue
    p = os.path.join(REP, rel)
    if os.path.exists(p):
        file_hashes["deliverables_sha256"][rel] = {"size_bytes": os.path.getsize(p), "sha256": sha(p)}
file_hashes["note"] = "deliverables_sha256 excludes stage4b3-c1R1-file-hashes.json itself (self-referential hash); all other deliverables listed."
with open(os.path.join(REP, "stage4b3-c1R1-file-hashes.json"), "w", encoding="utf-8") as f:
    json.dump(file_hashes, f, ensure_ascii=False, indent=2)

print(json.dumps({"tests_all_passed": test_results["all_tests_passed"], "tests": {k: (v["reported_total"], v["exit_code"]) for k, v in tests.items()}, "repeat": (repeat["total_runs"], repeat["all_passed"]), "report_bytes": os.path.getsize(os.path.join(REP, "stage4b3-c1R1-implementation-report.md")), "report_json_bytes": os.path.getsize(os.path.join(REP, "stage4b3-c1R1-implementation-report.json")), "patch_sha": file_hashes["r1_patch"]["sha256"]}, ensure_ascii=False, indent=2))
