const std = @import("std");
const FileSystem = @import("common").FileSystem;
const Assets = @import("../../data/Assets.zig");
const file_util = @import("../../fs/file_util.zig");
const incr = @import("../../fs/incr.zig");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

pub fn freeMap(gpa: Allocator, map: anytype) void {
    var iterator = map.iterator();
    while (iterator.next()) |kv| {
        kv.value_ptr.deinit(gpa);
    }

    map.deinit(gpa);
}

pub fn saveStruct(
    fs: *FileSystem,
    data: anytype,
    path: []const u8,
    arena: Allocator,
) !void {
    const serialized = try file_util.serializeZon(arena, data);
    try fs.writeFile(path, serialized);
}

fn validateItemRecordId(map: anytype, unique_id: i32) !void {
    if (unique_id <= 0) return error.InvalidItemRecordId;
    if (map.contains(unique_id)) return error.DuplicateItemRecordId;
}

test "item record IDs must be positive and unique after numeric parsing" {
    var map: std.array_hash_map.Auto(i32, i32) = .empty;
    defer map.deinit(std.testing.allocator);

    try validateItemRecordId(&map, 2101);
    try map.put(std.testing.allocator, 2101, 1);
    try std.testing.expectError(error.DuplicateItemRecordId, validateItemRecordId(&map, 2101));
    try std.testing.expectError(error.InvalidItemRecordId, validateItemRecordId(&map, 0));
    try std.testing.expectError(error.InvalidItemRecordId, validateItemRecordId(&map, -1));
}

pub fn loadItems(
    comptime Item: type,
    gpa: Allocator,
    fs: *FileSystem,
    assets: *const Assets,
    player_id: i32,
    comptime store_type: enum {
        by_data_id,
        by_incr_id,
    },
) !std.array_hash_map.Auto(i32, Item) {
    var map: std.array_hash_map.Auto(i32, Item) = .empty;
    errdefer freeMap(gpa, &map);

    var temp_allocator = ArenaAllocator.init(gpa);
    defer temp_allocator.deinit();
    const arena = temp_allocator.allocator();

    const data_dir_path = try std.fmt.allocPrint(arena, "player/{}/{s}", .{ player_id, Item.data_dir });
    if (try fs.readDir(data_dir_path)) |dir| {
        defer dir.deinit();

        for (dir.entries) |entry| {
            if (entry.kind != .file) return error.InvalidItemRecordEntry;
            const filename = entry.basename();
            // Non-shared item stores use this file for their allocation
            // counter. It is metadata, not an item record.
            if (std.mem.eql(u8, filename, "next")) continue;

            const unique_id = std.fmt.parseInt(i32, filename, 10) catch return error.InvalidItemRecordFilename;
            try validateItemRecordId(&map, unique_id);
            const item = file_util.loadZon(Item, gpa, arena, fs, "player/{}/{s}/{}", .{ player_id, Item.data_dir, unique_id }) catch |err| {
                std.log.err("failed to load {s} with id {}: {t}", .{ @typeName(Item), unique_id, err });
                return err;
            } orelse return error.ItemRecordDisappeared;

            map.put(gpa, unique_id, item) catch |err| {
                item.deinit(gpa);
                return err;
            };
        }
    } else {
        try Item.addDefaults(gpa, assets, &map);

        var iterator = map.iterator();
        var highest_id: i32 = 0;
        while (iterator.next()) |kv| {
            highest_id = @max(kv.key_ptr.*, highest_id);

            try fs.writeFile(
                try std.fmt.allocPrint(arena, "player/{}/{s}/{}", .{ player_id, Item.data_dir, kv.key_ptr.* }),
                try file_util.serializeZon(arena, kv.value_ptr.*),
            );
        }

        if (store_type == .by_incr_id and !@hasDecl(Item, "shared_incr_id")) {
            const counter_path = try std.fmt.allocPrint(arena, "player/{}/{s}/next", .{ player_id, Item.data_dir });

            try incr.ensureAtLeast(i32, fs, counter_path, highest_id + 1);
        }
    }

    return map;
}
