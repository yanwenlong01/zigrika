const PlayerRoleComponent = @This();
const std = @import("std");
const common = @import("common");
const comp_util = @import("../comp_util.zig");
const file_util = @import("../../../fs/file_util.zig");

const Assets = @import("../../../data/Assets.zig");
const RoleInfo = @import("../../../fs/RoleInfo.zig");
const RoleEquipment = @import("../../helpers/role_equipment.zig");
const PlayerWeaponComponent = @import("PlayerWeaponComponent.zig");
const PlayerEchoComponent = @import("PlayerEchoComponent.zig");
const Allocator = std.mem.Allocator;
const FileSystem = common.FileSystem;

const RoleDirectoryState = enum { seed_new, load_existing };

fn classifyRoleDirectory(directory_exists: bool, role_count: usize) !RoleDirectoryState {
    if (!directory_exists) return .seed_new;
    if (role_count == 0) return error.EmptyExistingRoleDirectory;
    return .load_existing;
}

test "role directory recovery never treats an existing empty directory as a new player" {
    try std.testing.expectEqual(RoleDirectoryState.seed_new, try classifyRoleDirectory(false, 0));
    try std.testing.expectEqual(RoleDirectoryState.load_existing, try classifyRoleDirectory(true, 1));
    try std.testing.expectError(error.EmptyExistingRoleDirectory, classifyRoleDirectory(true, 0));
}

player_id: i32,
role_map: std.array_hash_map.Auto(i32, RoleInfo),
equipment_map: std.array_hash_map.Auto(i32, RoleEquipment),

pub fn init(
    gpa: Allocator,
    fs: *FileSystem,
    assets: *const Assets,
    player_id: i32,
    gender: i32,
) !PlayerRoleComponent {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var role_map: std.array_hash_map.Auto(i32, RoleInfo) = .empty;
    errdefer comp_util.freeMap(gpa, &role_map);

    const data_dir_path = try std.fmt.allocPrint(arena, "player/{}/{s}", .{ player_id, RoleInfo.data_dir });
    const role_dir = try fs.readDir(data_dir_path);
    if (role_dir) |dir| {
        defer dir.deinit();

        for (dir.entries) |entry| {
            if (entry.kind != .file) continue;
            const role_id = std.fmt.parseInt(i32, entry.basename(), 10) catch continue;
            const role = (try file_util.loadZon(
                RoleInfo,
                gpa,
                arena,
                fs,
                "player/{}/{s}/{}",
                .{ player_id, RoleInfo.data_dir, role_id },
            )) orelse return error.RoleRecordDisappeared;

            role_map.put(gpa, role_id, role) catch |err| {
                role.deinit(gpa);
                return err;
            };
        }
    }

    const directory_state = try classifyRoleDirectory(role_dir != null, role_map.count());
    if (directory_state == .seed_new) {
        var seeding_started = true;
        errdefer if (seeding_started) {
            var seeded = role_map.iterator();
            while (seeded.next()) |entry| {
                const seeded_path = std.fmt.allocPrint(
                    arena,
                    "player/{}/{s}/{}",
                    .{ player_id, RoleInfo.data_dir, entry.key_ptr.* },
                ) catch continue;
                fs.deleteFile(seeded_path) catch |rollback_err| {
                    std.log.err("failed to roll back new player role file {s}: {t}", .{ seeded_path, rollback_err });
                };
            }
        };

        try RoleInfo.addNewPlayerDefaults(gpa, assets, &role_map, gender);

        var iterator = role_map.iterator();
        while (iterator.next()) |entry| {
            const role_path = try std.fmt.allocPrint(
                arena,
                "player/{}/{s}/{}",
                .{ player_id, RoleInfo.data_dir, entry.key_ptr.* },
            );
            try comp_util.saveStruct(fs, entry.value_ptr.*, role_path, arena);
        }
        seeding_started = false;
    }

    return .{
        .player_id = player_id,
        .role_map = role_map,
        .equipment_map = .empty,
    };
}

pub fn deinit(comp: *PlayerRoleComponent, gpa: Allocator) void {
    for (comp.equipment_map.values()) |*equipment| equipment.deinit(gpa);
    comp.equipment_map.deinit(gpa);
    comp_util.freeMap(gpa, &comp.role_map);
}

pub fn rebuildEquipment(
    comp: *PlayerRoleComponent,
    gpa: Allocator,
    assets: *const Assets,
    role_id: i32,
    weapon_comp: *PlayerWeaponComponent,
    echo_comp: *PlayerEchoComponent,
) !*RoleEquipment {
    const role_info = comp.role_map.getPtr(role_id) orelse return error.RoleNotFound;
    var equipment = try RoleEquipment.build(gpa, assets, role_id, role_info, weapon_comp, echo_comp);
    errdefer equipment.deinit(gpa);

    const gop = try comp.equipment_map.getOrPut(gpa, role_id);
    if (gop.found_existing) gop.value_ptr.deinit(gpa);
    gop.value_ptr.* = equipment;
    return gop.value_ptr;
}
