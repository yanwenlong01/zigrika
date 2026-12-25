const FileSystem = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

/// Maximum byte length accepted for a state-internal relative path.
pub const max_state_path_bytes: usize = 512;

io: Io,
gpa: Allocator,
root_dir: Io.Dir,
map_lock: Io.Mutex = .init,
map: std.StringArrayHashMapUnmanaged(*FileEntry) = .empty,
watchers_lock: Io.Mutex = .init,
watchers: std.ArrayList(*WatchSubscriber) = .empty,

// Test-only fault injection. Production paths always leave this null.
test_fault: ?TestFault = null,

// Diagnostics used by C1 tests to verify lock and cache invariants.
lease_seq: std.atomic.Value(usize) = .init(0),
acquired_locks: std.atomic.Value(usize) = .init(0),
released_locks: std.atomic.Value(usize) = .init(0),
active_locks: std.atomic.Value(usize) = .init(0),
disk_reads: std.atomic.Value(usize) = .init(0),

pub const TestFault = enum {
    open_file_fail,
    write_file_fail,
    delete_file_fail,
    delete_tree_fail,
    cache_update_fail,
    lock_fail,
};

pub fn setTestFault(fs: *FileSystem, fault: ?TestFault) void {
    fs.test_fault = fault;
}

pub const LockStats = struct {
    acquired: usize,
    released: usize,
    active: usize,
};

pub fn debugLockStats(fs: *FileSystem) LockStats {
    return .{
        .acquired = fs.acquired_locks.load(.acquire),
        .released = fs.released_locks.load(.acquire),
        .active = fs.active_locks.load(.acquire),
    };
}

pub fn debugDiskReadCount(fs: *FileSystem) usize {
    return fs.disk_reads.load(.acquire);
}

pub fn debugCacheCount(fs: *FileSystem) !usize {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);
    return fs.map.count();
}

pub fn debugCacheContains(fs: *FileSystem, path: []const u8) !bool {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);
    return fs.map.contains(path);
}

pub fn debugCacheRefs(fs: *FileSystem, path: []const u8) !?usize {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);
    const entry = fs.map.get(path) orelse return null;
    return entry.refs.load(.acquire);
}

pub fn debugIsFileLockHeld(fs: *FileSystem, path: []const u8) !bool {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);
    const entry = fs.map.get(path) orelse return false;
    return entry.active_lease_id.load(.acquire) != 0;
}

const FileEntry = struct {
    /// Owned copy of the canonical root-relative cache key.
    path: []const u8,
    /// Owned file content; never mutated in place while any lease references it.
    content: []const u8,
    mtime_ns: i96,
    /// Serializes lockFile() owners of this path. Never acquired by
    /// readFile/writeFile/deleteFile/deleteTree, so callers holding a FileLock
    /// can still call those operations on the same path without re-entrant
    /// deadlock.
    file_lock: Io.Mutex = .init,
    /// One reference belongs to the cache map; each granted FileLock lease adds
    /// one. The entry is freed exactly when the last reference is dropped, and
    /// only after it has been detached from the map.
    refs: std.atomic.Value(usize) = .init(1),
    detached: bool = false,
    /// 0 when no lockFile() lease is currently active.
    active_lease_id: std.atomic.Value(usize) = .init(0),
    owner_thread: std.atomic.Value(usize) = .init(0),
};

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

pub const StatePathError = error{
    EmptyPath,
    PathTooLong,
    AbsolutePath,
    PathTraversal,
    InvalidPathComponent,
};

/// Validates a path relative to the state root.
///
/// Rules:
/// - must be non-empty and at most `max_state_path_bytes`;
/// - must be relative (no leading '/' or '\\', no drive/stream ':' prefix);
/// - components are separated by '/' only; '\\', NUL, empty components,
///   trailing '/', and '.' components are rejected;
/// - '..' components are rejected (no traversal outside the state root).
pub fn validateStatePath(path: []const u8) StatePathError!void {
    if (path.len == 0) return error.EmptyPath;
    if (path.len > max_state_path_bytes) return error.PathTooLong;
    if (path[0] == '/' or path[0] == '\\') return error.AbsolutePath;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPathComponent;
    if (std.mem.indexOfScalar(u8, path, ':') != null) return error.AbsolutePath;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return error.InvalidPathComponent;
    if (path[path.len - 1] == '/') return error.InvalidPathComponent;

    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0) return error.InvalidPathComponent;
        if (std.mem.eql(u8, component, ".")) return error.InvalidPathComponent;
        if (std.mem.eql(u8, component, "..")) return error.PathTraversal;
    }
}

/// True when `path` equals `prefix` or is a descendant of `prefix` on a path
/// component boundary. Prevents "player/1" from matching "player/10".
fn hasPathPrefix(path: []const u8, prefix: []const u8) bool {
    if (path.len == prefix.len) return std.mem.eql(u8, path, prefix);
    if (path.len < prefix.len + 1) return false;
    return std.mem.startsWith(u8, path, prefix) and path[prefix.len] == '/';
}

pub fn sceneDataDirPath(buf: []u8, player_id: i32) ![]const u8 {
    return std.fmt.bufPrint(buf, "player/{d}/scene", .{player_id});
}

pub fn sceneDirPath(buf: []u8, player_id: i32, scene_id: i32) ![]const u8 {
    return std.fmt.bufPrint(buf, "player/{d}/scene/{d}", .{ player_id, scene_id });
}

pub fn sceneEntityDirPath(buf: []u8, player_id: i32, scene_id: i32) ![]const u8 {
    return std.fmt.bufPrint(buf, "player/{d}/scene/{d}/entity", .{ player_id, scene_id });
}

pub fn entityDirPath(buf: []u8, player_id: i32, scene_id: i32, net_id: i64) ![]const u8 {
    return std.fmt.bufPrint(buf, "player/{d}/scene/{d}/entity/{d}", .{ player_id, scene_id, net_id });
}

/// Opens the single state root. All FileSystem APIs take paths relative to this
/// handle, never paths relative to the process cwd.
///
/// Rule:
/// - empty root or NUL byte -> error.EmptyStateDir / error.InvalidStateDir;
/// - relative roots ("state", "../state", ...) resolve once, at init, against cwd;
/// - absolute roots (including a filesystem root) are opened through the
///   platform absolute-directory API and then used as the sole state root;
/// - in every case state-internal paths remain validated relative paths, so
///   the root directory itself can never be deleted or escaped.
pub fn init(gpa: Allocator, io: Io, root_path: []const u8) !FileSystem {
    if (root_path.len == 0) return error.EmptyStateDir;
    if (std.mem.indexOfScalar(u8, root_path, 0) != null) return error.InvalidStateDir;

    const root_dir = if (std.fs.path.isAbsolute(root_path))
        try Io.Dir.openDirAbsolute(io, root_path, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });

    return .{ .root_dir = root_dir, .gpa = gpa, .io = io };
}

pub fn deinit(fs: *FileSystem) void {
    var iterator = fs.map.iterator();
    while (iterator.next()) |entry| {
        const file_entry = entry.value_ptr.*;
        std.debug.assert(file_entry.refs.load(.acquire) == 1);
        fs.gpa.free(file_entry.content);
        fs.gpa.free(file_entry.path);
        fs.gpa.destroy(file_entry);
    }

    for (fs.watchers.items) |watcher| {
        fs.gpa.free(watcher.basepath);
        fs.gpa.destroy(watcher);
    }

    fs.watchers.deinit(fs.gpa);
    fs.map.deinit(fs.gpa);
    fs.root_dir.close(fs.io);
}

fn destroyEntry(fs: *FileSystem, entry: *FileEntry) void {
    fs.gpa.free(entry.content);
    fs.gpa.free(entry.path);
    fs.gpa.destroy(entry);
}

fn releaseEntryRef(fs: *FileSystem, entry: *FileEntry) void {
    const prev = entry.refs.fetchSub(1, .acq_rel);
    std.debug.assert(prev >= 1);
    if (prev == 1) {
        std.debug.assert(entry.detached);
        fs.destroyEntry(entry);
    }
}

/// Removes an entry from the map and drops the cache reference. If leases are
/// still active, the entry (and its content/path) stays alive until the last
/// lease is released.
fn detachEntryLocked(fs: *FileSystem, entry: *FileEntry) void {
    std.debug.assert(!entry.detached);
    const removed = fs.map.fetchSwapRemove(entry.path) orelse unreachable;
    std.debug.assert(removed.value == entry);
    entry.detached = true;
    fs.releaseEntryRef(entry);
}

fn dropCachePrefixLocked(fs: *FileSystem, prefix: []const u8) usize {
    var removed: usize = 0;
    var i: usize = 0;
    while (i < fs.map.count()) {
        const entry = fs.map.values()[i];
        if (hasPathPrefix(entry.path, prefix)) {
            const kv = fs.map.fetchSwapRemove(entry.path) orelse unreachable;
            std.debug.assert(kv.value == entry);
            entry.detached = true;
            fs.releaseEntryRef(entry);
            removed += 1;
        } else i += 1;
    }
    return removed;
}

/// Installs new content for an existing mapped entry. Always consumes
/// `owned_content`. If active leases reference the old content, the old entry
/// is detached from the map and kept alive by its leases while a fresh entry is
/// published under the same key.
fn storeContentLocked(fs: *FileSystem, entry: *FileEntry, owned_content: []const u8, mtime_ns: i96) !*FileEntry {
    if (entry.refs.load(.acquire) == 1) {
        fs.gpa.free(entry.content);
        entry.content = owned_content;
        entry.mtime_ns = mtime_ns;
        return entry;
    }

    const key = fs.gpa.dupe(u8, entry.path) catch |err| {
        fs.gpa.free(owned_content);
        return err;
    };
    const fresh = fs.gpa.create(FileEntry) catch |err| {
        fs.gpa.free(key);
        fs.gpa.free(owned_content);
        return err;
    };
    fresh.* = .{
        .path = key,
        .content = owned_content,
        .mtime_ns = mtime_ns,
    };

    fs.map.ensureUnusedCapacity(fs.gpa, 1) catch |err| {
        fs.gpa.free(key);
        fs.gpa.free(owned_content);
        fs.gpa.destroy(fresh);
        return err;
    };

    const removed = fs.map.fetchSwapRemove(entry.path) orelse unreachable;
    std.debug.assert(removed.value == entry);
    entry.detached = true;
    fs.releaseEntryRef(entry);
    fs.map.putAssumeCapacity(key, fresh);
    return fresh;
}

fn statFileMtimeNsLocked(fs: *FileSystem, path: []const u8) !?i96 {
    const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.mtime.toNanoseconds();
}

fn readEntireFileAllocLocked(fs: *FileSystem, sub_path: []const u8) !?[]u8 {
    if (fs.test_fault == .open_file_fail) return error.AccessDenied;

    var file = fs.root_dir.openFile(fs.io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    defer file.close(fs.io);
    _ = fs.disk_reads.fetchAdd(1, .monotonic);

    var reader = file.reader(fs.io, "");
    return try reader.interface.allocRemaining(fs.gpa, .unlimited);
}

pub fn readFile(fs: *FileSystem, caller_gpa: Allocator, path: []const u8) !?[:0]u8 {
    try validateStatePath(path);
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.map.get(path)) |entry| {
        const disk_mtime_ns = (try fs.statFileMtimeNsLocked(path)) orelse {
            fs.detachEntryLocked(entry);
            return null;
        };

        if (disk_mtime_ns == entry.mtime_ns) {
            return try caller_gpa.dupeZ(u8, entry.content);
        }

        const new_content = (try fs.readEntireFileAllocLocked(path)) orelse {
            fs.detachEntryLocked(entry);
            return null;
        };

        const result = caller_gpa.dupeZ(u8, new_content) catch |err| {
            fs.gpa.free(new_content);
            return err;
        };
        errdefer caller_gpa.free(result);

        _ = try fs.storeContentLocked(entry, new_content, disk_mtime_ns);
        return result;
    }

    const disk_mtime_ns = (try fs.statFileMtimeNsLocked(path)) orelse return null;
    const content = (try fs.readEntireFileAllocLocked(path)) orelse return null;
    errdefer fs.gpa.free(content);

    const result = try caller_gpa.dupeZ(u8, content);
    errdefer caller_gpa.free(result);

    const key = try fs.gpa.dupe(u8, path);
    errdefer fs.gpa.free(key);
    const entry = try fs.gpa.create(FileEntry);
    errdefer fs.gpa.destroy(entry);
    entry.* = .{
        .path = key,
        .content = content,
        .mtime_ns = disk_mtime_ns,
    };
    try fs.map.put(fs.gpa, key, entry);
    return result;
}

pub fn readDir(fs: *FileSystem, path: []const u8) !?ReadDir {
    try validateStatePath(path);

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

/// Returns true when `path` exists as a directory containing at least one
/// subdirectory. `FileNotFound` is reported as `false`; every other error
/// (permissions, not-a-directory, IO) is propagated so callers can fail closed
/// instead of treating unreadable data as "absent".
pub fn hasSubdirectory(fs: *FileSystem, path: []const u8) !bool {
    try validateStatePath(path);

    var dir = fs.root_dir.openDir(fs.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer dir.close(fs.io);

    var iterator = dir.iterate();
    while (try iterator.next(fs.io)) |entry| {
        if (entry.kind == .directory) return true;
    }
    return false;
}

fn makeDirAndWriteFileLocked(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    if (std.mem.findScalarLast(u8, path, '/')) |last_segment_begin| {
        const dir_path = path[0..last_segment_begin];
        try fs.root_dir.createDirPath(fs.io, dir_path);
    }

    const file = try fs.root_dir.createFile(fs.io, path, .{});
    defer file.close(fs.io);

    if (fs.test_fault == .write_file_fail) {
        const partial_len = @min(content.len, 1);
        if (partial_len > 0) file.writeStreamingAll(fs.io, content[0..partial_len]) catch {};
        return error.AccessDenied;
    }

    try file.writeStreamingAll(fs.io, content);
}

/// Writes the file to disk first. Cache state is updated only after the disk
/// write succeeds; a failed disk write leaves the previous cache state intact
/// (never marking the new content successful).
pub fn writeFile(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    try validateStatePath(path);
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    const existing = fs.map.get(path);

    // Pre-allocate all cache structures before touching the disk so allocation
    // failure cannot leave a half-updated cache after a successful disk write.
    const new_content = try fs.gpa.dupe(u8, content);
    var content_owned = true;
    defer if (content_owned) fs.gpa.free(new_content);

    var pending_entry: ?*FileEntry = null;
    defer if (pending_entry) |entry| {
        fs.gpa.free(entry.path);
        fs.gpa.destroy(entry);
    };

    if (existing == null) {
        try fs.map.ensureUnusedCapacity(fs.gpa, 1);
        const key = try fs.gpa.dupe(u8, path);
        const entry = fs.gpa.create(FileEntry) catch |err| {
            fs.gpa.free(key);
            return err;
        };
        entry.* = .{
            .path = key,
            .content = "",
            .mtime_ns = 0,
        };
        pending_entry = entry;
    }

    try fs.makeDirAndWriteFileLocked(path, content);

    const mirror_mtime_ns: i96 = (fs.statFileMtimeNsLocked(path) catch null) orelse 0;

    if (fs.test_fault == .cache_update_fail) {
        if (existing) |entry| fs.detachEntryLocked(entry);
        return error.OutOfMemory;
    }

    if (existing) |entry| {
        // storeContentLocked always consumes new_content, even on error.
        content_owned = false;
        const stored = fs.storeContentLocked(entry, new_content, mirror_mtime_ns);
        if (stored) |_| {} else |err| {
            // Disk already holds the new content; do not leave an old cache
            // entry claiming the previous value.
            if (!entry.detached) fs.detachEntryLocked(entry);
            return err;
        }
    } else {
        const entry = pending_entry.?;
        pending_entry = null;
        entry.content = new_content;
        entry.mtime_ns = mirror_mtime_ns;
        content_owned = false;
        fs.map.putAssumeCapacity(entry.path, entry);
    }
}

/// Deletes a file and invalidates its cache entry. The cache entry is dropped
/// only after the disk delete succeeds (or the file is already absent). A
/// failed disk delete leaves the cache untouched and returns the IO error.
pub fn deleteFile(fs: *FileSystem, path: []const u8) !void {
    try validateStatePath(path);
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.test_fault == .delete_file_fail) return error.AccessDenied;

    fs.root_dir.deleteFile(fs.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    if (fs.map.get(path)) |entry| fs.detachEntryLocked(entry);
}

/// Recursively deletes `path` and invalidates every cache entry equal to or
/// beneath `path` using path-component boundaries. Cache invalidation runs for
/// both success and failure because directory deletion is non-atomic and may
/// have removed part of the tree; the original IO error is returned.
pub fn deleteTree(fs: *FileSystem, path: []const u8) !void {
    try validateStatePath(path);
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.test_fault == .delete_tree_fail) {
        _ = fs.dropCachePrefixLocked(path);
        return error.AccessDenied;
    }

    const result = fs.root_dir.deleteTree(fs.io, path);
    _ = fs.dropCachePrefixLocked(path);
    return result;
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
                    if (!(try fs.isChangeAcknowledged(entry.path, file_stat.mtime.toNanoseconds()))) {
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

fn isChangeAcknowledged(fs: *FileSystem, path: []const u8, mtime_ns: i96) !bool {
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    const entry = fs.map.get(path) orelse return false;
    return entry.mtime_ns >= mtime_ns;
}

pub const FileLock = struct {
    fs: *FileSystem,
    entry: *FileEntry,
    content: []const u8,
    mutex: *Io.Mutex,
    lease_id: usize,

    /// Releases the file lock and its lease reference. If `replace_with` is
    /// given, the new content is written through the regular writeFile path
    /// after the lock is released (disk first, then cache).
    pub fn unlock(lock: *FileLock, replace_with: ?[]const u8) !void {
        const fs = lock.fs;
        const entry = lock.entry;

        if (entry.active_lease_id.cmpxchgStrong(lock.lease_id, 0, .acq_rel, .acquire) != null)
            return error.LockAlreadyReleased;
        entry.owner_thread.store(0, .release);

        var path_buf: [max_state_path_bytes]u8 = undefined;
        const path_copy: ?[]const u8 = if (replace_with != null) blk: {
            const len = entry.path.len;
            std.debug.assert(len <= path_buf.len);
            @memcpy(path_buf[0..len], entry.path);
            break :blk path_buf[0..len];
        } else null;

        lock.mutex.unlock(fs.io);
        _ = fs.released_locks.fetchAdd(1, .monotonic);
        _ = fs.active_locks.fetchSub(1, .monotonic);
        fs.releaseEntryRef(entry);

        if (replace_with) |new_content| {
            return try fs.writeFile(path_copy.?, new_content);
        }
    }
};

/// Acquires the exclusive per-path file lock.
///
/// Lifecycle rules:
/// - Returns null when the file does not exist (or vanishes during refresh),
///   never holding the mutex or a cache lease in that case.
/// - Every error path releases the mutex if it was acquired and leaves no
///   lease or cache entry behind for newly created entries.
/// - Successful locks hold one lease reference; `unlock` releases the mutex,
///   the lease, and (when detached) the entry exactly once.
/// - Re-entrant lockFile on the same path from the thread already holding the
///   lease returns error.FileLockReentrant instead of dead-locking.
pub fn lockFile(fs: *FileSystem, path: []const u8) !?FileLock {
    try validateStatePath(path);
    try fs.map_lock.lock(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.test_fault == .lock_fail) return error.AccessDenied;

    var entry: *FileEntry = undefined;
    if (fs.map.get(path)) |existing| {
        entry = existing;
    } else {
        const stat_mtime_ns = (try fs.statFileMtimeNsLocked(path)) orelse return null;
        const content = (try fs.readEntireFileAllocLocked(path)) orelse return null;
        errdefer fs.gpa.free(content);

        const key = try fs.gpa.dupe(u8, path);
        errdefer fs.gpa.free(key);
        const new_entry = try fs.gpa.create(FileEntry);
        errdefer fs.gpa.destroy(new_entry);
        new_entry.* = .{
            .path = key,
            .content = content,
            .mtime_ns = stat_mtime_ns,
        };
        try fs.map.put(fs.gpa, key, new_entry);
        entry = new_entry;
    }

    const current_thread: usize = @intCast(std.Thread.getCurrentId());
    if (entry.active_lease_id.load(.acquire) != 0 and entry.owner_thread.load(.acquire) == current_thread)
        return error.FileLockReentrant;

    entry.file_lock.lock(fs.io) catch |err| return err;

    const disk_mtime_ns = fs.statFileMtimeNsLocked(path) catch |err| {
        entry.file_lock.unlock(fs.io);
        return err;
    };
    const mtime_ns = disk_mtime_ns orelse {
        entry.file_lock.unlock(fs.io);
        if (!entry.detached) fs.detachEntryLocked(entry);
        return null;
    };

    if (mtime_ns != entry.mtime_ns) {
        const new_content = (fs.readEntireFileAllocLocked(path) catch |err| {
            entry.file_lock.unlock(fs.io);
            return err;
        }) orelse {
            entry.file_lock.unlock(fs.io);
            if (!entry.detached) fs.detachEntryLocked(entry);
            return null;
        };

        // No other lease can be active while we hold file_lock; any transient
        // extra reference belongs to an unlock() that already finished using
        // the content, so replacing in place is safe.
        fs.gpa.free(entry.content);
        entry.content = new_content;
        entry.mtime_ns = mtime_ns;
    }

    const lease_id = fs.lease_seq.fetchAdd(1, .monotonic) + 1;
    entry.owner_thread.store(current_thread, .release);
    entry.active_lease_id.store(lease_id, .release);
    _ = entry.refs.fetchAdd(1, .acq_rel);
    _ = fs.acquired_locks.fetchAdd(1, .monotonic);
    _ = fs.active_locks.fetchAdd(1, .monotonic);

    return .{
        .fs = fs,
        .entry = entry,
        .content = entry.content,
        .mutex = &entry.file_lock,
        .lease_id = lease_id,
    };
}
