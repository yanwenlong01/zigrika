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
/// Lock hierarchy (outermost to innermost):
///   1. per-path `PathLock.mutex` (only lockFile(); NEVER acquired while
///      holding io_lock or map_lock)
///   2. `io_lock`: serializes disk I/O + cache transitions
///   3. `map_lock`: short in-memory map/entry metadata sections only
///
/// Never wait for a PathLock.mutex while holding io_lock or map_lock. Never
/// perform disk I/O while holding map_lock.
io_lock: Io.Mutex = .init,
map_lock: Io.Mutex = .init,
map: std.StringArrayHashMapUnmanaged(*FileEntry) = .empty,
path_locks: std.StringArrayHashMapUnmanaged(*PathLock) = .empty,
/// Active lease_id -> PathLock. Unlock resolves leases through this registry
/// under map_lock; a stale copy of a FileLock can therefore fail with
/// LockAlreadyReleased without dereferencing a freed PathLock.
active_leases: std.AutoHashMapUnmanaged(usize, *PathLock) = .empty,
watchers_lock: Io.Mutex = .init,
watchers: std.ArrayList(*WatchSubscriber) = .empty,

// Test-only fault injection. Production paths always leave this null.
test_fault: ?TestFault = null,
// Test-only observation hook (barriers / fault events). Production null.
test_hook: ?TestHook = null,

// Diagnostics used by C1/C1-R1 tests to verify lock, cache and lifecycle
// invariants.
lease_seq: std.atomic.Value(usize) = .init(0),
acquired_locks: std.atomic.Value(usize) = .init(0),
released_locks: std.atomic.Value(usize) = .init(0),
active_locks: std.atomic.Value(usize) = .init(0),
disk_reads: std.atomic.Value(usize) = .init(0),
entries_created: std.atomic.Value(usize) = .init(0),
entries_destroyed: std.atomic.Value(usize) = .init(0),

pub const TestFault = enum {
    open_file_fail,
    write_file_fail,
    delete_file_fail,
    delete_tree_fail,
    cache_update_fail,
    lock_fail,
};

pub const TestEvent = enum {
    /// About to wait on a path mutex; no io_lock/map_lock is held here.
    path_lock_wait_begin,
    /// Path mutex acquired, no io_lock/map_lock held yet.
    path_lock_acquired,
    /// Path mutex + io_lock held, before cache entry lookup/creation.
    before_lock_cache,
    /// Path mutex + io_lock held, after cache entry creation and lock_fail
    /// injection, before disk mtime refresh.
    before_lock_refresh,
    /// Disk read about to run; io_lock held, map_lock NOT held.
    before_read_disk,
    /// Disk write about to run; io_lock held, map_lock NOT held.
    before_write_disk,
};

pub const TestHook = struct {
    callback: *const fn (ctx: ?*anyopaque, fs: *FileSystem, event: TestEvent, path: []const u8) void,
    ctx: ?*anyopaque = null,
};

pub fn setTestFault(fs: *FileSystem, fault: ?TestFault) void {
    fs.test_fault = fault;
}

pub fn setTestHook(fs: *FileSystem, hook: ?TestHook) void {
    fs.test_hook = hook;
}

fn notifyTestHook(fs: *FileSystem, event: TestEvent, path: []const u8) void {
    if (fs.test_hook) |hook| hook.callback(hook.ctx, fs, event, path);
}

pub const LockStats = struct {
    acquired: usize,
    released: usize,
    active: usize,
};

pub const EntryStats = struct {
    created: usize,
    destroyed: usize,
};

pub fn debugLockStats(fs: *FileSystem) LockStats {
    return .{
        .acquired = fs.acquired_locks.load(.acquire),
        .released = fs.released_locks.load(.acquire),
        .active = fs.active_locks.load(.acquire),
    };
}

pub fn debugEntryStats(fs: *FileSystem) EntryStats {
    return .{
        .created = fs.entries_created.load(.acquire),
        .destroyed = fs.entries_destroyed.load(.acquire),
    };
}

pub fn debugDiskReadCount(fs: *FileSystem) usize {
    return fs.disk_reads.load(.acquire);
}

pub fn debugCacheCount(fs: *FileSystem) !usize {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    return fs.map.count();
}

pub fn debugCacheContains(fs: *FileSystem, path: []const u8) !bool {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    return fs.map.contains(path);
}

pub fn debugCacheRefs(fs: *FileSystem, path: []const u8) !?usize {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    const entry = fs.map.get(path) orelse return null;
    return entry.refs.load(.acquire);
}

pub fn debugIsFileLockHeld(fs: *FileSystem, path: []const u8) !bool {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    const path_lock = fs.path_locks.get(path) orelse return false;
    return path_lock.active_lease_id.load(.acquire) != 0;
}

/// Number of live per-path lock records. Drops to zero whenever no waiter or
/// FileLock holds a reference to that path.
pub fn debugPathLockCount(fs: *FileSystem) !usize {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    return fs.path_locks.count();
}

const FileEntry = struct {
    /// Owned copy of the canonical root-relative cache key.
    path: []const u8,
    /// Owned file content; never mutated in place while any lease references it.
    content: []const u8,
    mtime_ns: i96,
    /// One reference belongs to the cache map; each granted FileLock lease adds
    /// one. The entry is freed exactly when the last reference is dropped, and
    /// only after it has been detached from the map.
    refs: std.atomic.Value(usize) = .init(1),
    detached: std.atomic.Value(bool) = .init(false),
};

/// Per-path advisory lock record shared by concurrent lockFile() callers.
/// Kept separate from FileEntry so waiting for a path lock never requires
/// holding map_lock and cache entry replacement/detach never invalidates a
/// waiter's lock address.
const PathLock = struct {
    path: []const u8,
    mutex: Io.Mutex = .init,
    /// Number of table lookups / waiters / granted leases holding this record.
    /// Guarded by map_lock.
    refs: usize = 1,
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
        std.debug.assert(!file_entry.detached.load(.acquire));
        fs.gpa.free(file_entry.content);
        fs.gpa.free(file_entry.path);
        fs.gpa.destroy(file_entry);
    }

    // All path locks and leases must be released before deinit.
    std.debug.assert(fs.path_locks.count() == 0);
    std.debug.assert(fs.active_leases.count() == 0);

    for (fs.watchers.items) |watcher| {
        fs.gpa.free(watcher.basepath);
        fs.gpa.destroy(watcher);
    }

    fs.watchers.deinit(fs.gpa);
    fs.active_leases.deinit(fs.gpa);
    fs.path_locks.deinit(fs.gpa);
    fs.map.deinit(fs.gpa);
    fs.root_dir.close(fs.io);
}

fn destroyEntry(fs: *FileSystem, entry: *FileEntry) void {
    _ = fs.entries_destroyed.fetchAdd(1, .monotonic);
    fs.gpa.free(entry.content);
    fs.gpa.free(entry.path);
    fs.gpa.destroy(entry);
}

fn releaseEntryRef(fs: *FileSystem, entry: *FileEntry) void {
    const prev = entry.refs.fetchSub(1, .acq_rel);
    std.debug.assert(prev >= 1);
    if (prev == 1) {
        std.debug.assert(entry.detached.load(.acquire));
        fs.destroyEntry(entry);
    }
}

/// Removes an entry from the map and drops the cache reference. If leases are
/// still active, the entry (and its content/path) stays alive until the last
/// lease is released.
fn detachEntryLocked(fs: *FileSystem, entry: *FileEntry) void {
    std.debug.assert(!entry.detached.load(.acquire));
    const removed = fs.map.fetchSwapRemove(entry.path) orelse unreachable;
    std.debug.assert(removed.value == entry);
    entry.detached.store(true, .release);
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
            entry.detached.store(true, .release);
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
    entry.detached.store(true, .release);
    fs.releaseEntryRef(entry);
    fs.map.putAssumeCapacity(key, fresh);
    _ = fs.entries_created.fetchAdd(1, .monotonic);
    return fresh;
}

fn statFileMtimeNs(fs: *FileSystem, path: []const u8) !?i96 {
    const stat = fs.root_dir.statFile(fs.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.mtime.toNanoseconds();
}

fn readEntireFileAlloc(fs: *FileSystem, sub_path: []const u8) !?[]u8 {
    if (fs.test_fault == .open_file_fail) return error.AccessDenied;

    var file = fs.root_dir.openFile(fs.io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    defer file.close(fs.io);
    _ = fs.disk_reads.fetchAdd(1, .monotonic);
    fs.notifyTestHook(.before_read_disk, sub_path);

    var reader = file.reader(fs.io, "");
    return try reader.interface.allocRemaining(fs.gpa, .unlimited);
}

pub fn readFile(fs: *FileSystem, caller_gpa: Allocator, path: []const u8) !?[:0]u8 {
    try validateStatePath(path);
    try fs.io_lock.lock(fs.io);
    defer fs.io_lock.unlock(fs.io);

    // Snapshot the cached entry while map_lock is held, then release it before
    // touching the disk. io_lock keeps the entry attached and its metadata
    // stable for the whole operation.
    var cached_entry: ?*FileEntry = null;
    var cached_mtime_ns: i96 = 0;
    var cached_content: []const u8 = "";
    fs.map_lock.lockUncancelable(fs.io);
    if (fs.map.get(path)) |entry| {
        cached_entry = entry;
        cached_mtime_ns = entry.mtime_ns;
        cached_content = entry.content;
    }
    fs.map_lock.unlock(fs.io);

    if (cached_entry) |entry| {
        const disk_mtime_ns = (try fs.statFileMtimeNs(path)) orelse {
            fs.map_lock.lockUncancelable(fs.io);
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
            fs.map_lock.unlock(fs.io);
            return null;
        };

        if (disk_mtime_ns == cached_mtime_ns) {
            return try caller_gpa.dupeZ(u8, cached_content);
        }

        const new_content = (try fs.readEntireFileAlloc(path)) orelse {
            fs.map_lock.lockUncancelable(fs.io);
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
            fs.map_lock.unlock(fs.io);
            return null;
        };

        const result = caller_gpa.dupeZ(u8, new_content) catch |err| {
            fs.gpa.free(new_content);
            return err;
        };
        errdefer caller_gpa.free(result);

        fs.map_lock.lockUncancelable(fs.io);
        defer fs.map_lock.unlock(fs.io);
        _ = fs.storeContentLocked(entry, new_content, disk_mtime_ns) catch |err| {
            // Disk changed but the cache no longer matches; invalidate rather
            // than leave stale content that could be returned on a later hit.
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
            return err;
        };
        return result;
    }

    const disk_mtime_ns = (try fs.statFileMtimeNs(path)) orelse return null;
    const content = (try fs.readEntireFileAlloc(path)) orelse return null;

    const result = caller_gpa.dupeZ(u8, content) catch |err| {
        fs.gpa.free(content);
        return err;
    };
    errdefer caller_gpa.free(result);

    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);

    // io_lock serializes cache transitions, so the path is still absent.
    std.debug.assert(fs.map.get(path) == null);

    const key = fs.gpa.dupe(u8, path) catch |err| {
        fs.gpa.free(content);
        return err;
    };
    const entry = fs.gpa.create(FileEntry) catch |err| {
        fs.gpa.free(key);
        fs.gpa.free(content);
        return err;
    };
    entry.* = .{
        .path = key,
        .content = content,
        .mtime_ns = disk_mtime_ns,
    };
    fs.map.put(fs.gpa, key, entry) catch |err| {
        fs.gpa.free(content);
        fs.gpa.free(key);
        fs.gpa.destroy(entry);
        return err;
    };
    _ = fs.entries_created.fetchAdd(1, .monotonic);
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

fn makeDirAndWriteFile(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    if (std.mem.findScalarLast(u8, path, '/')) |last_segment_begin| {
        const dir_path = path[0..last_segment_begin];
        try fs.root_dir.createDirPath(fs.io, dir_path);
    }

    // io_lock is held, map_lock is not: the hook may observe lock state or run
    // a direct disk fault, but must not call back into FileSystem operations.
    fs.notifyTestHook(.before_write_disk, path);

    const file = try fs.root_dir.createFile(fs.io, path, .{});
    defer file.close(fs.io);

    if (fs.test_fault == .write_file_fail) {
        const partial_len = @min(content.len, 1);
        if (partial_len > 0) file.writeStreamingAll(fs.io, content[0..partial_len]) catch {};
        return error.AccessDenied;
    }

    try file.writeStreamingAll(fs.io, content);
}

/// Writes the file to disk first. All cache structures are allocated before the
/// disk is touched. On write failure the on-disk file may be truncated or
/// partially written, so any cached entry for this path is detached without
/// allocating memory; a later read therefore cannot hit stale content even if
/// the file mtime is unchanged. Cache state is published only after a
/// successful disk write.
pub fn writeFile(fs: *FileSystem, path: []const u8, content: []const u8) !void {
    try validateStatePath(path);
    try fs.io_lock.lock(fs.io);
    defer fs.io_lock.unlock(fs.io);

    const Prealloc = struct {
        existing: ?*FileEntry,
        had_lease: bool,
        new_content: []const u8,
        pending_entry: ?*FileEntry,
        fresh_entry: ?*FileEntry,
    };

    var prep = blk: {
        fs.map_lock.lockUncancelable(fs.io);
        defer fs.map_lock.unlock(fs.io);

        const existing = fs.map.get(path);
        const had_lease = if (existing) |entry| entry.refs.load(.acquire) > 1 else false;

        const new_content = try fs.gpa.dupe(u8, content);
        errdefer fs.gpa.free(new_content);

        var pending_entry: ?*FileEntry = null;
        errdefer if (pending_entry) |entry| {
            fs.gpa.free(entry.path);
            fs.gpa.destroy(entry);
        };

        var fresh_entry: ?*FileEntry = null;
        errdefer if (fresh_entry) |entry| {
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
        } else if (had_lease) {
            const key = try fs.gpa.dupe(u8, path);
            const entry = fs.gpa.create(FileEntry) catch |err| {
                fs.gpa.free(key);
                return err;
            };
            entry.* = .{
                .path = key,
                .content = new_content,
                .mtime_ns = 0,
            };
            fresh_entry = entry;
        }

        break :blk Prealloc{
            .existing = existing,
            .had_lease = had_lease,
            .new_content = new_content,
            .pending_entry = pending_entry,
            .fresh_entry = fresh_entry,
        };
    };

    var content_owned = true;
    defer if (content_owned) fs.gpa.free(prep.new_content);
    defer if (prep.pending_entry) |entry| {
        fs.gpa.free(entry.path);
        fs.gpa.destroy(entry);
    };
    defer if (prep.fresh_entry) |entry| {
        fs.gpa.free(entry.path);
        fs.gpa.destroy(entry);
    };

    fs.makeDirAndWriteFile(path, content) catch |err| {
        // Invalidate any prior cache entry without allocation: disk may now
        // hold truncated or partial content whose mtime can still compare equal
        // to the cached mtime on coarse clocks.
        fs.map_lock.lockUncancelable(fs.io);
        if (fs.map.get(path)) |entry| {
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
        }
        fs.map_lock.unlock(fs.io);
        return err;
    };

    const mirror_mtime_ns: i96 = (fs.statFileMtimeNs(path) catch null) orelse 0;

    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.test_fault == .cache_update_fail) {
        if (fs.map.get(path)) |entry| {
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
        }
        return error.OutOfMemory;
    }

    if (prep.existing) |entry| {
        if (prep.had_lease) {
            if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
            const fresh = prep.fresh_entry.?;
            prep.fresh_entry = null;
            fresh.mtime_ns = mirror_mtime_ns;
            fs.map.putAssumeCapacity(fresh.path, fresh);
            _ = fs.entries_created.fetchAdd(1, .monotonic);
        } else {
            std.debug.assert(!entry.detached.load(.acquire));
            fs.gpa.free(entry.content);
            entry.content = prep.new_content;
            entry.mtime_ns = mirror_mtime_ns;
        }
    } else {
        const entry = prep.pending_entry.?;
        prep.pending_entry = null;
        entry.content = prep.new_content;
        entry.mtime_ns = mirror_mtime_ns;
        fs.map.putAssumeCapacity(entry.path, entry);
        _ = fs.entries_created.fetchAdd(1, .monotonic);
    }
    content_owned = false;
}

/// Deletes a file and invalidates its cache entry. The cache entry is dropped
/// only after the disk delete succeeds (or the file is already absent). A
/// failed disk delete leaves the cache untouched and returns the IO error.
pub fn deleteFile(fs: *FileSystem, path: []const u8) !void {
    try validateStatePath(path);
    try fs.io_lock.lock(fs.io);
    defer fs.io_lock.unlock(fs.io);

    if (fs.test_fault == .delete_file_fail) return error.AccessDenied;

    fs.root_dir.deleteFile(fs.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
    if (fs.map.get(path)) |entry| {
        if (!entry.detached.load(.acquire)) fs.detachEntryLocked(entry);
    }
}

/// Recursively deletes `path` and invalidates every cache entry equal to or
/// beneath `path` using path-component boundaries. Cache invalidation runs for
/// both success and failure because directory deletion is non-atomic and may
/// have removed part of the tree; the original IO error is returned.
pub fn deleteTree(fs: *FileSystem, path: []const u8) !void {
    try validateStatePath(path);
    try fs.io_lock.lock(fs.io);
    defer fs.io_lock.unlock(fs.io);

    if (fs.test_fault == .delete_tree_fail) {
        fs.map_lock.lockUncancelable(fs.io);
        defer fs.map_lock.unlock(fs.io);
        _ = fs.dropCachePrefixLocked(path);
        return error.AccessDenied;
    }

    const result = fs.root_dir.deleteTree(fs.io, path);
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);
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

fn acquirePathLock(fs: *FileSystem, path: []const u8) !*PathLock {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);

    if (fs.path_locks.get(path)) |existing| {
        existing.refs += 1;
        return existing;
    }

    const key = try fs.gpa.dupe(u8, path);
    errdefer fs.gpa.free(key);
    const path_lock = try fs.gpa.create(PathLock);
    errdefer fs.gpa.destroy(path_lock);
    path_lock.* = .{ .path = key };
    try fs.path_locks.put(fs.gpa, key, path_lock);
    return path_lock;
}

fn releasePathLockRef(fs: *FileSystem, path_lock: *PathLock) void {
    fs.map_lock.lockUncancelable(fs.io);
    defer fs.map_lock.unlock(fs.io);

    std.debug.assert(path_lock.refs > 0);
    path_lock.refs -= 1;
    if (path_lock.refs != 0) return;

    std.debug.assert(path_lock.active_lease_id.load(.acquire) == 0);
    const removed = fs.path_locks.fetchSwapRemove(path_lock.path) orelse unreachable;
    std.debug.assert(removed.value == path_lock);
    // No waiter or lease references this record anymore (all lease ids were
    // removed from active_leases before their ref was released). Free it now;
    // stale FileLock copies resolve through active_leases, never via pointer.
    fs.gpa.free(path_lock.path);
    fs.gpa.destroy(path_lock);
}

pub const FileLock = struct {
    fs: *FileSystem,
    path_lock: *PathLock,
    entry: *FileEntry,
    content: []const u8,
    mutex: *Io.Mutex,
    lease_id: usize,

    /// Releases the file lock and its lease reference. If `replace_with` is
    /// given, the new content is written through the regular writeFile path
    /// after the lock is released (disk first, then cache).
    pub fn unlock(lock: *FileLock, replace_with: ?[]const u8) !void {
        const fs = lock.fs;

        // Resolve the lease through the active registry under map_lock. A
        // repeated call (including on a copied FileLock) finds no registry
        // entry and fails before touching any PathLock/Entry pointer.
        fs.map_lock.lockUncancelable(fs.io);
        const path_lock = fs.active_leases.get(lock.lease_id) orelse {
            fs.map_lock.unlock(fs.io);
            return error.LockAlreadyReleased;
        };
        _ = fs.active_leases.remove(lock.lease_id);
        path_lock.active_lease_id.store(0, .release);
        path_lock.owner_thread.store(0, .release);
        const entry = lock.entry;
        fs.map_lock.unlock(fs.io);

        var path_buf: [max_state_path_bytes]u8 = undefined;
        const path_copy: ?[]const u8 = if (replace_with != null) blk: {
            const len = path_lock.path.len;
            std.debug.assert(len <= path_buf.len);
            @memcpy(path_buf[0..len], path_lock.path);
            break :blk path_buf[0..len];
        } else null;

        // Release the entry lease before making the path available to the next
        // lockFile owner, so it always observes the current refcount.
        fs.releaseEntryRef(entry);
        _ = fs.released_locks.fetchAdd(1, .monotonic);
        _ = fs.active_locks.fetchSub(1, .monotonic);
        path_lock.mutex.unlock(fs.io);
        fs.releasePathLockRef(path_lock);

        if (replace_with) |new_content| {
            return try fs.writeFile(path_copy.?, new_content);
        }
    }
};

/// Acquires the exclusive per-path file lock.
///
/// Lock order:
///   PathLock.mutex (only here) -> io_lock -> map_lock.
/// The path mutex is acquired without holding io_lock or map_lock, so a holder
/// of a FileLock can call readFile/writeFile/deleteFile/deleteTree without any
/// lock-order cycle. Cache entry lookup/creation happens only after the path
/// mutex is held, and map_lock is only taken for short metadata sections.
///
/// Lifecycle rules:
/// - Returns null when the file does not exist (or vanishes during refresh),
///   never holding the mutex, a path lock ref, or a cache lease.
/// - Every error path releases io_lock/path mutex/path ref and removes a cache
///   entry created by this call.
/// - Successful locks hold one PathLock ref and one entry lease reference;
///   unlock releases both exactly once.
/// - Re-entrant lockFile on the same path from the thread already holding the
///   lease returns error.FileLockReentrant instead of dead-locking.
pub fn lockFile(fs: *FileSystem, path: []const u8) !?FileLock {
    try validateStatePath(path);
    const path_lock = try fs.acquirePathLock(path);
    var path_ref_owned = true;
    defer if (path_ref_owned) fs.releasePathLockRef(path_lock);

    const current_thread: usize = @intCast(std.Thread.getCurrentId());
    if (path_lock.active_lease_id.load(.acquire) != 0 and
        path_lock.owner_thread.load(.acquire) == current_thread)
        return error.FileLockReentrant;

    fs.notifyTestHook(.path_lock_wait_begin, path);
    try path_lock.mutex.lock(fs.io);
    var mutex_held = true;
    defer if (mutex_held) path_lock.mutex.unlock(fs.io);
    fs.notifyTestHook(.path_lock_acquired, path);

    try fs.io_lock.lock(fs.io);
    defer fs.io_lock.unlock(fs.io);

    var created_entry: ?*FileEntry = null;
    var completed_ok = false;
    defer {
        if (!completed_ok) {
            if (created_entry) |new_entry| {
                fs.map_lock.lockUncancelable(fs.io);
                if (!new_entry.detached.load(.acquire) and fs.map.get(path) == new_entry) {
                    fs.detachEntryLocked(new_entry);
                }
                fs.map_lock.unlock(fs.io);
            }
        }
    }

    fs.notifyTestHook(.before_lock_cache, path);

    var entry: *FileEntry = undefined;

    fs.map_lock.lockUncancelable(fs.io);
    const cached = fs.map.get(path);
    fs.map_lock.unlock(fs.io);

    if (cached) |existing| {
        entry = existing;
    } else {
        const stat_mtime_ns = (try fs.statFileMtimeNs(path)) orelse return null;
        const content = (try fs.readEntireFileAlloc(path)) orelse return null;
        var content_owned = true;
        errdefer if (content_owned) fs.gpa.free(content);

        const key = try fs.gpa.dupe(u8, path);
        var key_owned = true;
        errdefer if (key_owned) fs.gpa.free(key);

        const new_entry = try fs.gpa.create(FileEntry);
        var new_entry_owned = true;
        errdefer if (new_entry_owned) fs.gpa.destroy(new_entry);
        new_entry.* = .{
            .path = key,
            .content = content,
            .mtime_ns = stat_mtime_ns,
        };

        fs.map_lock.lockUncancelable(fs.io);
        fs.map.put(fs.gpa, key, new_entry) catch |err| {
            fs.map_lock.unlock(fs.io);
            return err;
        };
        fs.map_lock.unlock(fs.io);

        content_owned = false;
        key_owned = false;
        new_entry_owned = false;
        _ = fs.entries_created.fetchAdd(1, .monotonic);
        created_entry = new_entry;
        entry = new_entry;
    }

    // Test fault: fail after cache entry materialization so the cleanup path
    // for a newly created entry is exercised (and pre-existing cache is kept).
    if (fs.test_fault == .lock_fail) return error.AccessDenied;

    fs.notifyTestHook(.before_lock_refresh, path);

    const disk_mtime_ns = fs.statFileMtimeNs(path) catch |err| return err;
    const mtime_ns = disk_mtime_ns orelse {
        fs.map_lock.lockUncancelable(fs.io);
        if (!entry.detached.load(.acquire) and fs.map.get(path) == entry) fs.detachEntryLocked(entry);
        fs.map_lock.unlock(fs.io);
        return null;
    };

    if (mtime_ns != entry.mtime_ns) {
        const new_content = (fs.readEntireFileAlloc(path) catch |err| return err) orelse {
            fs.map_lock.lockUncancelable(fs.io);
            if (!entry.detached.load(.acquire) and fs.map.get(path) == entry) fs.detachEntryLocked(entry);
            fs.map_lock.unlock(fs.io);
            return null;
        };

        fs.map_lock.lockUncancelable(fs.io);
        const stored = fs.storeContentLocked(entry, new_content, mtime_ns) catch |err| {
            if (!entry.detached.load(.acquire) and fs.map.get(path) == entry) fs.detachEntryLocked(entry);
            fs.map_lock.unlock(fs.io);
            return err;
        };
        fs.map_lock.unlock(fs.io);
        if (stored != entry) {
            if (created_entry == entry) created_entry = stored;
            entry = stored;
        }
    }

    fs.map_lock.lockUncancelable(fs.io);
    fs.active_leases.ensureUnusedCapacity(fs.gpa, 1) catch |err| {
        fs.map_lock.unlock(fs.io);
        return err;
    };
    const lease_id = fs.lease_seq.fetchAdd(1, .monotonic) + 1;
    path_lock.owner_thread.store(current_thread, .release);
    path_lock.active_lease_id.store(lease_id, .release);
    fs.active_leases.putAssumeCapacity(lease_id, path_lock);
    _ = entry.refs.fetchAdd(1, .acq_rel);
    _ = fs.acquired_locks.fetchAdd(1, .monotonic);
    _ = fs.active_locks.fetchAdd(1, .monotonic);
    fs.map_lock.unlock(fs.io);

    completed_ok = true;
    mutex_held = false;
    path_ref_owned = false;

    // io_lock is released by the defer above; the returned lock owns the path
    // mutex and the path/entry references.
    return .{
        .fs = fs,
        .path_lock = path_lock,
        .entry = entry,
        .content = entry.content,
        .mutex = &path_lock.mutex,
        .lease_id = lease_id,
    };
}
