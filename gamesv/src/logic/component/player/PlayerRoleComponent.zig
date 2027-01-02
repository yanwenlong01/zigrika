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

fn validateRoleRecordId(role_map: *const std.array_hash_map.Auto(i32, RoleInfo), role_id: i32) !void {
    if (role_id <= 0) return error.InvalidRoleRecordId;
    if (role_map.contains(role_id)) return error.DuplicateRoleRecordId;
}

test "role record IDs must be positive and unique after numeric parsing" {
    var role_map: std.array_hash_map.Auto(i32, RoleInfo) = .empty;
    defer role_map.deinit(std.testing.allocator);

    try validateRoleRecordId(&role_map, 1501);
    try role_map.put(std.testing.allocator, 1501, .{});
    try std.testing.expectError(error.DuplicateRoleRecordId, validateRoleRecordId(&role_map, 1501));
    try std.testing.expectError(error.InvalidRoleRecordId, validateRoleRecordId(&role_map, 0));
    try std.testing.expectError(error.InvalidRoleRecordId, validateRoleRecordId(&role_map, -1));
}

fn classifyRoleDirectory(
    directory_exists: bool,
    role_count: usize,
    other_progress_exists: bool,
) !RoleDirectoryState {
    if (!directory_exists) {
        if (other_progress_exists) return error.MissingRoleDirectoryForExistingPlayer;
        return .seed_new;
    }
    if (role_count == 0) {
        if (other_progress_exists) return error.EmptyExistingRoleDirectory;
        return .seed_new;
    }
    return .load_existing;
}

test "role directory recovery distinguishes empty new players from damaged existing players" {
    try std.testing.expectEqual(RoleDirectoryState.seed_new, try classifyRoleDirectory(false, 0, false));
    try std.testing.expectEqual(RoleDirectoryState.seed_new, try classifyRoleDirectory(true, 0, false));
    try std.testing.expectEqual(RoleDirectoryState.load_existing, try classifyRoleDirectory(true, 1, true));
    try std.testing.expectError(error.EmptyExistingRoleDirectory, classifyRoleDirectory(true, 0, true));
    try std.testing.expectError(error.MissingRoleDirectoryForExistingPlayer, classifyRoleDirectory(false, 0, true));
}

fn isOtherPlayerProgressEntry(
    entry: FileSystem.ReadDir.Entry,
    basic_info_path: []const u8,
    reconnect_token_path: []const u8,
    role_dir_prefix: []const u8,
) bool {
    if (entry.kind == .file and
        (std.mem.eql(u8, entry.path, basic_info_path) or
            std.mem.eql(u8, entry.path, reconnect_token_path))) return false;
    if (entry.kind == .directory and std.mem.eql(u8, entry.basename(), RoleInfo.data_dir)) return false;
    if (entry.kind == .file and std.mem.startsWith(u8, entry.path, role_dir_prefix)) return false;
    return true;
}

test "login metadata does not make a new player look like an existing profile" {
    const basic_info = "player/777/basic_info";
    const reconnect_token = "player/777/reconnect_token";
    const role_prefix = "player/777/role/";

    try std.testing.expect(!isOtherPlayerProgressEntry(.{
        .path = basic_info,
        .kind = .file,
    }, basic_info, reconnect_token, role_prefix));
    try std.testing.expect(!isOtherPlayerProgressEntry(.{
        .path = reconnect_token,
        .kind = .file,
    }, basic_info, reconnect_token, role_prefix));
    try std.testing.expect(!isOtherPlayerProgressEntry(.{
        .path = "player/777/role",
        .kind = .directory,
    }, basic_info, reconnect_token, role_prefix));
    try std.testing.expect(!isOtherPlayerProgressEntry(.{
        .path = "player/777/role/1501",
        .kind = .file,
    }, basic_info, reconnect_token, role_prefix));
    try std.testing.expect(isOtherPlayerProgressEntry(.{
        .path = "player/777/scene",
        .kind = .directory,
    }, basic_info, reconnect_token, role_prefix));
    try std.testing.expect(isOtherPlayerProgressEntry(.{
        .path = "player/777/scene/instance",
        .kind = .file,
    }, basic_info, reconnect_token, role_prefix));
}

fn hasOtherPlayerProgress(fs: *FileSystem, arena: Allocator, player_id: i32) !bool {
    const player_dir = try std.fmt.allocPrint(arena, "player/{d}", .{player_id});
    const basic_info_path = try std.fmt.allocPrint(arena, "{s}/basic_info", .{player_dir});
    const reconnect_token_path = try std.fmt.allocPrint(arena, "{s}/reconnect_token", .{player_dir});
    const role_dir_prefix = try std.fmt.allocPrint(arena, "{s}/{s}/", .{ player_dir, RoleInfo.data_dir });
    const dir = try fs.readDir(player_dir) orelse return false;
    defer dir.deinit();

    for (dir.entries) |entry| {
        // Login metadata is not gameplay progress. In particular,
        // handleLoginRequest writes reconnect_token before EnterGame reaches
        // PlayerRoleComponent.init; counting it here prevents every new player
        // without a role directory from receiving its initial role records.
        if (isOtherPlayerProgressEntry(entry, basic_info_path, reconnect_token_path, role_dir_prefix)) return true;
    }

    return false;
}

fn ensureGenderMainRoleRecords(
    gpa: Allocator,
    fs: *FileSystem,
    arena: Allocator,
    assets: *const Assets,
    role_map: *std.array_hash_map.Auto(i32, RoleInfo),
    gender: i32,
    player_id: i32,
) !void {
    const log = std.log.scoped(.player_role_init);
    var seeded_ids: std.ArrayList(i32) = .empty;
    errdefer {
        for (seeded_ids.items) |role_id| {
            if (role_map.fetchSwapRemove(role_id)) |removed| removed.value.deinit(gpa);
            const path = std.fmt.allocPrint(arena, "player/{}/{s}/{}", .{ player_id, RoleInfo.data_dir, role_id }) catch continue;
            fs.deleteFile(path) catch |rollback_err| {
                std.log.err("failed to roll back seeded main-role file {s}: {t}", .{ path, rollback_err });
            };
        }
    }

    var found_gender_role = false;
    for (assets.tables.main_role_config.items) |main_role| {
        if (main_role.Gender != gender) continue;
        // A main-role table entry without its corresponding role definition
        // cannot be materialized or sent to the client. Ignore that broken
        // cross-table reference and require at least one usable role below.
        if (assets.tables.role_info.getDataById(main_role.Id) == null) {
            log.warn("skipping protagonist config {} without role_info for gender {}", .{ main_role.Id, gender });
            continue;
        }
        found_gender_role = true;
        if (role_map.contains(main_role.Id)) continue;

        const role = try RoleInfo.createNewPlayerDefault(gpa, assets, main_role.Id);
        seeded_ids.append(arena, main_role.Id) catch |err| {
            role.deinit(gpa);
            return err;
        };
        role_map.put(gpa, main_role.Id, role) catch |err| {
            role.deinit(gpa);
            return err;
        };

        const role_path = try std.fmt.allocPrint(arena, "player/{}/{s}/{}", .{ player_id, RoleInfo.data_dir, main_role.Id });
        try comp_util.saveStruct(fs, role, role_path, arena);
    }

    if (!found_gender_role) return error.MainRoleNotFound;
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
            // Role records are flat files named by role ID. Silently skipping
            // nested directories or links can make a damaged existing save
            // look like an empty first-login role directory.
            if (entry.kind != .file) return error.InvalidRoleRecordEntry;
            const role_id = std.fmt.parseInt(i32, entry.basename(), 10) catch return error.InvalidRoleRecordFilename;
            try validateRoleRecordId(&role_map, role_id);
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

    const other_progress_exists = try hasOtherPlayerProgress(fs, arena, player_id);
    const directory_state = try classifyRoleDirectory(role_dir != null, role_map.count(), other_progress_exists);
    switch (directory_state) {
        .seed_new, .load_existing => try ensureGenderMainRoleRecords(
            gpa,
            fs,
            arena,
            assets,
            &role_map,
            gender,
            player_id,
        ),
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
