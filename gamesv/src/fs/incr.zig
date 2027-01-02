const std = @import("std");
const common = @import("common");
const FileSystem = common.FileSystem;

fn counterSuccessor(comptime T: type, id: T) !T {
    if (id == std.math.maxInt(T)) return error.CounterExhausted;
    return id + 1;
}

fn parseCounter(comptime T: type, content: []const u8) !T {
    var tokens = std.mem.tokenizeAny(u8, content, " \r\n\t");
    const token = tokens.next() orelse return error.InvalidCounterFile;
    const id = std.fmt.parseInt(T, token, 10) catch return error.InvalidCounterFile;
    if (tokens.next() != null or id <= 0) return error.InvalidCounterFile;
    return id;
}


pub fn next(comptime T: type, fs: *FileSystem, counter_file: []const u8) !T {
    // Create new counter. Write '2' immediately because '1' is going to be occupied right now.
    return try nextStartingAt(T, fs, counter_file, 1);
}

pub fn nextStartingAt(comptime T: type, fs: *FileSystem, counter_file: []const u8, start_id: T) !T {
    // lockFile only protects an existing file while it is being read. FileLock.unlock()
    // releases that lock before writing the replacement, and a missing counter has no
    // per-file lock. Hold this lock across the entire read/allocate/write sequence.
    try fs.counter_lock.lock(fs.io);
    defer fs.counter_lock.unlock(fs.io);

    var fmt_buf: [64]u8 = undefined;

    var lock = try fs.lockFile(counter_file) orelse {
        const first_next_id = try counterSuccessor(T, start_id);
        try fs.writeFile(counter_file, std.fmt.bufPrint(fmt_buf[0..], "{}\n", .{first_next_id}) catch unreachable);
        return start_id;
    };

    var lock_held = true;
    errdefer if (lock_held) lock.unlock(null) catch {};

    const id = try parseCounter(T, lock.content);
    const next_id = try counterSuccessor(T, id);

    // FileLock.unlock() releases the per-file mutex before attempting the write.
    // Mark it released first so a write error cannot trigger a second unlock via errdefer.
    lock_held = false;
    try lock.unlock(std.fmt.bufPrint(fmt_buf[0..], "{}\n", .{next_id}) catch unreachable);
    return id;
}

pub fn ensureAtLeast(comptime T: type, fs: *FileSystem, counter_file: []const u8, next_id: T) !void {
    if (next_id <= 1) return;

    try fs.counter_lock.lock(fs.io);
    defer fs.counter_lock.unlock(fs.io);

    var fmt_buf: [64]u8 = undefined;
    if (try fs.lockFile(counter_file)) |lock_value| {
        var lock = lock_value;
        const current_id = parseCounter(T, lock.content) catch |err| {
            try lock.unlock(null);
            return err;
        };

        if (current_id < next_id) {
            try lock.unlock(std.fmt.bufPrint(fmt_buf[0..], "{}\n", .{next_id}) catch unreachable);
        } else {
            try lock.unlock(null);
        }
        return;
    }

    try fs.writeFile(counter_file, std.fmt.bufPrint(fmt_buf[0..], "{}\n", .{next_id}) catch unreachable);
}


test "counter successor rejects integer exhaustion" {
    try std.testing.expectEqual(@as(i32, 2), try counterSuccessor(i32, 1));
    try std.testing.expectError(error.CounterExhausted, counterSuccessor(i32, std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(u64, 10), try counterSuccessor(u64, 9));
    try std.testing.expectError(error.CounterExhausted, counterSuccessor(u64, std.math.maxInt(u64)));
}


test "counter files reject empty, non-positive, and trailing data" {
    try std.testing.expectEqual(@as(i32, 123), try parseCounter(i32, "123\n"));
    try std.testing.expectEqual(@as(u64, 456), try parseCounter(u64, " 456 \r\n"));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, ""));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, "not-a-number"));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, "0"));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, "-1"));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, "123 trailing"));
    try std.testing.expectError(error.InvalidCounterFile, parseCounter(i32, "123\n456"));
}
