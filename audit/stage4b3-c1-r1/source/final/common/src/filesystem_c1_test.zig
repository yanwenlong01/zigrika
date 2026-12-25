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
// C1-R1 test synchronization helpers (explicit semaphore events, no sleep)
// ---------------------------------------------------------------------------

/// Posts a semaphore when lockFile reaches the point where it is about to wait
/// on the path mutex. The waiter holds no io_lock/map_lock at that point.
const PathWaitSignal = struct {
    entered: Io.Semaphore = .{},

    fn callback(ctx: ?*anyopaque, fs: *FileSystem, event: FileSystem.TestEvent, path: []const u8) void {
        _ = fs;
        _ = path;
        if (event != .path_lock_wait_begin) return;
        const self: *PathWaitSignal = @ptrCast(@alignCast(ctx.?));
        self.entered.post(io);
    }

    fn hook(self: *PathWaitSignal) FileSystem.TestHook {
        return .{ .callback = callback, .ctx = self };
    }
};

/// Blocks the writer inside the disk-write path (io_lock held, map_lock NOT
/// held) until the test releases it.
const BlockingWriteHook = struct {
    entered: Io.Semaphore = .{},
    release: Io.Semaphore = .{},

    fn callback(ctx: ?*anyopaque, fs: *FileSystem, event: FileSystem.TestEvent, path: []const u8) void {
        _ = fs;
        _ = path;
        if (event != .before_write_disk) return;
        const self: *BlockingWriteHook = @ptrCast(@alignCast(ctx.?));
        self.entered.post(io);
        self.release.waitUncancelable(io);
    }

    fn hook(self: *BlockingWriteHook) FileSystem.TestHook {
        return .{ .callback = callback, .ctx = self };
    }
};

/// Deletes the underlying file directly from disk when lockFile has created or
/// loaded its cache entry and is about to refresh/stat the file.
const DeleteOnLockRefreshHook = struct {
    root: *TempRoot,
    path: []const u8,

    fn callback(ctx: ?*anyopaque, fs: *FileSystem, event: FileSystem.TestEvent, path: []const u8) void {
        _ = fs;
        _ = path;
        if (event != .before_lock_refresh) return;
        const self: *DeleteOnLockRefreshHook = @ptrCast(@alignCast(ctx.?));
        self.root.tmp.dir.deleteFile(io, self.path) catch {};
    }

    fn hook(self: *DeleteOnLockRefreshHook) FileSystem.TestHook {
        return .{ .callback = callback, .ctx = self };
    }
};

fn lockWaitTask(
    fs: *FileSystem,
    path: []const u8,
    expect_lock: bool,
    expected_content: ?[]const u8,
    got_lock: *std.atomic.Value(bool),
    done: *std.atomic.Value(bool),
) !void {
    defer done.store(true, .release);
    if (try fs.lockFile(path)) |lock_value| {
        var lock = lock_value;
        if (!expect_lock) return error.TestUnexpectedLock;
        if (expected_content) |expected| {
            try testing.expectEqualStrings(expected, lock.content);
        }
        got_lock.store(true, .release);
        try lock.unlock(null);
    } else if (expect_lock) {
        return error.TestExpectedLock;
    }
}

fn plainLockUnlockTask(
    fs: *FileSystem,
    path: []const u8,
    done: *std.atomic.Value(bool),
) !void {
    defer done.store(true, .release);
    var lock = (try fs.lockFile(path)) orelse return error.TestExpectedLock;
    try lock.unlock(null);
}

fn expectQuiescent(fs: *FileSystem) !void {
    const stats = fs.debugLockStats();
    try testing.expectEqual(stats.acquired, stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
    const es = fs.debugEntryStats();
    try testing.expect(es.created >= es.destroyed);
    try testing.expectEqual(try fs.debugCacheCount(), es.created - es.destroyed);
}

const R1MixedCtx = struct {
    fs: *FileSystem,
    path: []const u8,
    id: usize,
    iterations: usize,
    start: *Io.Semaphore,
};

fn r1MixedWorker(ctx: *R1MixedCtx) anyerror!void {
    try ctx.start.wait(io);
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < ctx.iterations) : (i += 1) {
        switch ((ctx.id + i) % 4) {
            0 => {
                var lock = (try ctx.fs.lockFile(ctx.path)) orelse return error.TestExpectedLock;
                try testing.expect(lock.content.len > 0);
                try lock.unlock(null);
            },
            1, 3 => {
                const data = (try ctx.fs.readFile(testing.allocator, ctx.path)) orelse return error.TestUnexpectedNullRead;
                defer testing.allocator.free(data);
                try testing.expect(data.len > 0);
            },
            else => {
                const content = try std.fmt.bufPrint(&buf, "t{d}-i{d}", .{ ctx.id, i });
                try ctx.fs.writeFile(ctx.path, content);
            },
        }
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

    // lockFile sweep: OOM never leaves a held lock, a cache entry or leaked bytes.
    i = 0;
    while (i < 14) : (i += 1) {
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
            try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
            try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
            const es = fs.debugEntryStats();
            try testing.expectEqual(es.created, es.destroyed);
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

    // Cancel a waiter blocked on the per-path mutex (synchronized by hook
    // event rather than a sleep).
    var held = (try fs.lockFile(path)).?;
    var cancel_probe = PathWaitSignal{};
    fs.setTestHook(cancel_probe.hook());
    var waiter = try io.concurrent(lockTaskResult, .{ &fs, path });
    try cancel_probe.entered.wait(io);
    fs.setTestHook(null);
    const cancel_res = waiter.cancel(io);
    try testing.expectError(error.Canceled, cancel_res);
    try testing.expect(try fs.debugIsFileLockHeld(path));
    try held.unlock(null);
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);

    // A cancelled waiter must not have consumed or leaked a lease.
    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("1\n", lock.content);

    // C1-R1: a waiter blocked on the path mutex does NOT hold map_lock, so a
    // concurrent write completes instead of deadlocking with the FileLock
    // holder. (The old assertion that the writer blocked on map_lock encoded
    // the deadlock-prone design and was updated together with the fix.)
    var wait_probe = PathWaitSignal{};
    fs.setTestHook(wait_probe.hook());
    var done = std.atomic.Value(bool).init(false);
    var waiter2 = try io.concurrent(plainLockUnlockTask, .{ &fs, path, &done });
    try wait_probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expect(!done.load(.acquire));

    var writer = try io.concurrent(writeTask, .{ &fs, path, "2\n" });
    try writer.await(io);
    try expectDisk(&root, path, "2\n");
    try testing.expectEqualStrings("1\n", lock.content);
    try testing.expect(!done.load(.acquire));

    try lock.unlock(null);
    try waiter2.await(io);
    try testing.expect(done.load(.acquire));

    // Lock counts remain balanced and the path is usable afterwards.
    const stats = fs.debugLockStats();
    try testing.expectEqual(stats.acquired, stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
    try fs.writeFile(path, "3\n");
    try expectDisk(&root, path, "3\n");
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

// ---------------------------------------------------------------------------
// C1-R1: lock-order deadlock elimination, write failure invalidation, lockFile
// error-path lifecycle. All concurrency ordering uses explicit hook events /
// semaphores; no sleeps.
// ---------------------------------------------------------------------------

test "R1-T01 FileLock holder readFile completes while waiter blocks on same path lock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "base");

    var held = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("base", held.content);

    var probe = PathWaitSignal{};
    fs.setTestHook(probe.hook());
    var got = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    var waiter = try io.concurrent(lockWaitTask, .{ &fs, path, true, @as(?[]const u8, "base"), &got, &done });
    try probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expect(!done.load(.acquire));

    // Thread B holds FileLock and calls readFile; must complete.
    try expectRead(&fs, path, "base");
    try testing.expect(!done.load(.acquire));
    try testing.expectEqualStrings("base", held.content);

    try held.unlock(null);
    try waiter.await(io);
    try testing.expect(got.load(.acquire));
    try testing.expect(done.load(.acquire));
    try expectQuiescent(&fs);
}

test "R1-T02 FileLock holder writeFile completes while waiter blocks on same path lock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "base");

    var held = (try fs.lockFile(path)).?;

    var probe = PathWaitSignal{};
    fs.setTestHook(probe.hook());
    var got = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    var waiter = try io.concurrent(lockWaitTask, .{ &fs, path, true, @as(?[]const u8, "updated"), &got, &done });
    try probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expect(!done.load(.acquire));

    // Thread B holds FileLock and calls writeFile; must complete, and the held
    // lease keeps its original content snapshot.
    try fs.writeFile(path, "updated");
    try expectDisk(&root, path, "updated");
    try testing.expectEqualStrings("base", held.content);
    try testing.expect(!done.load(.acquire));

    try held.unlock(null);
    try waiter.await(io);
    try testing.expect(got.load(.acquire));
    try testing.expect(done.load(.acquire));
    try expectRead(&fs, path, "updated");
    try expectQuiescent(&fs);
}

test "R1-T03 FileLock holder deleteFile completes while waiter blocks on same path lock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "base");

    var held = (try fs.lockFile(path)).?;

    var probe = PathWaitSignal{};
    fs.setTestHook(probe.hook());
    var got = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    // Waiter acquires the path lock after delete: file is gone, so lockFile
    // must return null rather than error or deadlock.
    var waiter = try io.concurrent(lockWaitTask, .{ &fs, path, false, @as(?[]const u8, null), &got, &done });
    try probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expect(!done.load(.acquire));

    try fs.deleteFile(path);
    try expectDiskAbsent(&root, path);
    try testing.expectEqualStrings("base", held.content);
    try testing.expect(!done.load(.acquire));

    try held.unlock(null);
    try waiter.await(io);
    try testing.expect(!got.load(.acquire));
    try testing.expect(done.load(.acquire));
    try expectDiskAbsent(&root, path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectQuiescent(&fs);
}

test "R1-T04 multiple threads lock, read and write the same path concurrently" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/concurrent/file";
    try fs.writeFile(path, "seed");

    const workers = 4;
    const iterations = 15;
    var start: Io.Semaphore = .{};
    var ctxs: [workers]R1MixedCtx = undefined;
    var futures: [workers]Io.Future(anyerror!void) = undefined;

    var i: usize = 0;
    while (i < workers) : (i += 1) {
        ctxs[i] = .{
            .fs = &fs,
            .path = path,
            .id = i,
            .iterations = iterations,
            .start = &start,
        };
        futures[i] = try io.concurrent(r1MixedWorker, .{&ctxs[i]});
    }
    i = 0;
    while (i < workers) : (i += 1) start.post(io);
    for (&futures) |*future| try future.await(io);

    const disk = (try readDiskAlloc(&root, path)) orelse return error.TestExpectedFileOnDisk;
    defer testing.allocator.free(disk);
    const data = (try fs.readFile(testing.allocator, path)) orelse return error.TestExpectedFile;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(disk, data);
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try expectQuiescent(&fs);
}

test "R1-T05 deleteTree during active FileLock detaches entry and destroys on last lease" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "keep");
    try expectRead(&fs, path, "keep");

    const before = fs.debugEntryStats();
    try testing.expectEqual(@as(usize, 1), before.created - before.destroyed);

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqual(@as(?usize, 2), try fs.debugCacheRefs(path));
    try testing.expectEqual(@as(usize, 1), try fs.debugPathLockCount());

    try fs.deleteTree("player/1/scene/2/entity/3");
    try expectDiskAbsent(&root, path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqualStrings("keep", lock.content);
    const after_delete = fs.debugEntryStats();
    try testing.expectEqual(before.destroyed, after_delete.destroyed);

    try lock.unlock(null);
    try testing.expectEqual(before.destroyed + 1, fs.debugEntryStats().destroyed);
    try expectReadNull(&fs, path);
    try expectQuiescent(&fs);
}

test "R1-T06 concurrent lock acquisition, cancellation and deletion interleave" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "seed");

    var held = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("seed", held.content);

    // Cancel a waiter blocked on the path mutex.
    var cancel_probe = PathWaitSignal{};
    fs.setTestHook(cancel_probe.hook());
    var done_cancel = std.atomic.Value(bool).init(false);
    var cancelled_waiter = try io.concurrent(plainLockUnlockTask, .{ &fs, path, &done_cancel });
    try cancel_probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expectError(error.Canceled, cancelled_waiter.cancel(io));
    try testing.expect(done_cancel.load(.acquire));
    try testing.expect(try fs.debugIsFileLockHeld(path));
    try testing.expectEqual(@as(usize, 1), fs.debugLockStats().active);

    // Keep another waiter blocked on the same path while the holder performs
    // write/delete/read/recreate operations on it.
    var wait_probe = PathWaitSignal{};
    fs.setTestHook(wait_probe.hook());
    var got_second = std.atomic.Value(bool).init(false);
    var done_second = std.atomic.Value(bool).init(false);
    var second_waiter = try io.concurrent(lockWaitTask, .{ &fs, path, true, @as(?[]const u8, "recreated"), &got_second, &done_second });
    try wait_probe.entered.wait(io);
    fs.setTestHook(null);
    try testing.expect(!done_second.load(.acquire));

    try fs.writeFile(path, "v2");
    try expectDisk(&root, path, "v2");
    try expectRead(&fs, path, "v2");
    try testing.expectEqualStrings("seed", held.content);

    try fs.deleteFile(path);
    try expectDiskAbsent(&root, path);
    try expectReadNull(&fs, path);
    try testing.expectEqualStrings("seed", held.content);

    try fs.writeFile(path, "recreated");
    try expectDisk(&root, path, "recreated");
    try testing.expect(!done_second.load(.acquire));

    try held.unlock(null);
    try second_waiter.await(io);
    try testing.expect(got_second.load(.acquire));
    try testing.expect(done_second.load(.acquire));
    try expectRead(&fs, path, "recreated");
    try expectQuiescent(&fs);
}

test "R1-T07 write failure truncation invalidates old cache before next read" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old-good-content");
    try expectRead(&fs, path, "old-good-content");
    try testing.expect(try fs.debugCacheContains(path));

    fs.setTestFault(.write_file_fail);
    try testing.expectError(error.AccessDenied, fs.writeFile(path, "new-content"));
    fs.setTestFault(null);

    // The injected failure truncates and writes one byte; cache must already be
    // invalidated and the next read must reflect disk, never the old content.
    try expectDisk(&root, path, "n");
    try testing.expect(!try fs.debugCacheContains(path));
    try expectRead(&fs, path, "n");
    try testing.expect(try fs.debugCacheContains(path));

    try fs.writeFile(path, "recovered");
    try expectDisk(&root, path, "recovered");
    try expectRead(&fs, path, "recovered");
    try expectQuiescent(&fs);
}

test "R1-T08 write failure with unchanged mtime still invalidates cache" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old-content-longer");
    try expectRead(&fs, path, "old-content-longer");

    const saved = try root.tmp.dir.statFile(io, path, .{});
    fs.setTestFault(.write_file_fail);
    try testing.expectError(error.AccessDenied, fs.writeFile(path, "new-longer-data"));
    fs.setTestFault(null);

    // Force the disk mtime back to the exact value cached before the failure.
    // (Io.Dir.setTimestamps is a TODO panic in Zig 0.16 on Windows, while the
    // file-handle API is implemented, so use the opened file handle.)
    var restore_file = try root.tmp.dir.openFile(io, path, .{ .mode = .read_write });
    defer restore_file.close(io);
    try restore_file.setTimestamps(io, .{
        .modify_timestamp = .{ .new = saved.mtime },
        .access_timestamp = .unchanged,
    });
    const restored = try root.tmp.dir.statFile(io, path, .{});
    try testing.expectEqual(saved.mtime.nanoseconds, restored.mtime.nanoseconds);

    try expectDisk(&root, path, "n");
    try testing.expect(!try fs.debugCacheContains(path));
    // If invalidation relied on mtime change, this would wrongly return old.
    try expectRead(&fs, path, "n");
    try expectQuiescent(&fs);
}

test "R1-T09 successful write keeps disk and cache consistent" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "first");
    try expectDisk(&root, path, "first");
    try expectRead(&fs, path, "first");
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));

    try fs.writeFile(path, "second-longer");
    try expectDisk(&root, path, "second-longer");
    try expectRead(&fs, path, "second-longer");
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("second-longer", lock.content);
    try lock.unlock(null);
    const data = (try fs.readFile(testing.allocator, path)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("second-longer", data);
    try expectQuiescent(&fs);
}

test "R1-T10 cache update failure with active lease never leaves stale map entry" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old");
    try expectRead(&fs, path, "old");

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqual(@as(?usize, 2), try fs.debugCacheRefs(path));

    fs.setTestFault(.cache_update_fail);
    try testing.expectError(error.OutOfMemory, fs.writeFile(path, "new-on-disk"));
    fs.setTestFault(null);

    try expectDisk(&root, path, "new-on-disk");
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqualStrings("old", lock.content);
    try expectRead(&fs, path, "new-on-disk");
    try testing.expectEqualStrings("old", lock.content);

    try lock.unlock(null);
    try expectQuiescent(&fs);
}

test "R1-T11 delete failure contracts keep disk and cache explicitly consistent" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "value");
    try expectRead(&fs, path, "value");

    // deleteFile failure: disk unchanged, cache preserved.
    fs.setTestFault(.delete_file_fail);
    try testing.expectError(error.AccessDenied, fs.deleteFile(path));
    fs.setTestFault(null);
    try expectDisk(&root, path, "value");
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try expectRead(&fs, path, "value");

    // deleteTree failure: non-atomic delete may have removed part of the tree,
    // so cache is invalidated for the prefix while disk content is re-read on
    // demand.
    var buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const dir = try FileSystem.entityDirPath(&buf, 1, 2, 3);
    fs.setTestFault(.delete_tree_fail);
    try testing.expectError(error.AccessDenied, fs.deleteTree(dir));
    fs.setTestFault(null);
    try expectDisk(&root, path, "value");
    try testing.expect(!try fs.debugCacheContains(path));
    try expectRead(&fs, path, "value");
    try testing.expect(try fs.debugCacheContains(path));

    try fs.deleteTree(dir);
    try expectDiskAbsent(&root, path);
    try expectReadNull(&fs, path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try expectQuiescent(&fs);
}

test "R1-T12 lock failure after new cache entry creation leaves no cache or lock" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try writeDisk(&root, path, "5\n");

    fs.setTestFault(.lock_fail);
    try testing.expectError(error.AccessDenied, fs.lockFile(path));
    fs.setTestFault(null);

    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
    try testing.expect(!try fs.debugIsFileLockHeld(path));
    const stats = fs.debugLockStats();
    try testing.expectEqual(@as(usize, 0), stats.acquired);
    try testing.expectEqual(@as(usize, 0), stats.released);
    try testing.expectEqual(@as(usize, 0), stats.active);
    const es = fs.debugEntryStats();
    try testing.expectEqual(@as(usize, 1), es.created);
    try testing.expectEqual(@as(usize, 1), es.destroyed);
    try expectDisk(&root, path, "5\n");

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqualStrings("5\n", lock.content);
    try lock.unlock(null);
    try expectQuiescent(&fs);
}

test "R1-T13 file disappearing during lock acquisition releases path lock and cache entry" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    // Case A: file not cached yet; entry is created then file vanishes before
    // the refresh stat.
    const fresh_path = "player/1/scene/2/entity/fresh";
    try writeDisk(&root, fresh_path, "x");
    var hook_a = DeleteOnLockRefreshHook{ .root = &root, .path = fresh_path };
    fs.setTestHook(hook_a.hook());
    try testing.expectEqual(@as(?FileSystem.FileLock, null), try fs.lockFile(fresh_path));
    fs.setTestHook(null);
    try expectDiskAbsent(&root, fresh_path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
    const es_a = fs.debugEntryStats();
    try testing.expectEqual(@as(usize, 1), es_a.created);
    try testing.expectEqual(@as(usize, 1), es_a.destroyed);

    // Case B: file cached; refresh sees it vanished and detaches cache entry.
    const cached_path = "player/1/scene/2/entity/cached";
    try fs.writeFile(cached_path, "y");
    try expectRead(&fs, cached_path, "y");
    var hook_b = DeleteOnLockRefreshHook{ .root = &root, .path = cached_path };
    fs.setTestHook(hook_b.hook());
    try testing.expectEqual(@as(?FileSystem.FileLock, null), try fs.lockFile(cached_path));
    fs.setTestHook(null);
    try expectDiskAbsent(&root, cached_path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    try testing.expect(!try fs.debugIsFileLockHeld(cached_path));
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
    try expectQuiescent(&fs);
}

test "R1-T14 repeated unlock calls do not double-release entries or locks" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/next";
    try fs.writeFile(path, "v");
    try expectRead(&fs, path, "v");

    var lock = (try fs.lockFile(path)).?;
    const before_release = fs.debugLockStats();
    const before_entries = fs.debugEntryStats();
    var copy = lock;
    try copy.unlock(null);

    const after_first = fs.debugLockStats();
    try testing.expectEqual(before_release.released + 1, after_first.released);
    try testing.expectEqual(@as(usize, 0), after_first.active);
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try testing.expectEqual(before_entries.destroyed, fs.debugEntryStats().destroyed);

    try testing.expectError(error.LockAlreadyReleased, lock.unlock(null));
    try testing.expectError(error.LockAlreadyReleased, lock.unlock("changed"));
    try testing.expectError(error.LockAlreadyReleased, copy.unlock(null));

    const after_repeat = fs.debugLockStats();
    try testing.expectEqual(after_first.released, after_repeat.released);
    try testing.expectEqual(@as(usize, 0), after_repeat.active);
    try testing.expectEqual(before_entries.destroyed, fs.debugEntryStats().destroyed);
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try expectDisk(&root, path, "v");
    try expectRead(&fs, path, "v");
    try expectQuiescent(&fs);
}

test "R1-T15 detach then last lease release destroys Entry exactly once" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "old");
    try expectRead(&fs, path, "old");
    const base = fs.debugEntryStats();
    try testing.expectEqual(@as(usize, 1), base.created - base.destroyed);

    var lock = (try fs.lockFile(path)).?;
    try testing.expectEqual(@as(?usize, 2), try fs.debugCacheRefs(path));

    try fs.deleteFile(path);
    try expectDiskAbsent(&root, path);
    try testing.expectEqual(@as(usize, 0), try fs.debugCacheCount());
    const detached = fs.debugEntryStats();
    try testing.expectEqual(base.destroyed, detached.destroyed);
    try testing.expectEqualStrings("old", lock.content);

    var copy = lock;
    try copy.unlock(null);
    const destroyed = fs.debugEntryStats();
    try testing.expectEqual(base.destroyed + 1, destroyed.destroyed);
    try testing.expectEqual(@as(usize, 0), fs.debugLockStats().active);
    try testing.expectEqual(@as(usize, 0), try fs.debugPathLockCount());

    try testing.expectError(error.LockAlreadyReleased, lock.unlock(null));
    try testing.expectError(error.LockAlreadyReleased, copy.unlock(null));
    try testing.expectEqual(base.destroyed + 1, fs.debugEntryStats().destroyed);
    try expectQuiescent(&fs);
}

test "R1-T16 map_lock stays available while disk write is blocked" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root, true);
    defer fs.deinit();

    const path = "player/1/scene/2/entity/3/config";
    try fs.writeFile(path, "one");
    try expectRead(&fs, path, "one");

    var hook = BlockingWriteHook{};
    fs.setTestHook(hook.hook());
    var writer = try io.concurrent(writeTask, .{ &fs, path, "two" });
    try hook.entered.wait(io);

    // Writer is paused inside disk I/O holding io_lock; map_lock must still be
    // acquirable for diagnostics and metadata-only readers.
    try testing.expectEqual(@as(usize, 1), try fs.debugCacheCount());
    try testing.expect(try fs.debugCacheContains(path));
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));

    hook.release.post(io);
    try writer.await(io);
    fs.setTestHook(null);

    try expectDisk(&root, path, "two");
    try expectRead(&fs, path, "two");
    try testing.expectEqual(@as(?usize, 1), try fs.debugCacheRefs(path));
    try expectQuiescent(&fs);
}
