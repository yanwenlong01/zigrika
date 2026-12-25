# Zigrika Stage 4B-3-C1-R1 Review Archive

> **This branch is an archival / independent-review branch only. It is NOT a merge branch.
> Archiving does NOT mean C1-R1 has passed acceptance. C2 has NOT been started.**

## Repositories and baseline

- Original repository: https://github.com/shilonyin/zigrika (untouched)
- Personal Fork: https://github.com/yanwenlong01/zigrika
- Fixed baseline commit (the sole parent of the archive commit): `2f94ef5af65d4e8b3b09ab372d0bf576829cda81`
- Review branch: `review/stage4b3-c1-r1`
- Local working copy `E:/Zigrika-Work/zigrika` was NOT modified: no source edits, no branch switch, no commit, no reset/checkout/clean/stash.
- Original source `D:/Zigrika` was NOT modified.

## C1 vs C1-R1

- **C1**: initial FileSystem concurrency/cache implementation; adds `common/src/filesystem_c1_test.zig`, `gamesv/src/filesystem_c1_integration_test.zig` and updates `common/src/FileSystem.zig`, `gamesv/src/logic/Scene.zig`, `gamesv/src/logic/handlers/scene.zig`.
- **C1-R1**: fixes three independent-review findings on top of C1 (R1-01 `map_lock`/file-lock deadlock elimination via separated `PathLock` and lock order `PathLock.mutex -> io_lock -> map_lock`; R1-02 `writeFile` failure cache invalidation independent of mtime; R1-03 `lockFile` error-path cleanup of newly created cache entries). Only `common/src/FileSystem.zig` and `common/src/filesystem_c1_test.zig` changed relative to C1.

## Original patches (byte-for-byte, never confused)

| Patch | Size (bytes) | SHA-256 |
| --- | ---: | --- |
| `patches/stage4b3-c1-git-diff.patch` | 93641 | `5127161c37c6630909ed85ec3668b364481c77f27869374a4621c8f05ea68841` |
| `patches/stage4b3-c1R1-git-diff.patch` | 69406 | `a88ffc8c5fb951af54dbf4fd8976b09def6c44c33045b52e952f11c4ddc01329` |

## C0 protected P0 files (byte-for-byte)

| File | SHA-256 |
| --- | --- |
| `source/c0-p0/gamesv/src/network/Message.zig` | `e28397a0c1016d83808fdb59597e19113b43c2469a67fe853002a48a3ed4e6ba` |
| `source/c0-p0/gamesv/src/network/Connection.zig` | `5d06eca49380048bc8b04d8ff2c29206c1d407888dfb2684722fa4b59156fea3` |
| `source/c0-p0/gamesv/src/network_reliability_p0_test.zig` | `4154569586d7bc4f6b069dbbafbdaa29f6320e0cdd30be36a207fb7dcbb61ba5` |

## Inventory

- Total archived files under `audit/stage4b3-c1-r1/`: **213** (including this README and `hashes/upload-manifest.json`).
- `c1R1-logs/`: **100** raw log/result files, **548946** bytes total (all raw files from `reports/c1R1-logs/` excluding the 3 `.py` helper scripts; those scripts are preserved verbatim in `backups/c1R1-logs-scripts/` so the source directory has 103 files / 611414 bytes in total).
- Full per-file local SHA-256 and expected git blob SHA-1 table: `hashes/upload-manifest.json`.

## Status

- C1-R1 self-check: 49/49 FileSystem unit tests, 17/17 Scene integration, 76/76 C0 P0, 4 regression suites passed, default + isolated-cache builds passed.
- **C1-R1 GitHub archive complete / waiting for ChatGPT independent review. C2 is NOT started. No PR, no merge.**

Archive upload time: 2026-12-25T23:25:55.288828+08:00
