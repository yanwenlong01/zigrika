const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const FileSystem = @import("FileSystem.zig");

const io = testing.io;

const TempRoot = struct {
    tmp: testing.TmpDir,

    fn init() TempRoot {
        return .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    }

    fn cleanup(self: *TempRoot) void {
        self.tmp.cleanup();
    }

    fn relativePath(self: *TempRoot, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
    }

    fn absolutePath(self: *TempRoot, buf: []u8) ![]const u8 {
        const n = try self.tmp.dir.realPath(io, buf);
        return buf[0..n];
    }
};

fn openFs(root: *TempRoot, absolute: bool) !FileSystem {
    var buf: [1024]u8 = undefined;
    const path = if (absolute) try root.absolutePath(&buf) else try root.relativePath(&buf);
    return try FileSystem.init(testing.allocator, io, path);
}

fn readDiskAlloc(root: *TempRoot, rel: []const u8) !?[]u8 {
    var file = root.tmp.dir.openFile(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    var reader = file.reader(io, "");
    return try reader.interface.allocRemaining(testing.allocator, .unlimited);
}

fn writeDisk(root: *TempRoot, rel: []const u8, content: []const u8) !void {
    if (std.mem.findScalarLast(u8, rel, '/')) |idx| {
        try root.tmp.dir.createDirPath(io, rel[0..idx]);
    }
    const file = try root.tmp.dir.createFile(io, rel, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, content);
}

fn expectDisk(root: *TempRoot, rel: []const u8, expected: []const u8) !void {
    const data = (try readDiskAlloc(root, rel)) orelse return error.TestExpectedFileOnDisk;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

fn expectDiskAbsent(root: *TempRoot, rel: []const u8) !void {
    if (try readDiskAlloc(root, rel)) |data| {
        testing.allocator.free(data);
        return error.TestUnexpectedFileOnDisk;
    }
}

fn expectRead(fs: *FileSystem, path: []const u8, expected: []const u8) !void {
    const data = (try fs.readFile(testing.allocator, path)) orelse return error.TestExpectedFile;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

fn expectReadNull(fs: *FileSystem, path: []const u8) !void {
    const data = try fs.readFile(testing.allocator, path);
    if (data) |d| {
        testing.allocator.free(d);
        return error.TestExpectedNull;
    }
}

// ---------------------------------------------------------------------------
// C1-1: unified state_dir path semantics
// ---------------------------------------------------------------------------

test "C1-P01 custom absolute state_dir roots all file operations" {
    var root = TempRoot.init();
    defer root.cleanup();
    var decoy = TempRoot.init();
    defer decoy.cleanup();

    var fs = try openFs(&root, true);
    defer fs.deinit();

    try fs.writeFile("player/1/scene/2/instance", "instance-a");
    try expectDisk(&root, "player/1/scene/2/instance", "instance-a");
    try expectRead(&fs, "player/1/scene/2/instance", "instance-a");
    try testing.expect(try fs.debugCacheContains("player/1/scene/2/instance"));

    // Nothing leaks into the decoy root.
    try expectDiskAbsent(&decoy, "player/1/scene/2/instance");

    try fs.deleteTree("player/1/scene/2/entity");
    try fs.deleteFile("player/1/scene/2/instance");
    try expectDiskAbsent(&root, "player/1/scene/2/instance");
}

test "C1-P02 relative state_dir keeps keys relative to that root, not cwd" {
    var root = TempRoot.init();
    defer root.cleanup();

    var fs = try openFs(&root, false);
    defer fs.deinit();

    const key = "c1-marker/player/1/scene/2/instance";
    try fs.writeFile(key, "rel-root");
    try expectDisk(&root, key, "rel-root");
    try expectRead(&fs, key, "rel-root");

    // The same relative key must not appear under the process cwd.
    var cwd_probe = Io.Dir.cwd().openFile(io, key, .{});
    if (cwd_probe) |*f| {
        var file = f.*;
        file.close(io);
        return error.TestUnexpectedCwdFile;
    } else |err| {
        try testing.expectEqual(error.FileNotFound, err);
    }

    // Relative root still enforces traversal rejection inside its own tree.
    try testing.expectError(error.PathTraversal, FileSystem.validateStatePath("c1-marker/../../outside"));
}

test "C1-P03 default state root opens and uses root-relative canonical keys" {
    // Default --state-dir value is "state"; this test only opens it read-only.
    var fs = try FileSystem.init(testing.allocator, io, "state");
    defer fs.deinit();

    var buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    try testing.expectEqualStrings("player/7/scene/9/entity", try FileSystem.sceneEntityDirPath(&buf, 7, 9));
    try testing.expectEqualStrings("player/7/scene/9/entity/123", try FileSystem.entityDirPath(&buf, 7, 9, 123));
    try testing.expectEqualStrings("player/7/scene", try FileSystem.sceneDataDirPath(&buf, 7));

    // Missing default/root directory fails instead of silently falling back.
    try testing.expectError(error.FileNotFound, FileSystem.init(testing.allocator, io, "state-c1-does-not-exist"));
}

test "C1-P04 separators: platform absolute root with backslashes and slash keys" {
    var root = TempRoot.init();
    defer root.cleanup();

    var abs_buf: [1024]u8 = undefined;
    const abs = try root.absolutePath(&abs_buf);
    var fs = try FileSystem.init(testing.allocator, io, abs);
    defer fs.deinit();

    try fs.writeFile("player/1/scene/2/entity/3/config", "slash-key");
    try expectRead(&fs, "player/1/scene/2/entity/3/config", "slash-key");
    try expectDisk(&root, "player/1/scene/2/entity/3/config", "slash-key");

    // Backslashes are rejected inside state-internal keys to avoid ambiguous
    // component splitting; drive/stream prefixes are rejected as absolute.
    try testing.expectError(error.InvalidPathComponent, FileSystem.validateStatePath("player\\1\\x"));
    try testing.expectError(error.AbsolutePath, FileSystem.validateStatePath("C:/state/player/1"));
    try testing.expectError(error.AbsolutePath, FileSystem.validateStatePath("c:player"));
    try testing.expectError(error.AbsolutePath, FileSystem.validateStatePath("/abs/path"));
    try testing.expectError(error.AbsolutePath, FileSystem.validateStatePath("\\abs\\path"));
}

test "C1-P05 empty paths have explicit rules" {
    try testing.expectError(error.EmptyStateDir, FileSystem.init(testing.allocator, io, ""));
    try testing.expectError(error.InvalidStateDir, FileSystem.init(testing.allocator, io, "state\x00bad"));

    try testing.expectError(error.EmptyPath, FileSystem.validateStatePath(""));

    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    try testing.expectError(error.EmptyPath, fs.writeFile("", "x"));
    try testing.expectError(error.EmptyPath, fs.readFile(testing.allocator, ""));
    try testing.expectError(error.EmptyPath, fs.deleteFile(""));
    try testing.expectError(error.EmptyPath, fs.deleteTree(""));
    try testing.expectError(error.EmptyPath, fs.lockFile(""));
    try testing.expectError(error.EmptyPath, fs.readDir(""));
    try testing.expectError(error.EmptyPath, fs.hasSubdirectory(""));
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
}

test "C1-P06 path traversal and abnormal components are rejected without disk effects" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    try root.tmp.dir.createDirPath(io, "player/1");
    try writeDisk(&root, "player/1/keep", "keep");

    const traversal_cases = [_][]const u8{
        "..",
        "../outside",
        "player/../outside",
        "player/1/../../outside",
        "player/..",
    };
    for (traversal_cases) |bad| {
        try testing.expectError(error.PathTraversal, FileSystem.validateStatePath(bad));
        try testing.expectError(error.PathTraversal, fs.writeFile(bad, "x"));
        try testing.expectError(error.PathTraversal, fs.readFile(testing.allocator, bad));
        try testing.expectError(error.PathTraversal, fs.deleteTree(bad));
        try testing.expectError(error.PathTraversal, fs.lockFile(bad));
    }

    const invalid_cases = [_][]const u8{
        ".",
        "./player",
        "player/./x",
        "player//x",
        "player/1/",
        "player\\1",
        "player/1\x00x",
    };
    for (invalid_cases) |bad| {
        try testing.expectError(error.InvalidPathComponent, FileSystem.validateStatePath(bad));
        try testing.expectError(error.InvalidPathComponent, fs.writeFile(bad, "x"));
        try testing.expectError(error.InvalidPathComponent, fs.deleteTree(bad));
    }

    var long_buf: [FileSystem.max_state_path_bytes + 8]u8 = undefined;
    @memset(&long_buf, 'a');
    try testing.expectError(error.PathTooLong, FileSystem.validateStatePath(&long_buf));

    try expectDisk(&root, "player/1/keep", "keep");
}

test "C1-P07 adjacent directory prefix is never matched by raw startsWith" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    var p1_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    var p10_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    var p11_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const p1 = try FileSystem.entityDirPath(&p1_buf, 1, 2, 1);
    const p10 = try FileSystem.entityDirPath(&p10_buf, 1, 2, 10);
    const p11 = try FileSystem.entityDirPath(&p11_buf, 1, 2, 11);

    // Write the fixture paths via stable keys (no temporary allocations).
    const c1 = "player/1/scene/2/entity/1/config";
    const c10 = "player/1/scene/2/entity/10/config";
    const c11 = "player/1/scene/2/entity/11/config";
    try fs.writeFile(c1, "one");
    try fs.writeFile(c10, "ten");
    try fs.writeFile(c11, "eleven");
    try fs.writeFile("player/1/scene/2/entity/1/next", "2");

    try expectRead(&fs, c10, "ten");
    try expectRead(&fs, c11, "eleven");
    try testing.expect(try fs.debugCacheContains(c10));
    try testing.expect(try fs.debugCacheContains(c11));

    try fs.deleteTree(p1);

    try expectDiskAbsent(&root, c1);
    try expectDiskAbsent(&root, "player/1/scene/2/entity/1/next");
    try expectDisk(&root, c10, "ten");
    try expectDisk(&root, c11, "eleven");
    try expectRead(&fs, c10, "ten");
    try expectRead(&fs, c11, "eleven");
    try testing.expect(!try fs.debugCacheContains(c1));
    try testing.expect(try fs.debugCacheContains(c10));
    try testing.expect(try fs.debugCacheContains(c11));

    // Prefix deletion of "entity/10" must not touch "entity/1" or "entity/11".
    try fs.writeFile(c1, "one-again");
    try fs.deleteTree(p10);
    try expectDiskAbsent(&root, c10);
    try expectDisk(&root, c1, "one-again");
    try expectDisk(&root, c11, "eleven");

    // Unrelated scene with same entity id is untouched.
    try fs.writeFile("player/1/scene/20/entity/1/config", "other-scene");
    try fs.deleteTree(p11);
    try expectDisk(&root, "player/1/scene/20/entity/1/config", "other-scene");
}

test "C1-P08 shared path builders are the single source of truth" {
    var buf1: [FileSystem.max_state_path_bytes]u8 = undefined;
    var buf2: [FileSystem.max_state_path_bytes]u8 = undefined;
    var buf3: [FileSystem.max_state_path_bytes]u8 = undefined;
    var buf4: [FileSystem.max_state_path_bytes]u8 = undefined;
    const data_path = try FileSystem.sceneDataDirPath(&buf1, 12);
    const scene_path = try FileSystem.sceneDirPath(&buf2, 12, 34);
    const entity_dir_path = try FileSystem.sceneEntityDirPath(&buf3, 12, 34);
    const entity_path = try FileSystem.entityDirPath(&buf4, 12, 34, -5);

    try testing.expectEqualStrings("player/12/scene", data_path);
    try testing.expectEqualStrings("player/12/scene/34", scene_path);
    try testing.expectEqualStrings("player/12/scene/34/entity", entity_dir_path);
    try testing.expectEqualStrings("player/12/scene/34/entity/-5", entity_path);

    // All builders produce root-relative keys, never cwd "state/..." prefixes.
    for ([_][]const u8{ data_path, scene_path, entity_dir_path, entity_path }) |p| {
        try FileSystem.validateStatePath(p);
        try testing.expect(!std.mem.startsWith(u8, p, "state/"));
        try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, p, "state/"));
    }
}

// ---------------------------------------------------------------------------
// C1-2/C1-4/C1-5: cache and disk consistency
// ---------------------------------------------------------------------------

test "C1-C01 cache hit avoids repeated disk reads" {
    var root = TempRoot.init();
    defer root.cleanup();
    try writeDisk(&root, "player/1/file", "cached-body");

    var fs = try openFs(&root, true);
    defer fs.deinit();

    const before = fs.debugDiskReadCount();
    try expectRead(&fs, "player/1/file", "cached-body");
    const after_first = fs.debugDiskReadCount();
    try testing.expectEqual(before + 1, after_first);
    try expectRead(&fs, "player/1/file", "cached-body");
    try testing.expectEqual(after_first, fs.debugDiskReadCount());
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs("player/1/file"));
}

test "C1-C02 write updates disk and cache; subsequent read sees new content" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "v1");
    try expectRead(&fs, path, "v1");
    try expectDisk(&root, path, "v1");

    try fs.writeFile(path, "v2-second");
    try expectDisk(&root, path, "v2-second");
    try expectRead(&fs, path, "v2-second");
    try testing.expectEqual(@as(usize, 1), try fs.debugCacheCount());
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
}

test "C1-C03 deleteFile clears cache only after successful delete" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "gone-soon");
    try expectRead(&fs, path, "gone-soon");
    try testing.expect(try fs.debugCacheContains(path));

    try fs.deleteFile(path);
    try expectDiskAbsent(&root, path);
    try testing.expect(!try fs.debugCacheContains(path));
    try expectReadNull(&fs, path);

    // Deleting an already missing file is idempotent success.
    try fs.deleteFile(path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());

    // External removal self-heals on read.
    try fs.writeFile(path, "external-remove");
    try expectRead(&fs, path, "external-remove");
    try root.tmp.dir.deleteFile(io, path);
    try expectReadNull(&fs, path);
    try testing.expect(!try fs.debugCacheContains(path));
}

test "C1-C04 deleteTree invalidates all descendant cache entries" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const a = "player/1/scene/2/entity/3/config";
    const b = "player/1/scene/2/entity/3/next";
    const c = "player/1/scene/2/entity/3/4/state";
    try fs.writeFile(a, "a");
    try fs.writeFile(b, "b");
    try fs.writeFile(c, "c");
    try expectRead(&fs, a, "a");
    try expectRead(&fs, b, "b");
    try expectRead(&fs, c, "c");
    try testing.expectEqual(@as(usize, 3), try fs.debugCacheCount());

    var buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const dir = try FileSystem.entityDirPath(&buf, 1, 2, 3);
    try fs.deleteTree(dir);

    try expectDiskAbsent(&root, a);
    try expectDiskAbsent(&root, b);
    try expectDiskAbsent(&root, c);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectReadNull(&fs, a);
    try expectReadNull(&fs, b);
    try expectReadNull(&fs, c);
}

test "C1-C05 delete failures keep cache consistent with disk" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "keep-me");
    try expectRead(&fs, path, "keep-me");

    // deleteFile failure: disk and cache both remain usable.
    fs.setTestFault(.delete_file_fail);
    try testing.expectError(error.AccessDenied, fs.deleteFile(path));
    fs.setTestFault(null);
    try testing.expect(try fs.debugCacheContains(path));
    try expectDisk(&root, path, "keep-me");
    try expectRead(&fs, path, "keep-me");

    // deleteTree failure: returns original error, drops stale prefix cache,
    // disk remains intact and can be read again.
    var buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const dir = try FileSystem.entityDirPath(&buf, 1, 2, 3);
    fs.setTestFault(.delete_tree_fail);
    try testing.expectError(error.AccessDenied, fs.deleteTree(dir));
    fs.setTestFault(null);
    try testing.expect(!try fs.debugCacheContains(path));
    try expectDisk(&root, path, "keep-me");
    try expectRead(&fs, path, "keep-me");

    // Missing directory delete is idempotent and leaves unrelated cache alone.
    try fs.writeFile("player/1/scene/2/entity/10/config", "other");
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "other");
    try fs.deleteTree("player/1/scene/2/entity/999");
    try testing.expect(try fs.debugCacheContains("player/1/scene/2/entity/10/config"));
    try expectDisk(&root, "player/1/scene/2/entity/10/config", "other");
}

test "C1-C06 adjacent directory cache entries are unaffected by prefix delete" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    try fs.writeFile("player/1/scene/2/entity/1/config", "one");
    try fs.writeFile("player/1/scene/2/entity/10/config", "ten");
    try expectRead(&fs, "player/1/scene/2/entity/1/config", "one");
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "ten");

    try fs.deleteTree("player/1/scene/2/entity/1");

    try testing.expect(!try fs.debugCacheContains("player/1/scene/2/entity/1/config"));
    try testing.expect(try fs.debugCacheContains("player/1/scene/2/entity/10/config"));
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "ten");
}

test "C1-C07 active leases keep content alive; cache replacement never dangles" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old-content");
    try expectRead(&fs, path, "old-content");

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("old-content", lock.content);

    // Overwrite while lease is active: old buffer stays valid for the lease,
    // new readers see the new cache entry.
    try fs.writeFile(path, "new-content-longer");
    try testing.expectEqualStrings("old-content", lock.content);
    try expectRead(&fs, path, "new-content-longer");
    try expectDisk(&root, path, "new-content-longer");

    // Deleting the directory while a lease is active also keeps old content.
    try fs.deleteTree("player/1/scene/2/entity/3");
    try testing.expectEqualStrings("old-content", lock.content);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectReadNull(&fs, path);
    try expectDiskAbsent(&root, path);

    try lock.unlock(null);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
}

test "C1-C08 unlock(replace_with) uses owned path, not caller buffer" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path0 = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path0, "1");

    var caller_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    var path_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const path = try FileSystem.entityDirPath(&path_buf, 1, 2, 3);
    const counter = try std.fmt.bufPrint(&caller_buf, "{s}/next", .{path});
    try fs.writeFile(counter, "1");

    var lock = (try fs.lockFile(counter)).?;
    // Clobber the caller-owned buffer that produced the path.
    @memset(caller_buf[0..], 'X');
    try lock.unlock("5\n");

    try expectDisk(&root, "player/1/scene/2/entity/3/next", "5\n");
    try expectRead(&fs, "player/1/scene/2/entity/3/next", "5\n");
}

test "C1-C09 write failure does not install new content in cache" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old-good");
    try expectRead(&fs, path, "old-good");

    try Io.sleep(io, .fromMilliseconds(5), .awake);
    fs.setTestFault(.write_file_fail);
    try testing.expectError(error.AccessDenied, fs.writeFile(path, "new-content"));
    fs.setTestFault(null);

    // Disk was truncated and partially written by the injected failure.
    try expectDisk(&root, path, "n");
    // Cache must not claim the new content; the next read reflects disk.
    try expectRead(&fs, path, "n");

    // Recovery write succeeds and is visible from both cache and disk.
    try fs.writeFile(path, "recovered");
    try expectDisk(&root, path, "recovered");
    try expectRead(&fs, path, "recovered");
}

test "C1-C10 cache update failure after successful disk write invalidates old cache" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old");
    try expectRead(&fs, path, "old");

    fs.setTestFault(.cache_update_fail);
    try testing.expectError(error.OutOfMemory, fs.writeFile(path, "new-on-disk"));
    fs.setTestFault(null);

    try expectDisk(&root, path, "new-on-disk");
    try testing.expect(!try fs.debugCacheContains(path));
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectRead(&fs, path, "new-on-disk");
}

fn concurrentReader(fs: *FileSystem, path: []const u8, iterations: usize, failures: *std.atomic.Value(usize)) !void {
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const data = fs.readFile(testing.allocator, path) catch |err| {
            _ = failures.fetchAdd(1, .monotonic);
            return err;
        };
        if (data) |d| {
            defer testing.allocator.free(d);
            if (!std.mem.eql(u8, d, "seed") and !std.mem.eql(u8, d, "writer-1") and !std.mem.eql(u8, d, "writer-2")) {
                _ = failures.fetchAdd(1, .monotonic);
                return error.TestUnexpectedResult;
            }
        } else {
            _ = failures.fetchAdd(1, .monotonic);
            return error.TestUnexpectedResult;
        }
    }
}

fn concurrentWriter(fs: *FileSystem, path: []const u8, iterations: usize, failures: *std.atomic.Value(usize)) !void {
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const content = if (i % 2 == 0) "writer-1" else "writer-2";
        fs.writeFile(path, content) catch |err| {
            _ = failures.fetchAdd(1, .monotonic);
            return err;
        };
    }
}

test "C1-C11 concurrent read/write keeps consistency and lock counts" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "seed");

    var failures: std.atomic.Value(usize) = .init(0);
    var w = try io.concurrent(concurrentWriter, .{ &fs, path, @as(usize, 40), &failures });
    var r1 = try io.concurrent(concurrentReader, .{ &fs, path, @as(usize, 60), &failures });
    var r2 = try io.concurrent(concurrentReader, .{ &fs, path, @as(usize, 60), &failures });
    try w.await(io);
    try r1.await(io);
    try r2.await(io);

    try testing.expectEqual(@as(usize, 0), failures.load(.acquire));
    try expectRead(&fs, path, "writer-2");
    try expectDisk(&root, path, "writer-2");
    try testing.expectEqual(@as(usize, 1), try fs.debugCacheCount());
}

fn readerLoop(fs: *FileSystem, path: []const u8, iterations: usize, errors: *std.atomic.Value(usize)) !void {
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        const data = fs.readFile(testing.allocator, path) catch |err| {
            _ = errors.fetchAdd(1, .monotonic);
            return err;
        };
        if (data) |d| testing.allocator.free(d);
    }
}

fn deleterLoop(fs: *FileSystem, path: []const u8, iterations: usize, errors: *std.atomic.Value(usize)) !void {
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        fs.deleteTree(path) catch |err| {
            _ = errors.fetchAdd(1, .monotonic);
            return err;
        };
    }
}

test "C1-C12 concurrent deleteTree and reads never leave stale cache entries" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const dir_path = "player/1/scene/2/entity/3";
    const file_path = "player/1/scene/2/entity/3/config";

    var round: usize = 0;
    while (round < 12) : (round += 1) {
        try fs.writeFile(file_path, "round-data");
        try expectRead(&fs, file_path, "round-data");

        var errors: std.atomic.Value(usize) = .init(0);
        var r = try io.concurrent(readerLoop, .{ &fs, file_path, @as(usize, 25), &errors });
        var d = try io.concurrent(deleterLoop, .{ &fs, dir_path, @as(usize, 8), &errors });
        try r.await(io);
        try d.await(io);
        try testing.expectEqual(@as(usize, 0), errors.load(.acquire));

        try expectDiskAbsent(&root, file_path);
        try testing.expect(!try fs.debugCacheContains(file_path));
        try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
        try expectReadNull(&fs, file_path);
    }
}

// ---------------------------------------------------------------------------
// C1-3: lockFile lifecycle
// ---------------------------------------------------------------------------

test "C1-L01 lock existing file acquires content and releases cleanly" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "7\n");

    const before = fs.debugLockStats();
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("7\n", lock.content);
    try testing.expect(try fs.debugIsFileLockHeld(path));
    const mid = fs.debugLockStats();
    try testing.expectEqual(before.acquired + 1, mid.acquired);
    try testing.expectEqual(before.active + 1, mid.active);

    try lock.unlock(null);
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    const after = fs.debugLockStats();
    try testing.expectEqual(mid.released + 1, after.released);
    try testing.expectEqual(@as(usize, 0), after.active);

    var again = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("7\n", again.content);
    try again.unlock("8\n");
    try expectDisk(&root, path, "8\n");

    var third = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("8\n", third.content);
    try third.unlock(null);
}

test "C1-L02 missing file returns null without creating cache or lock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try testing.expectEqual(@as(?FileSystem.FileLock, null), try fs.lockFile(path));
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    const stats = fs.debugLockStats();
    try testing.expectEqual(@as(usize, 0), stats.acquired);
    try testing.expectEqual(@as(usize, 0), stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);

    // Creating the file afterwards allows acquiring it.
    try fs.writeFile(path, "2\n");
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("2\n", lock.content);
    try lock.unlock(null);
}

test "C1-L03 create file, fail create/write, then reacquire" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    // Directory creation failure: parent component is an existing file.
    try fs.writeFile("player/1/blocker", "i-am-a-file");
    try testing.expectError(error.NotDir, fs.writeFile("player/1/blocker/next", "2\n"));
    try testing.expect(try fs.debugCacheContains("player/1/blocker"));
    try testing.expect(!try fs.debugCacheContains("player/1/blocker/next"));
    try testing.expectEqual(@as(?FileSystem.FileLock, null), try fs.lockFile("player/1/blocker/next"));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Write failure on a brand new path: no cache entry, no lock leak.
    const new_path = "player/1/scene/2/entity/9/next";
    fs.setTestFault(.write_file_fail);
    try testing.expectError(error.AccessDenied, fs.writeFile(new_path, "1\n"));
    fs.setTestFault(null);
    try testing.expect(!try fs.debugCacheContains(new_path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Recovery: normal create-then-lock path.
    try fs.writeFile(new_path, "2\n");
    var lock = (try fs.lockFile(new_path)).?;
    try testing.expectEqualStrings("2\n", lock.content);
    try lock.unlock("3\n");
    try expectDisk(&root, new_path, "3\n");
}

test "C1-L04 open and lock failure branches release the mutex and lease" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";

    // Open failure on a not-yet-cached file: returns error, no cache entry.
    try writeDisk(&root, path, "5\n");
    fs.setTestFault(.open_file_fail);
    try testing.expectError(error.AccessDenied, fs.lockFile(path));
    fs.setTestFault(null);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Open failure on a cached entry that needs refresh: old cache stays, lock free.
    try expectRead(&fs, path, "5\n");
    try Io.sleep(io, .fromMilliseconds(5), .awake);
    try writeDisk(&root, path, "6\n");
    fs.setTestFault(.open_file_fail);
    try testing.expectError(error.AccessDenied, fs.lockFile(path));
    fs.setTestFault(null);
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Lock acquisition failure: no lease, no held mutex.
    fs.setTestFault(.lock_fail);
    try testing.expectError(error.AccessDenied, fs.lockFile(path));
    fs.setTestFault(null);
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // After all failures, the lock can be acquired and refreshed to disk content.
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("6\n", lock.content);
    try lock.unlock(null);
    const stats = fs.debugLockStats();
    try testing.expectEqual(stats.acquired, stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
}

test "C1-L05 unlock double release and replace-write failure" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "1\n");

    var lock = (try fs.lockFile(path)).?;
    var copy = lock;
    try copy.unlock(null);
    try testing.expectError(error.LockAlreadyReleased, lock.unlock(null));
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // unlock(replace_with) failure releases the lock; cache never claims the
    // new content and reflects the partial disk file on the next read.
    var lock2 = (try fs.lockFile(path)).?;
    fs.setTestFault(.write_file_fail);
    try testing.expectError(error.AccessDenied, lock2.unlock("2\n"));
    fs.setTestFault(null);
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
    try expectDisk(&root, path, "2");
    try expectRead(&fs, path, "2");

    var lock3 = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("2", lock3.content);
    try lock3.unlock("2\n");
    try expectDisk(&root, path, "2\n");
}

test "C1-L06 reentrant lock is rejected; concurrent waiter proceeds after unlock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "content");

    var held = (try fs.lockFile(path)).?;
    try testing.expectError(error.FileLockReentrant, fs.lockFile(path));
    try testing.expect(try fs.debugIsFileLockHeld(path));

    var done: std.atomic.Value(bool) = .init(false);
    var waiter = try io.concurrent(lockAndUnlockTask, .{ &fs, path, &done });
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    try testing.expect(!done.load(.acquire));

    try held.unlock(null);
    try waiter.await(io);
    try testing.expect(done.load(.acquire));

    const stats = fs.debugLockStats();
    try testing.expectEqual(stats.acquired, stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
}

fn lockAndUnlockTask(fs: *FileSystem, path: []const u8, done: *std.atomic.Value(bool)) !void {
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("content", lock.content);
    try lock.unlock(null);
    done.store(true, .release);
}

fn writeTask(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    try fs.writeFile(path, content);
}

test "C1-L07 lock while holding FileLock: same-thread nested operations do not deadlock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/config";
    try fs.writeFile(path, "a");

    var lock = (try fs.lockFile(path)).?;
    // These all take map_lock but never entry.file_lock, so they must not deadlock.
    try fs.writeFile(path, "ab");
    try expectRead(&fs, path, "ab");
    try fs.deleteFile(path);
    try expectReadNull(&fs, path);
    try fs.writeFile(path, "abc");
    try testing.expectEqualStrings("a", lock.content);
    try lock.unlock(null);

    try expectDisk(&root, path, "abc");
    try expectRead(&fs, path, "abc");
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
}

// ---------------------------------------------------------------------------
// Fault injection: open / dir create / write / delete / cache / OOM / cancel
// ---------------------------------------------------------------------------

test "C1-F01 file open failure injection and directory-as-file open failure" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/file";
    try writeDisk(&root, path, "body");

    fs.setTestFault(.open_file_fail);
    try testing.expectError(error.AccessDenied, fs.readFile(testing.allocator, path));
    fs.setTestFault(null);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectDisk(&root, path, "body");

    // Opening a directory as a file through a real OS path fails cleanly.
    // The platform may report IsDir or a generic read failure; either way it
    // must be an error (never FileNotFound/null) and must not pollute cache.
    try root.tmp.dir.createDirPath(io, "player/1/dir-as-file");
    if (fs.readFile(testing.allocator, "player/1/dir-as-file")) |maybe_data| {
        if (maybe_data) |data| testing.allocator.free(data);
        return error.TestUnexpectedSuccess;
    } else |err| {
        try testing.expect(err != error.FileNotFound);
    }
    if (fs.lockFile("player/1/dir-as-file")) |maybe_lock| {
        if (maybe_lock) |lock_value| {
            var lock = lock_value;
            try lock.unlock(null);
        }
        return error.TestUnexpectedSuccess;
    } else |err| {
        try testing.expect(err != error.FileNotFound);
    }
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Normal read still succeeds after the fault is cleared.
    try expectRead(&fs, path, "body");
}

test "C1-F02 directory creation failure injection" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    try fs.writeFile("player/1/parent-file", "file-blocks-dir");
    try testing.expectError(error.NotDir, fs.writeFile("player/1/parent-file/child", "data"));
    try testing.expect(!try fs.debugCacheContains("player/1/parent-file/child"));
    try expectDisk(&root, "player/1/parent-file", "file-blocks-dir");

    // Existing cache on a sibling path is unaffected.
    try expectRead(&fs, "player/1/parent-file", "file-blocks-dir");
    try testing.expectEqual(@as(usize, 1), try fs.debugCacheCount());
}

test "C1-F04 delete failure injection keeps disk/cache/lock consistent" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "value");
    try expectRead(&fs, path, "value");

    fs.setTestFault(.delete_file_fail);
    try testing.expectError(error.AccessDenied, fs.deleteFile(path));
    fs.setTestFault(null);
    try expectDisk(&root, path, "value");
    try expectRead(&fs, path, "value");

    var buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const dir = try FileSystem.entityDirPath(&buf, 1, 2, 3);
    fs.setTestFault(.delete_tree_fail);
    try testing.expectError(error.AccessDenied, fs.deleteTree(dir));
    fs.setTestFault(null);
    try expectDisk(&root, path, "value");
    try expectRead(&fs, path, "value");
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // Delete works after clearing the fault.
    try fs.deleteTree(dir);
    try expectDiskAbsent(&root, path);
    try expectReadNull(&fs, path);
}

test "C1-F06 allocation failure injection reports OOM without corruption or leaks" {
    // writeFile sweep: all cache/key/content allocations happen before disk IO.
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        var root = TempRoot.init();
        defer root.cleanup();

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        var fs = try openFs(&root, true);
        fs.gpa = failing.allocator();

        const path = "player/1/scene/2/entity/3/config";
        const write_result = fs.writeFile(path, "payload-123");
        if (write_result) |_| {
            try expectDisk(&root, path, "payload-123");
            try testing.expect(try fs.debugCacheContains(path));
            const disk = (try fs.readFile(testing.allocator, path)).?;
            defer testing.allocator.free(disk);
            try testing.expectEqualStrings("payload-123", disk);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            try expectDiskAbsent(&root, path);
            try testing.expect(!try fs.debugCacheContains(path));
        }
        try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
        fs.deinit();
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    // lockFile sweep: OOM never leaves a held lock or leaked bytes.
    i = 0;
    while (i < 8) : (i += 1) {
        var root = TempRoot.init();
        defer root.cleanup();
        try writeDisk(&root, "player/1/next", "9\n");

        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        var fs = try openFs(&root, true);
        fs.gpa = failing.allocator();

        const path = "player/1/next";
        const lock_result = fs.lockFile(path);
        if (lock_result) |maybe_lock| {
            try testing.expect(maybe_lock != null);
            var lock = maybe_lock.?;
            try testing.expectEqualStrings("9\n", lock.content);
            try lock.unlock(null);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            try testing.expect(!try fs.debugIsFileLockHeld(path));
            try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
        }
        const stats = fs.debugLockStats();
        try testing.expectEqual(stats.acquired, stats.released);
        fs.deinit();
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    // readFile sweep on caller allocator: OOM returns error and leaves no entry.
    var root = TempRoot.init();
    defer root.cleanup();
    try writeDisk(&root, "player/1/existing", "read-body");
    var fs = try openFs(&root, true);
    defer fs.deinit();

    var j: usize = 0;
    while (j < 3) : (j += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = j });
        const result = fs.readFile(failing.allocator(), "player/1/existing");
        if (result) |maybe| {
            const data = maybe orelse return error.TestExpectedFile;
            try testing.expectEqualStrings("read-body", data);
            failing.allocator().free(data);
            try testing.expect(try fs.debugCacheContains("player/1/existing"));
            // Clear cache for the next iteration to exercise fresh-entry path.
            try fs.deleteFile("player/1/existing");
            try writeDisk(&root, "player/1/existing", "read-body");
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(failing.has_induced_failure);
            try testing.expect(!try fs.debugCacheContains("player/1/existing"));
        }
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

fn lockTaskResult(fs: *FileSystem, path: []const u8) anyerror!bool {
    if (try fs.lockFile(path)) |lock_value| {
        var lock = lock_value;
        try lock.unlock(null);
        return true;
    }
    return false;
}

test "C1-F07 concurrent operation cancellation releases mutex and lease state" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "1\n");

    // Cancel a waiter blocked on the per-file mutex.
    var held = (try fs.lockFile(path)).?;
    var waiter = try io.concurrent(lockTaskResult, .{ &fs, path });
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    const cancel_res = waiter.cancel(io);
    try testing.expectError(error.Canceled, cancel_res);
    try testing.expect(try fs.debugIsFileLockHeld(path));
    try held.unlock(null);
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // A cancelled waiter must not have consumed or leaked a lease.
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("1\n", lock.content);

    // While the lockFile waiter holds map_lock blocked on file mutex, a
    // concurrent write waits on map_lock and can be cancelled cleanly.
    var waiter2 = try io.concurrent(lockTaskResult, .{ &fs, path });
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    var writer = try io.concurrent(writeTask, .{ &fs, path, "2\n" });
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    const write_cancel = writer.cancel(io);
    try testing.expectError(error.Canceled, write_cancel);
    try testing.expectEqualStrings("1\n", lock.content);
    try expectDisk(&root, path, "1\n");

    try lock.unlock(null);
    try testing.expect(try waiter2.await(io));

    // Lock counts remain balanced and the path is usable afterwards.
    const stats = fs.debugLockStats();
    try testing.expectEqual(stats.acquired, stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
    try fs.writeFile(path, "2\n");
    try expectDisk(&root, path, "2\n");
}

test "C1-F08 cache refcounts return to baseline after mixed operations" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/mixed/file";
    try fs.writeFile(path, "a");
    try expectRead(&fs, path, "a");

    var lock = (try fs.lockFile(path)).?;
    try fs.writeFile(path, "b-new");
    try expectRead(&fs, path, "b-new");
    try testing.expectEqualStrings("a", lock.content);
    try lock.unlock("c-final");

    try expectRead(&fs, path, "c-final");
    try expectDisk(&root, path, "c-final");
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    try fs.deleteTree("player/1/mixed");
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
}
