const FileSystem = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

io: Io,
gpa: Allocator,
root_dir: Io.Dir,
map_lock: Io.Mutex = .init,
// Serializes numeric counter read-modify-write operations within this FileSystem instance.
counter_lock: Io.Mutex = .init,
// Serializes account creation and account-to-player link updates within this FileSystem instance.
account_lock: Io.Mutex = .init,
map: std.StringArrayHashMapUnmanaged(FileEntry) = .empty,
next_file_generation: u64 = 1,
watchers_lock: Io.Mutex = .init,
watchers: std.ArrayList(*WatchSubscriber) = .empty,

const FileEntry = struct {
    // File locks outlive map_lock while a caller holds FileLock. Keep the
    // mutex allocation stable when StringArrayHashMap grows and relocates entries.
    // The generation also prevents an invalidated lock from matching a later
    // cache entry if the allocator reuses the same mutex address.
    file_lock: *Io.Mutex,
    generation: u64,
    content: ?[]const u8,
    mtime: i64,
};

fn createFileLock(gpa: Allocator) !*Io.Mutex {
    const mutex = try gpa.create(Io.Mutex);
    mutex.* = .init;
    return mutex;
}

fn nextFileGeneration(fs: *FileSystem) !u64 {
    const generation = fs.next_file_generation;
    fs.next_file_generation = std.math.add(u64, generation, 1) catch
        return error.FileGenerationExhausted;
    return generation;
}

fn currentFileEntry(
    map: *std.StringArrayHashMapUnmanaged(FileEntry),
    path: []const u8,
    expected_generation: u64,
) ?*FileEntry {
    const cached = map.getPtr(path) orelse return null;
    if (cached.generation != expected_generation) return null;
    return cached;
}

fn invalidateCachedContent(gpa: Allocator, entry: *FileEntry) void {
    if (entry.content) |content| gpa.free(content);
    entry.content = null;
    entry.mtime = 0;
}

const WatchSubscriber = struct {
    basepath: []const u8,
    awaiter: *Io.Queue(Changes),
    dead: bool = false,
};

pub const ReadDir = struct {
    pub const Entry = struct {
        path: []const u8,
        kind: Io.File.Kind,

        pub fn basename(entry: Entry) []const u8 {
            return if (std.mem.findScalarLast(u8, entry.path, '/')) |last_segment_begin|
                entry.path[last_segment_begin + 1 ..]
            else
                entry.path;
        }
    };

    entries: []const Entry,
    arena: ArenaAllocator,

    pub fn deinit(readdir: ReadDir) void {
        readdir.arena.deinit();
    }
};

pub fn init(gpa: Allocator, io: Io, root_path: []const u8) !FileSystem {
    const root_dir = try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    return .{ .root_dir = root_dir, .gpa = gpa, .io = io };
}

pub fn deinit(fs: *FileSystem) void {
    var iterator = fs.map.iterator();
    while (iterator.next()) |entry| {
        fs.gpa.free(entry.key_ptr.*);
        fs.gpa.destroy(entry.value_ptr.file_lock);

        if (entry.value_ptr.content) |content|
            fs.gpa.free(content);
    }

    for (fs.watchers.items) |watcher| {
        fs.gpa.free(watcher.basepath);
        fs.gpa.destroy(watcher);
    }

    fs.watchers.deinit(fs.gpa);
    fs.map.deinit(fs.gpa);
    fs.root_dir.close(fs.io);
}

pub fn readFile(fs: *FileSystem, caller_gpa: Allocator, path: []const u8) !?[:0]u8 {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.map.getPtr(path)) |cached| {
        try cached.file_lock.lock(fs.io);
        defer cached.file_lock.unlock(fs.io);

        const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (cached.content) |content| {
                    fs.gpa.free(content);
                    cached.content = null;
                }
                return null;
            },
            else => return err,
        };

        if (cached.content == null or stat.mtime.toSeconds() > cached.mtime) {
            const disk_content = (try readEntireFileAlloc(fs.io, fs.root_dir, path, fs.gpa)) orelse return null;
            errdefer fs.gpa.free(disk_content);
            const content = try caller_gpa.dupeZ(u8, disk_content);

            if (cached.content) |old_content| fs.gpa.free(old_content);
            cached.mtime = stat.mtime.toSeconds();
            cached.content = disk_content;
            return content;
        }

        return try caller_gpa.dupeZ(u8, cached.content.?);
    } else {
        const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };

        const cached_content = (try readEntireFileAlloc(fs.io, fs.root_dir, path, fs.gpa)) orelse return null;
        errdefer fs.gpa.free(cached_content);

        const content = try caller_gpa.dupeZ(u8, cached_content);
        errdefer caller_gpa.free(content);

        const path_copy = try fs.gpa.dupe(u8, path);
        errdefer fs.gpa.free(path_copy);

        const file_lock = try createFileLock(fs.gpa);
        errdefer fs.gpa.destroy(file_lock);

        try fs.map.put(fs.gpa, path_copy, .{
            .file_lock = file_lock,
            .generation = try nextFileGeneration(fs),
            .content = cached_content,
            .mtime = stat.mtime.toSeconds(),
        });

        return content;
    }
}

pub fn readDir(fs: *FileSystem, path: []const u8) !?ReadDir {
    var dir = fs.root_dir.openDir(fs.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    defer dir.close(fs.io);

    var arena = ArenaAllocator.init(fs.gpa);
    errdefer arena.deinit();

    var entries: std.ArrayList(ReadDir.Entry) = .empty;

    var walker = try Io.Dir.walk(dir, fs.gpa);
    defer walker.deinit();

    while (try walker.next(fs.io)) |entry| {
        try entries.append(arena.allocator(), .{
            .path = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}", .{ path, entry.path }),
            .kind = entry.kind,
        });
    }

    return .{
        .entries = entries.items,
        .arena = arena,
    };
}

fn readEntireFileAlloc(io: Io, dir: Io.Dir, sub_path: []const u8, a: Allocator) !?[]u8 {
    var file = dir.openFile(io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    defer file.close(io);

    var reader = file.reader(io, "");
    return try reader.interface.allocRemaining(a, .unlimited);
}

pub fn writeFile(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    const new_content = try fs.gpa.dupe(u8, content);
    errdefer fs.gpa.free(new_content);

    if (fs.map.getPtr(path)) |cached| {
        try cached.file_lock.lock(fs.io);
        defer cached.file_lock.unlock(fs.io);

        makeDirAndWriteFile(fs.io, fs.root_dir, path, content) catch |err| {
            // A streaming write may have truncated the on-disk file before
            // failing. Never keep serving the pre-write bytes from cache.
            invalidateCachedContent(fs.gpa, cached);
            return err;
        };

        const realtime_clock: Io.Clock = .real;
        cached.mtime = @intCast(realtime_clock.now(fs.io).toSeconds());
        if (cached.content) |old_content| fs.gpa.free(old_content);
        cached.content = new_content;
    } else {
        const path_copy = try fs.gpa.dupe(u8, path);
        errdefer fs.gpa.free(path_copy);

        const file_lock = try createFileLock(fs.gpa);
        errdefer fs.gpa.destroy(file_lock);
        const generation = try nextFileGeneration(fs);

        // Reserve the cache slot before touching disk. Once the write succeeds,
        // inserting the corresponding cache entry must not fail due to map growth.
        try fs.map.ensureUnusedCapacity(fs.gpa, 1);
        try makeDirAndWriteFile(fs.io, fs.root_dir, path, content);

        const realtime_clock: Io.Clock = .real;
        try fs.map.put(fs.gpa, path_copy, .{
            .file_lock = file_lock,
            .generation = generation,
            .content = new_content,
            .mtime = @intCast(realtime_clock.now(fs.io).toSeconds()),
        });
    }
}

pub fn deleteFile(fs: *FileSystem, path: []const u8) !void {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.map.getPtr(path)) |cached| {
        const file_lock = cached.file_lock;
        try file_lock.lock(fs.io);

        fs.root_dir.deleteFile(fs.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                file_lock.unlock(fs.io);
                return err;
            },
        };

        // Remove the cache entry as well as the disk file. A FileLock that was
        // already outstanding will then fail its identity check on writeback
        // instead of recreating a file that deleteFile has just removed.
        file_lock.unlock(fs.io);
        const removed = fs.map.fetchSwapRemove(path) orelse unreachable;
        fs.gpa.free(removed.key);
        fs.gpa.destroy(removed.value.file_lock);
        if (removed.value.content) |content| fs.gpa.free(content);
    } else {
        fs.root_dir.deleteFile(fs.io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
}

fn isPathWithinTree(path: []const u8, tree_path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, tree_path)) return false;
    if (path.len == tree_path.len) return true;
    return path[tree_path.len] == '/';
}

fn removeCachedTreeEntries(
    io: Io,
    gpa: Allocator,
    map: *std.StringArrayHashMapUnmanaged(FileEntry),
    tree_path: []const u8,
) !void {
    var index: usize = 0;
    while (index < map.count()) {
        const key = map.keys()[index];
        if (!isPathWithinTree(key, tree_path)) {
            index += 1;
            continue;
        }

        // lockFile deliberately releases map_lock while retaining this
        // per-file mutex. Wait for any outstanding FileLock before freeing
        // the cached entry or its content.
        const cached = map.getPtr(key) orelse unreachable;
        try cached.file_lock.lock(io);
        cached.file_lock.unlock(io);

        const removed = map.fetchSwapRemove(key) orelse unreachable;
        gpa.free(removed.key);
        gpa.destroy(removed.value.file_lock);
        if (removed.value.content) |content| gpa.free(content);
    }
}

test "filesystem file generations fail safely at integer exhaustion" {
    var fs: FileSystem = .{
        .io = undefined,
        .gpa = std.testing.allocator,
        .root_dir = undefined,
        .next_file_generation = std.math.maxInt(u64),
    };

    try std.testing.expectError(error.FileGenerationExhausted, nextFileGeneration(&fs));
    try std.testing.expectEqual(std.math.maxInt(u64), fs.next_file_generation);

    fs.next_file_generation = 41;
    try std.testing.expectEqual(@as(u64, 41), try nextFileGeneration(&fs));
    try std.testing.expectEqual(@as(u64, 42), fs.next_file_generation);
}

test "failed file writes invalidate stale cached bytes" {
    const allocator = std.testing.allocator;
    var entry: FileEntry = .{
        .file_lock = try createFileLock(allocator),
        .generation = 1,
        .content = try allocator.dupe(u8, "old cached bytes"),
        .mtime = 123,
    };
    defer allocator.destroy(entry.file_lock);

    invalidateCachedContent(allocator, &entry);
    try std.testing.expect(entry.content == null);
    try std.testing.expectEqual(@as(i64, 0), entry.mtime);
}

test "filesystem file-lock mutexes remain stable when the cache map grows" {
    const allocator = std.testing.allocator;
    var map: std.StringArrayHashMapUnmanaged(FileEntry) = .empty;
    defer {
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.destroy(entry.value_ptr.file_lock);
            if (entry.value_ptr.content) |content| allocator.free(content);
        }
        map.deinit(allocator);
    }

    const stable_lock = try createFileLock(allocator);
    const stable_key = try allocator.dupe(u8, "held/file");
    map.put(allocator, stable_key, .{
        .file_lock = stable_lock,
        .generation = 1,
        .content = null,
        .mtime = 0,
    }) catch |err| {
        allocator.destroy(stable_lock);
        allocator.free(stable_key);
        return err;
    };

    for (0..128) |index| {
        const key = try std.fmt.allocPrint(allocator, "other/{d}", .{index});
        const file_lock = createFileLock(allocator) catch |err| {
            allocator.free(key);
            return err;
        };
        const content = allocator.dupe(u8, "cached") catch |err| {
            allocator.destroy(file_lock);
            allocator.free(key);
            return err;
        };
        map.put(allocator, key, .{
            .file_lock = file_lock,
            .generation = @intCast(index + 2),
            .content = content,
            .mtime = 0,
        }) catch |err| {
            allocator.destroy(file_lock);
            allocator.free(key);
            allocator.free(content);
            return err;
        };
    }

    try std.testing.expect(map.get("held/file").?.file_lock == stable_lock);
    try std.testing.expect(currentFileEntry(&map, "held/file", 1) != null);

    const removed = map.fetchSwapRemove("held/file").?;
    allocator.free(removed.key);
    allocator.destroy(removed.value.file_lock);
    if (removed.value.content) |content| allocator.free(content);
    try std.testing.expect(currentFileEntry(&map, "held/file", 1) == null);

    const replacement_lock = try createFileLock(allocator);
    const replacement_key = try allocator.dupe(u8, "held/file");
    map.put(allocator, replacement_key, .{
        .file_lock = replacement_lock,
        .generation = 130,
        .content = null,
        .mtime = 0,
    }) catch |err| {
        allocator.destroy(replacement_lock);
        allocator.free(replacement_key);
        return err;
    };
    try std.testing.expect(currentFileEntry(&map, "held/file", 1) == null);
    // The replacement path is present, but its monotonically newer generation
    // must never be mistaken for the invalidated FileLock's cache entry.
    const replacement = currentFileEntry(&map, "held/file", 130) orelse return error.TestUnexpectedResult;
    try std.testing.expect(replacement.file_lock == replacement_lock);
    try std.testing.expect(replacement.generation != 1);
}

test "filesystem tree membership requires a path boundary" {
    try std.testing.expect(isPathWithinTree("player/1/scene/2/entity/3/role", "player/1/scene/2/entity/3"));
    try std.testing.expect(isPathWithinTree("player/1/scene/2/entity/3", "player/1/scene/2/entity/3"));
    try std.testing.expect(!isPathWithinTree("player/1/scene/2/entity/30/role", "player/1/scene/2/entity/3"));
    try std.testing.expect(!isPathWithinTree("player/1/scene/2/entity", "player/1/scene/2/entity/3"));
}

test "filesystem tree deletion invalidates descendants but preserves sibling cache entries" {
    const allocator = std.testing.allocator;
    var map: std.StringArrayHashMapUnmanaged(FileEntry) = .empty;
    defer {
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.destroy(entry.value_ptr.file_lock);
            if (entry.value_ptr.content) |content| allocator.free(content);
        }
        map.deinit(allocator);
    }

    const entries = [_][]const u8{
        "player/1/scene/2/entity/3/role",
        "player/1/scene/2/entity/3/weapon",
        "player/1/scene/2/entity/30/role",
        "player/1/scene/2/formation_info",
    };
    for (entries, 0..) |path, index| {
        const file_lock = try createFileLock(allocator);
        const key = try allocator.dupe(u8, path);
        const content = try allocator.dupe(u8, "cached");
        map.put(allocator, key, .{
            .file_lock = file_lock,
            .generation = @intCast(index + 1),
            .content = content,
            .mtime = 0,
        }) catch |err| {
            allocator.destroy(file_lock);
            allocator.free(key);
            allocator.free(content);
            return err;
        };
    }

    try removeCachedTreeEntries(std.testing.io, allocator, &map, "player/1/scene/2/entity/3");

    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expect(map.contains("player/1/scene/2/entity/30/role"));
    try std.testing.expect(map.contains("player/1/scene/2/formation_info"));
    try std.testing.expect(!map.contains("player/1/scene/2/entity/3/role"));
    try std.testing.expect(!map.contains("player/1/scene/2/entity/3/weapon"));
}

/// Delete a directory tree and invalidate every cached file below it.
/// map_lock serializes this with readFile/writeFile so no stale cached bytes
/// can survive a successful recursive deletion.
pub fn deleteTree(fs: *FileSystem, path: []const u8) !void {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    // Dir.deleteTree's Zig 0.16 error set does not include FileNotFound;
    // it treats a missing tree as an already-completed deletion.
    try fs.root_dir.deleteTree(fs.io, path);

    try removeCachedTreeEntries(fs.io, fs.gpa, &fs.map, path);
}

pub const Changes = struct {
    files: []const File,
    arena: ArenaAllocator,

    pub const File = struct {
        path: []const u8,

        pub fn basename(file: File) []const u8 {
            return if (std.mem.findScalarLast(u8, file.path, '/')) |last_segment_begin|
                file.path[last_segment_begin + 1 ..]
            else
                file.path;
        }
    };

    pub fn deinit(changes: Changes) void {
        changes.arena.deinit();
    }
};

pub fn waitForChanges(fs: *FileSystem, base_path: []const u8) !Changes {
    // wait through a oneshot queue, similar to a channel

    var queue_buffer: [1]Changes = undefined;
    var awaiter = Io.Queue(Changes).init(queue_buffer[0..]);

    const watcher_ptr = blk: {
        try fs.watchers_lock.lock(fs.io);
        defer fs.watchers_lock.unlock(fs.io);

        const watcher = try fs.gpa.create(WatchSubscriber);
        errdefer fs.gpa.destroy(watcher);
        watcher.* = .{
            .basepath = try fs.gpa.dupe(u8, base_path),
            .awaiter = &awaiter,
        };
        errdefer fs.gpa.free(watcher.basepath);
        try fs.watchers.append(fs.gpa, watcher);
        break :blk watcher;
    };

    return awaiter.getOne(fs.io) catch |err| {
        @atomicStore(bool, &watcher_ptr.dead, true, .seq_cst);
        return err;
    };
}

// Sets up the filesystem watcher. Meant to be ran concurrently.
pub fn watch(fs: *FileSystem) !void {
    const io = fs.io;
    const realtime_clock: Io.Clock = .real;
    const loop_interval = Io.Duration.fromMilliseconds(1000);
    const deprecated_dir = std.fs.Dir.adaptFromNewApi(fs.root_dir);

    while (!io.cancelRequested()) {
        try io.sleep(loop_interval, realtime_clock);

        try fs.watchers_lock.lock(fs.io);
        defer fs.watchers_lock.unlock(fs.io);

        for (fs.watchers.items) |watcher| {
            if (watcher.dead) continue;

            var arena = ArenaAllocator.init(fs.gpa);
            errdefer arena.deinit();

            var changes: std.ArrayList(Changes.File) = .empty;

            var walker = try deprecated_dir.walk(fs.gpa);
            defer walker.deinit();

            while (try walker.next()) |entry| {
                if (entry.kind != .file) continue;
                if (std.mem.startsWith(u8, entry.path, watcher.basepath)) {
                    const file_stat = fs.root_dir.statPath(fs.io, entry.path, .{}) catch continue;
                    if (!(try fs.isChangeAcknowledged(entry.path, file_stat.mtime.toSeconds()))) {
                        try changes.append(arena.allocator(), .{
                            .path = try arena.allocator().dupe(u8, entry.path),
                        });
                    }
                }
            }

            if (changes.items.len > 0) {
                watcher.dead = true;
                try watcher.awaiter.putOne(fs.io, .{
                    .files = changes.items,
                    .arena = arena,
                });
            }
        }

        var i: usize = 0;
        while (i < fs.watchers.items.len) {
            if (fs.watchers.items[i].dead) {
                fs.gpa.free(fs.watchers.items[i].basepath);
                fs.gpa.destroy(fs.watchers.items[i]);
                _ = fs.watchers.swapRemove(i);
            } else i += 1;
        }
    }
}

fn isChangeAcknowledged(fs: *FileSystem, path: []const u8, mtime: i64) !bool {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    const entry = fs.map.getPtr(path) orelse return false;
    return entry.mtime >= mtime;
}

fn makeDirAndWriteFile(io: Io, dir: Io.Dir, sub_path: []const u8, content: []const u8) !void {
    if (std.mem.findScalarLast(u8, sub_path, '/')) |last_segment_begin| {
        const dir_path = sub_path[0..last_segment_begin];
        try dir.createDirPath(io, dir_path);
    }

    const file = try dir.createFile(io, sub_path, .{});
    defer file.close(io);

    try file.writeStreamingAll(io, content);
}

pub const FileLock = struct {
    fs: *FileSystem,
    path: []const u8,
    content: []const u8,
    mutex: *Io.Mutex,
    generation: u64,

    pub fn unlock(lock: *FileLock, replace_with: ?[]const u8) !void {
        if (replace_with) |new_content| {
            // Copy while the original file lock is held because new_content
            // may borrow from the cached bytes that tree deletion invalidates.
            const replacement = lock.fs.gpa.dupe(u8, new_content) catch |err| {
                lock.mutex.unlock(lock.fs.io);
                return err;
            };
            lock.mutex.unlock(lock.fs.io);

            var replacement_transferred = false;
            defer if (!replacement_transferred) lock.fs.gpa.free(replacement);

            // Re-enter through the global lock order (map_lock, then file_lock).
            // A concurrent deleteTree may have removed this entry after the
            // original lock was released. In that case deletion wins: do not
            // recreate the just-deleted path with a delayed FileLock writeback.
            try lock.fs.map_lock.lock(lock.fs.io);
            defer lock.fs.map_lock.unlock(lock.fs.io);

            const cached = currentFileEntry(&lock.fs.map, lock.path, lock.generation) orelse
                return error.FileLockInvalidated;

            try cached.file_lock.lock(lock.fs.io);
            defer cached.file_lock.unlock(lock.fs.io);

            makeDirAndWriteFile(lock.fs.io, lock.fs.root_dir, lock.path, replacement) catch |err| {
                // The disk file may now be partial. Invalidate the old cache
                // rather than allowing same-second mtime checks to hide it.
                invalidateCachedContent(lock.fs.gpa, cached);
                return err;
            };
            const realtime_clock: Io.Clock = .real;
            cached.mtime = @intCast(realtime_clock.now(lock.fs.io).toSeconds());
            if (cached.content) |old_content| lock.fs.gpa.free(old_content);
            cached.content = replacement;
            replacement_transferred = true;
        } else {
            lock.mutex.unlock(lock.fs.io);
        }
    }
};

pub fn lockFile(fs: *FileSystem, path: []const u8) !?FileLock {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.map.getPtr(path)) |cached| {
        try cached.file_lock.lock(fs.io);
        var lock_transferred = false;
        defer if (!lock_transferred) cached.file_lock.unlock(fs.io);

        const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (cached.content) |content| {
                    fs.gpa.free(content);
                    cached.content = null;
                }
                return null;
            },
            else => return err,
        };

        if (cached.content == null or stat.mtime.toSeconds() > cached.mtime) {
            const content = (try readEntireFileAlloc(fs.io, fs.root_dir, path, fs.gpa)) orelse return null;
            errdefer fs.gpa.free(content);

            if (cached.content) |old_content| fs.gpa.free(old_content);
            cached.mtime = stat.mtime.toSeconds();
            cached.content = content;
        }

        if (cached.content) |content| {
            lock_transferred = true;
            return .{
                .fs = fs,
                .path = path,
                .content = content,
                .mutex = cached.file_lock,
                .generation = cached.generation,
            };
        }
        return null;
    } else {
        const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };

        const content = (try readEntireFileAlloc(fs.io, fs.root_dir, path, fs.gpa)) orelse return null;
        var content_transferred = false;
        errdefer if (!content_transferred) fs.gpa.free(content);

        const path_copy = try fs.gpa.dupe(u8, path);
        var path_transferred = false;
        errdefer if (!path_transferred) fs.gpa.free(path_copy);

        const file_lock = try createFileLock(fs.gpa);
        var file_lock_transferred = false;
        errdefer if (!file_lock_transferred) fs.gpa.destroy(file_lock);

        try fs.map.put(fs.gpa, path_copy, .{
            .file_lock = file_lock,
            .generation = try nextFileGeneration(fs),
            .content = content,
            .mtime = stat.mtime.toSeconds(),
        });
        content_transferred = true;
        path_transferred = true;
        file_lock_transferred = true;

        const cached = fs.map.getPtr(path).?;
        try cached.file_lock.lock(fs.io);

        return .{
            .fs = fs,
            .path = path,
            .content = cached.content.?,
            .mutex = cached.file_lock,
            .generation = cached.generation,
        };
    }
}
