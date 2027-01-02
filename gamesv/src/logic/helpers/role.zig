const std = @import("std");
const builtin = @import("builtin");
const pb = @import("proto").pb;
const Scene = @import("../../logic/Scene.zig");
const Assets = @import("../../data/Assets.zig");
const FileSystem = @import("common").FileSystem;
const Connection = @import("../../network/Connection.zig");
const mem = @import("../../mem.zig");
const comp_util = @import("../../logic/component/comp_util.zig");
const RoleInfo = @import("../../fs/RoleInfo.zig");
const FormationInfo = @import("../../fs/FormationInfo.zig");
const EchoInfo = @import("../../fs/EchoInfo.zig");
const file_util = @import("../../fs/file_util.zig");
const WeaponItem = @import("../../fs/WeaponItem.zig");
const special_item_incr = @import("../../fs/special_item_incr.zig");
const PlayerBasicComponent = @import("../../logic/component/player/PlayerBasicComponent.zig");
const PlayerRoleComponent = @import("../../logic/component/player/PlayerRoleComponent.zig");
const PlayerWeaponComponent = @import("../../logic/component/player/PlayerWeaponComponent.zig");
const PlayerEchoComponent = @import("../../logic/component/player/PlayerEchoComponent.zig");
const RoleEntityTemplates = @import("../../logic/templates/RoleEntityTemplates.zig");
const BuffTimerScheduler = @import("../schedulers/BuffTimerScheduler.zig");
const entity_proto = @import("entity_proto.zig");

pub const MainRoleTransferResult = struct {
    formation_changed: bool = false,
    basic_changed: bool = false,
};

pub const MainRoleResetContext = struct {
    conn: *Connection,
    buff_timers: *BuffTimerScheduler,
    now_ms: i64,
    io: std.Io,
};

fn hasRoleConfig(role_configs: anytype, role_id: i32) bool {
    for (role_configs) |role_config| {
        if (role_config.Id == role_id) return true;
    }
    return false;
}

fn containsUsableMainRole(configs: anytype, role_configs: anytype, gender: i32) bool {
    for (configs) |config| {
        if (config.Gender == gender and hasRoleConfig(role_configs, config.Id)) return true;
    }
    return false;
}

test "protagonist gender is valid only when a matching role record configuration exists" {
    const MainRoleConfig = struct {
        Id: i32,
        Gender: i32,
    };
    const RoleConfig = struct { Id: i32 };
    // Deliberately use fixture values rather than assuming the game's gender
    // enum mapping; production values come only from loaded game data.
    const main_roles = [_]MainRoleConfig{
        .{ .Id = 100, .Gender = 17 },
        .{ .Id = 200, .Gender = 23 },
        .{ .Id = 300, .Gender = 23 },
    };
    const role_configs = [_]RoleConfig{
        .{ .Id = 100 },
        .{ .Id = 200 },
    };

    try std.testing.expect(containsUsableMainRole(&main_roles, &role_configs, 17));
    try std.testing.expect(containsUsableMainRole(&main_roles, &role_configs, 23));
    try std.testing.expect(!containsUsableMainRole(&main_roles, &role_configs, 2));
    try std.testing.expect(!containsUsableMainRole(&main_roles, &role_configs, -1));

    const missing_role_config = [_]MainRoleConfig{.{ .Id = 999, .Gender = 31 }};
    try std.testing.expect(!containsUsableMainRole(&missing_role_config, &role_configs, 31));
    try std.testing.expect(hasRoleConfig(&role_configs, 100));
    try std.testing.expect(!hasRoleConfig(&role_configs, 999));
}

pub fn hasMainRoleForGender(assets: *const Assets, gender: i32) bool {
    return containsUsableMainRole(
        assets.tables.main_role_config.items,
        assets.tables.role_info.items,
        gender,
    );
}

pub fn mainRoleIdForElement(assets: *const Assets, gender: i32, element_id: i32) ?i32 {
    for (assets.tables.main_role_config.items) |config| {
        if (config.Gender != gender) continue;

        const role_config = assets.tables.role_info.getDataById(config.Id) orelse continue;
        if (role_config.ElementId == element_id) return config.Id;
    }

    return null;
}

pub fn mainRoleUnlockList(assets: *const Assets, gender: i32, arena: std.mem.Allocator) !std.ArrayList(i32) {
    var list: std.ArrayList(i32) = .empty;
    for (assets.tables.main_role_config.items) |config| {
        if (config.Gender != gender) continue;
        // Keep the client-facing protagonist list consistent with the
        // materialization and login checks: entries without a RoleInfo row
        // cannot be created, equipped, or switched to.
        if (assets.tables.role_info.getDataById(config.Id) == null) continue;
        try list.append(arena, config.Id);
    }

    return list;
}

pub fn isMainRole(assets: *const Assets, role_id: i32) bool {
    return assets.tables.main_role_config.getDataById(role_id) != null and
        assets.tables.role_info.getDataById(role_id) != null;
}

/// Lazily materializes a protagonist form when a player changes gender.
/// This preserves the new-player rule (only the chosen gender is seeded initially)
/// while keeping the existing in-game gender-change flow functional.
pub fn ensureMainRoleRecord(
    alloc: mem.Alloc,
    fs: *FileSystem,
    assets: *const Assets,
    role_comp: *PlayerRoleComponent,
    role_id: i32,
) !void {
    if (role_comp.role_map.contains(role_id)) return;
    if (!isMainRole(assets, role_id)) return error.RoleNotFound;

    const role = try RoleInfo.createNewPlayerDefault(alloc.gpa, assets, role_id);
    role_comp.role_map.put(alloc.gpa, role_id, role) catch |err| {
        role.deinit(alloc.gpa);
        return err;
    };

    errdefer {
        if (role_comp.role_map.fetchSwapRemove(role_id)) |removed| {
            removed.value.deinit(alloc.gpa);
        }
        if (std.fmt.allocPrint(
            alloc.arena,
            "player/{}/{s}/{}",
            .{ role_comp.player_id, RoleInfo.data_dir, role_id },
        ) catch null) |path| {
            fs.deleteFile(path) catch |rollback_err| {
                std.log.err("failed to roll back lazily-created main role file {s}: {t}", .{ path, rollback_err });
            };
        }
    }

    try saveRoleInfo(fs, alloc.arena, role_comp, role_id);
}

fn findOwnedMainRoleId(configs: anytype, role_map: anytype, gender: i32) ?i32 {
    for (configs) |config| {
        if (config.Gender == gender and role_map.contains(config.Id)) return config.Id;
    }
    return null;
}

test "main-role selection never falls back to an owned role of another gender" {
    const Config = struct {
        Id: i32,
        Gender: i32,
    };
    const configs = [_]Config{
        .{ .Id = 1501, .Gender = 17 },
        .{ .Id = 1502, .Gender = 23 },
    };
    var role_map: std.array_hash_map.Auto(i32, bool) = .empty;
    defer role_map.deinit(std.testing.allocator);
    try role_map.put(std.testing.allocator, 1502, true);

    try std.testing.expectEqual(@as(?i32, 1502), findOwnedMainRoleId(&configs, &role_map, 23));
    try std.testing.expectEqual(@as(?i32, null), findOwnedMainRoleId(&configs, &role_map, 17));
    try std.testing.expectEqual(@as(?i32, null), findOwnedMainRoleId(&configs, &role_map, 99));
}

fn currentMainRoleId(assets: *const Assets, role_comp: *PlayerRoleComponent, gender: i32) ?i32 {
    // Never substitute a protagonist from another gender when the selected
    // gender has no persisted role record. Such a fallback can silently put a
    // newly-created account into the wrong protagonist path.
    return findOwnedMainRoleId(
        assets.tables.main_role_config.items,
        &role_comp.role_map,
        gender,
    );
}

pub fn selectedMainRoleId(
    assets: *const Assets,
    role_comp: *PlayerRoleComponent,
    gender: i32,
    selected_role_id: i32,
) ?i32 {
    if (selected_role_id != 0 and
        isMainRoleForGender(assets, gender, selected_role_id) and
        role_comp.role_map.contains(selected_role_id))
    {
        return selected_role_id;
    }

    return currentMainRoleId(assets, role_comp, gender);
}

pub fn isMainRoleForGender(assets: *const Assets, gender: i32, role_id: i32) bool {
    const config = assets.tables.main_role_config.getDataById(role_id) orelse return false;
    if (config.Gender != gender) return false;
    return assets.tables.role_info.getDataById(role_id) != null;
}

pub fn currentFormationMainRoleId(assets: *const Assets, scene: *const Scene, gender: i32) ?i32 {
    if (scene.formation_info.formations.len == 0) return null;

    const formation_index: usize = @intCast(scene.formation_info.cur_formation);
    if (formation_index >= scene.formation_info.formations.len) return null;

    const formation = scene.formation_info.formations[formation_index];
    if (isMainRoleForGender(assets, gender, formation.cur_role)) return formation.cur_role;

    for (formation.roles) |maybe_role| {
        const role = maybe_role orelse continue;
        if (isMainRoleForGender(assets, gender, role.role_id)) return role.role_id;
    }

    return null;
}

fn replaceFormationRole(scene: *Scene, source_role_id: i32, target_role_id: i32) bool {
    if (source_role_id == target_role_id) return false;

    var changed = false;
    for (&scene.formation_info.formations) |*formation| {
        if (formation.cur_role == source_role_id) {
            formation.cur_role = target_role_id;
            changed = true;
        }

        for (&formation.roles) |*maybe_role| {
            const role = &(maybe_role.* orelse continue);
            if (role.role_id != source_role_id) continue;

            role.role_id = target_role_id;
            changed = true;
        }
    }

    return changed;
}

pub fn saveBasicInfo(fs: *FileSystem, arena: std.mem.Allocator, basic_comp: *const PlayerBasicComponent) !void {
    const path = try std.fmt.allocPrint(arena, "player/{}/basic_info", .{basic_comp.player_id});
    try comp_util.saveStruct(fs, basic_comp.info, path, arena);
}

fn saveRoleInfo(fs: *FileSystem, arena: std.mem.Allocator, role_comp: *const PlayerRoleComponent, role_id: i32) !void {
    const role_info = role_comp.role_map.getPtr(role_id) orelse return;
    const path = try std.fmt.allocPrint(arena, "player/{}/role/{}", .{ role_comp.player_id, role_id });
    try comp_util.saveStruct(fs, role_info, path, arena);
}

pub fn setSelectedMainRole(basic_comp: *PlayerBasicComponent, role_id: i32) bool {
    if (basic_comp.info.selected_main_role_id == role_id) return false;
    basic_comp.info.selected_main_role_id = role_id;
    return true;
}

fn replaceBasicShowRole(basic_comp: *PlayerBasicComponent, source_role_id: i32, target_role_id: i32) bool {
    if (source_role_id == target_role_id) return false;

    var changed = false;
    for (basic_comp.info.role_show_list) |*role_id| {
        if (role_id.* != source_role_id) continue;

        role_id.* = target_role_id;
        changed = true;
    }

    return changed;
}

test "role transfer updates shown roles even when selected role also changes" {
    var shown_roles = [_]i32{ 100, 100, 200 };
    var basic_comp: PlayerBasicComponent = .{
        .player_id = 1,
        .info = .{ .attributes = .{}, .role_show_list = &shown_roles },
    };

    const selected_changed = setSelectedMainRole(&basic_comp, 200);
    const shown_changed = replaceBasicShowRole(&basic_comp, 100, 200);

    try std.testing.expect(selected_changed);
    try std.testing.expect(shown_changed);
    try std.testing.expectEqualSlices(i32, &.{ 200, 200, 200 }, basic_comp.info.role_show_list);
}

fn clearWeaponOwnersExcept(weapon_comp: *PlayerWeaponComponent, role_id: i32, keep_incr_id: i32) bool {
    var changed = false;
    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |kv| {
        if (kv.key_ptr.* == keep_incr_id) continue;
        if (kv.value_ptr.role_id == null or kv.value_ptr.role_id.? != role_id) continue;
        kv.value_ptr.role_id = null;
        changed = true;
    }

    return changed;
}

fn firstOwnedWeaponId(weapon_comp: *PlayerWeaponComponent, role_id: i32) ?i32 {
    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |kv| {
        if (kv.value_ptr.role_id == null or kv.value_ptr.role_id.? != role_id) continue;
        return kv.key_ptr.*;
    }

    return null;
}

// A role's cached weapon pointer is not sufficient proof of ownership. Never
// take a weapon away from another role merely to repair a stale pointer.
fn preferredRoleWeaponId(
    role_info: *const RoleInfo,
    weapon_comp: *PlayerWeaponComponent,
    role_id: i32,
) ?i32 {
    if (role_info.weapon != 0) {
        if (weapon_comp.weapon_map.get(role_info.weapon)) |weapon| {
            if (weapon.role_id == null or weapon.role_id.? == role_id) {
                return role_info.weapon;
            }
        }
    }

    return firstOwnedWeaponId(weapon_comp, role_id);
}

fn replaceEchoRoleId(echo_comp: *PlayerEchoComponent, source_role_id: i32, target_role_id: i32) bool {
    if (source_role_id == target_role_id) return false;

    var changed = false;
    var iterator = echo_comp.echo_map.iterator();
    while (iterator.next()) |kv| {
        if (kv.value_ptr.role_id == null or kv.value_ptr.role_id.? != target_role_id) continue;

        kv.value_ptr.role_id = null;
        changed = true;
    }

    iterator = echo_comp.echo_map.iterator();
    while (iterator.next()) |kv| {
        if (kv.value_ptr.role_id == null or kv.value_ptr.role_id.? != source_role_id) continue;

        kv.value_ptr.role_id = target_role_id;
        changed = true;
    }

    return changed;
}

test "echo ownership rollback restores the original role assignments" {
    var echo_map: std.array_hash_map.Auto(i32, EchoInfo) = .empty;
    try echo_map.put(std.testing.allocator, 11, .{ .id = 501, .role_id = 100 });
    try echo_map.put(std.testing.allocator, 22, .{ .id = 502, .role_id = null });
    var echo_comp: PlayerEchoComponent = .{
        .player_id = 1,
        .echo_map = echo_map,
        .preset_info = .{},
        .calabash_info = .{},
    };
    defer echo_comp.echo_map.deinit(std.testing.allocator);

    const snapshots = [_]EchoRoleMemorySnapshot{
        .{ .incr_id = 11, .role_id = 100 },
        .{ .incr_id = 22, .role_id = null },
    };

    echo_comp.echo_map.getPtr(11).?.role_id = 200;
    echo_comp.echo_map.getPtr(22).?.role_id = 200;
    restoreEchoRoleMemory(&echo_comp, &snapshots);

    try std.testing.expectEqual(@as(?i32, 100), echo_comp.echo_map.get(11).?.role_id);
    try std.testing.expectEqual(@as(?i32, null), echo_comp.echo_map.get(22).?.role_id);
}

fn normalizeTargetRoleInfo(gpa: std.mem.Allocator, assets: *const Assets, role_info: *RoleInfo, target_role_id: i32) !void {
    const target_config = assets.tables.role_info.getDataById(target_role_id) orelse return error.RoleNotFound;

    role_info.role_skin_id = target_config.SkinId;
    role_info.cur_model = 0;
    if (role_info.models.len != 0) {
        gpa.free(role_info.models);
        role_info.models = &.{};
    }
    try role_info.resetProperties(gpa, assets, target_role_id);
}

fn skillLevel(role_info: *const RoleInfo, skill_id: i32) ?i32 {
    for (role_info.skills) |entry| {
        if (entry[0] == skill_id) return entry[1];
    }

    return null;
}

fn skillNodeState(role_info: *const RoleInfo, node_id: i32) ?RoleInfo.SkillNode {
    for (role_info.skill_node_state) |node| {
        if (node.node_id == node_id) return node;
    }

    return null;
}

fn matchingSkillTreeNode(
    assets: *const Assets,
    node_group: i32,
    node_index: i32,
    node_type: i32,
) ?Assets.DataTables.SkillTree {
    for (assets.tables.skill_tree.items) |node| {
        if (node.NodeGroup == node_group and
            node.NodeIndex == node_index and
            node.NodeType == node_type)
        {
            return node;
        }
    }

    return null;
}

fn maxResonantChainIndex(assets: *const Assets, group_id: i32) i32 {
    var max_index: i32 = 0;
    for (assets.tables.resonant_chain.items) |chain| {
        if (chain.GroupId == group_id and chain.GroupIndex > max_index) max_index = chain.GroupIndex;
    }

    return max_index;
}

fn copyMainRoleProgression(
    gpa: std.mem.Allocator,
    assets: *const Assets,
    source_role_id: i32,
    source_role: *const RoleInfo,
    target_role_id: i32,
    target_role: *RoleInfo,
) !void {
    const source_config = assets.tables.role_info.getDataById(source_role_id) orelse return error.RoleNotFound;
    const target_config = assets.tables.role_info.getDataById(target_role_id) orelse return error.RoleNotFound;

    var skills: std.ArrayList(@typeInfo(@TypeOf(target_role.skills)).pointer.child) = .empty;
    errdefer skills.deinit(gpa);
    var nodes: std.ArrayList(RoleInfo.SkillNode) = .empty;
    errdefer nodes.deinit(gpa);

    for (assets.tables.skill_tree.items) |target_node| {
        if (target_node.NodeGroup != target_config.SkillTreeGroupId) continue;

        const source_node = matchingSkillTreeNode(
            assets,
            source_config.SkillTreeGroupId,
            target_node.NodeIndex,
            target_node.NodeType,
        );
        const default_active = target_node.Condition.len == 0 and target_node.UnLockCondition == 0;
        const source_state = if (source_node) |node| skillNodeState(source_role, node.Id) else null;
        const active = if (source_state) |state| state.active else default_active;
        const source_level = if (source_node) |node|
            if (node.SkillId != 0) skillLevel(source_role, node.SkillId) else null
        else
            null;
        const default_level: i32 = if (active and target_node.SkillId != 0) 1 else 0;
        const level = source_level orelse default_level;

        try nodes.append(gpa, .{
            .node_id = target_node.Id,
            .active = active,
            .skill_id = target_node.SkillId,
        });
        if (active and target_node.SkillId != 0) {
            try skills.append(gpa, .{ target_node.SkillId, level });
        }
    }

    const new_skills = try skills.toOwnedSlice(gpa);
    errdefer gpa.free(new_skills);
    const new_nodes = try nodes.toOwnedSlice(gpa);
    errdefer gpa.free(new_nodes);

    if (target_role.skills.len != 0) gpa.free(target_role.skills);
    if (target_role.skill_node_state.len != 0) gpa.free(target_role.skill_node_state);

    target_role.level = source_role.level;
    target_role.exp = source_role.exp;
    target_role.breakthrough = source_role.breakthrough;
    target_role.star = source_role.star;
    target_role.favor = source_role.favor;
    target_role.calabash_skin_id = source_role.calabash_skin_id;
    target_role.resonant_chain_group_index = @min(
        source_role.resonant_chain_group_index,
        maxResonantChainIndex(assets, target_config.ResonantChainGroupId),
    );
    target_role.skills = new_skills;
    target_role.skill_node_state = new_nodes;
}

fn removeEquipmentCache(role_comp: *PlayerRoleComponent, gpa: std.mem.Allocator, role_id: i32) void {
    if (role_comp.equipment_map.fetchSwapRemove(role_id)) |removed| {
        var equipment = removed.value;
        equipment.deinit(gpa);
    }
}

fn createDefaultWeapon(
    fs: *FileSystem,
    alloc: mem.Alloc,
    assets: *const Assets,
    role_comp: *const PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    role_id: i32,
) !i32 {
    const role_config = assets.tables.role_info.getDataById(role_id) orelse return error.RoleNotFound;
    const weapon: WeaponItem = .{
        .id = role_config.InitWeaponItemId,
        .func_value = WeaponItem.defaultFuncValue(assets, role_config.InitWeaponItemId),
        .role_id = role_id,
    };

    const incr_id = try special_item_incr.next(alloc.gpa, fs, role_comp.player_id);
    try weapon_comp.weapon_map.put(alloc.gpa, incr_id, weapon);
    return incr_id;
}

const RoleWeaponFileSnapshot = struct {
    path: []const u8,
    content: ?[]const u8,
};

const WeaponMemorySnapshot = struct {
    incr_id: i32,
    item: WeaponItem,
};

fn snapshotRoleWeaponFile(arena: std.mem.Allocator, fs: *FileSystem, path: []const u8) !RoleWeaponFileSnapshot {
    return .{
        .path = path,
        .content = try fs.readFile(arena, path),
    };
}

fn snapshotRoleWeaponDirectory(
    arena: std.mem.Allocator,
    fs: *FileSystem,
    directory: []const u8,
    snapshots: *std.ArrayList(RoleWeaponFileSnapshot),
) !void {
    const dir = try fs.readDir(directory) orelse return;
    defer dir.deinit();

    for (dir.entries) |entry| {
        if (entry.kind != .file) continue;
        try snapshots.append(arena, try snapshotRoleWeaponFile(arena, fs, entry.path));
    }
}

fn hasRoleWeaponFileSnapshot(snapshots: []const RoleWeaponFileSnapshot, path: []const u8) bool {
    for (snapshots) |snapshot| {
        if (std.mem.eql(u8, snapshot.path, path)) return true;
    }
    return false;
}

// Fault-injection tests deliberately exercise failed recovery and notification
// paths. Zig's test runner treats every error-level log as a test failure even
// when the test asserts that failure; retain diagnostics as warnings in test
// binaries while preserving error severity in production builds.
fn restoreRoleWeaponSnapshots(
    context: anytype,
    snapshots: []const RoleWeaponFileSnapshot,
    restore_fn: anytype,
) bool {
    const log = std.log.scoped(.role_weapon_rollback);
    var restore_failed = false;
    for (snapshots) |snapshot| {
        restore_fn(context, snapshot) catch |err| {
            restore_failed = true;
            if (builtin.is_test) {
                log.warn("failed to restore role/weapon transaction file {s}: {t}", .{ snapshot.path, err });
            } else {
                log.err("failed to restore role/weapon transaction file {s}: {t}", .{ snapshot.path, err });
            }
        };
    }
    return !restore_failed;
}

fn deleteRoleWeaponFileIfPresent(fs: *FileSystem, path: []const u8) !void {
    fs.deleteFile(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn restoreRoleWeaponSnapshotToFileSystem(fs: *FileSystem, snapshot: RoleWeaponFileSnapshot) !void {
    if (snapshot.content) |content| {
        try fs.writeFile(snapshot.path, content);
    } else {
        try deleteRoleWeaponFileIfPresent(fs, snapshot.path);
    }
}

fn rollbackRoleWeaponFiles(
    fs: *FileSystem,
    directories: []const []const u8,
    snapshots: []const RoleWeaponFileSnapshot,
) bool {
    const log = std.log.scoped(.role_weapon_rollback);
    var rollback_failed = false;
    for (directories) |directory| {
        const maybe_dir = fs.readDir(directory) catch |err| blk: {
            rollback_failed = true;
            if (builtin.is_test) {
                log.warn("failed to enumerate directory {s} during rollback: {t}", .{ directory, err });
            } else {
                log.err("failed to enumerate directory {s} during rollback: {t}", .{ directory, err });
            }
            break :blk null;
        };
        if (maybe_dir) |dir| {
            defer dir.deinit();
            for (dir.entries) |entry| {
                if (entry.kind != .file or hasRoleWeaponFileSnapshot(snapshots, entry.path)) continue;
                deleteRoleWeaponFileIfPresent(fs, entry.path) catch |err| {
                    rollback_failed = true;
                    if (builtin.is_test) {
                        log.warn("failed to remove newly-created file {s}: {t}", .{ entry.path, err });
                    } else {
                        log.err("failed to remove newly-created file {s}: {t}", .{ entry.path, err });
                    }
                };
            }
        }
    }

    // Even if directory enumeration failed, still attempt every captured
    // file restoration and report whether the complete rollback succeeded.
    if (!restoreRoleWeaponSnapshots(fs, snapshots, restoreRoleWeaponSnapshotToFileSystem)) {
        rollback_failed = true;
    }
    if (rollback_failed) {
        if (builtin.is_test) {
            log.warn("role/weapon transaction rollback left one or more files unrestored", .{});
        } else {
            log.err("role/weapon transaction rollback left one or more files unrestored", .{});
        }
    }
    return !rollback_failed;
}

const RoleWeaponRestoreTestContext = struct {
    allocator: std.mem.Allocator,
    fail_path: ?[]const u8 = null,
    attempted_paths: std.ArrayList([]const u8) = .empty,

    fn deinit(context: *RoleWeaponRestoreTestContext) void {
        context.attempted_paths.deinit(context.allocator);
    }
};

fn testRestoreRoleWeaponSnapshot(
    context: *RoleWeaponRestoreTestContext,
    snapshot: RoleWeaponFileSnapshot,
) !void {
    try context.attempted_paths.append(context.allocator, snapshot.path);
    if (context.fail_path) |path| {
        if (std.mem.eql(u8, path, snapshot.path)) return error.InjectedFileRestoreFailure;
    }
}

test "role weapon rollback attempts every file after an earlier restore failure" {
    const allocator = std.testing.allocator;
    var context: RoleWeaponRestoreTestContext = .{
        .allocator = allocator,
        .fail_path = "player/1/weapon/2",
    };
    defer context.deinit();

    const snapshots = [_]RoleWeaponFileSnapshot{
        .{ .path = "player/1/role/100", .content = "role-before" },
        .{ .path = "player/1/weapon/2", .content = "weapon-before" },
        .{ .path = "player/1/echo/3", .content = null },
        .{ .path = "player/1/basic_info", .content = "basic-before" },
    };

    const restored = restoreRoleWeaponSnapshots(
        &context,
        &snapshots,
        testRestoreRoleWeaponSnapshot,
    );

    try std.testing.expect(!restored);
    try std.testing.expectEqual(@as(usize, snapshots.len), context.attempted_paths.items.len);
    for (snapshots, 0..) |snapshot, index| {
        try std.testing.expectEqualStrings(snapshot.path, context.attempted_paths.items[index]);
    }
}

test "role weapon rollback reports success only when every snapshot is restored" {
    const allocator = std.testing.allocator;
    var context: RoleWeaponRestoreTestContext = .{ .allocator = allocator };
    defer context.deinit();

    const snapshots = [_]RoleWeaponFileSnapshot{
        .{ .path = "player/1/role/100", .content = "role-before" },
        .{ .path = "player/1/weapon/2", .content = null },
    };

    const restored = restoreRoleWeaponSnapshots(
        &context,
        &snapshots,
        testRestoreRoleWeaponSnapshot,
    );

    try std.testing.expect(restored);
    try std.testing.expectEqual(@as(usize, snapshots.len), context.attempted_paths.items.len);
}

fn containsWeaponMemorySnapshot(snapshots: []const WeaponMemorySnapshot, incr_id: i32) bool {
    for (snapshots) |snapshot| {
        if (snapshot.incr_id == incr_id) return true;
    }
    return false;
}

fn restoreRoleWeaponMemory(
    role_info: *RoleInfo,
    weapon_comp: *PlayerWeaponComponent,
    original_role_weapon: i32,
    snapshots: []const WeaponMemorySnapshot,
    current_keys: []i32,
) void {
    role_info.weapon = original_role_weapon;

    var key_count: usize = 0;
    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |entry| {
        if (key_count >= current_keys.len) break;
        current_keys[key_count] = entry.key_ptr.*;
        key_count += 1;
    }

    for (current_keys[0..key_count]) |incr_id| {
        if (!containsWeaponMemorySnapshot(snapshots, incr_id)) {
            _ = weapon_comp.weapon_map.fetchSwapRemove(incr_id);
        }
    }

    for (snapshots) |snapshot| {
        if (weapon_comp.weapon_map.getPtr(snapshot.incr_id)) |item| {
            item.* = snapshot.item;
        }
    }
}

fn roleWeaponNeedsChange(
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    role_id: i32,
) !bool {
    const role_info = role_comp.role_map.getPtr(role_id) orelse return error.RoleNotFound;
    const keep_weapon_id = preferredRoleWeaponId(role_info, weapon_comp, role_id) orelse return true;

    if (role_info.weapon != keep_weapon_id) return true;
    const keep_weapon = weapon_comp.weapon_map.get(keep_weapon_id) orelse return true;
    if (keep_weapon.role_id == null or keep_weapon.role_id.? != role_id) return true;

    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |entry| {
        if (entry.key_ptr.* == keep_weapon_id) continue;
        if (entry.value_ptr.role_id != null and entry.value_ptr.role_id.? == role_id) return true;
    }
    return false;
}

fn ensureRoleWeaponMemory(
    alloc: mem.Alloc,
    fs: *FileSystem,
    assets: *const Assets,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    role_id: i32,
) !bool {
    var role_changed = false;
    var weapon_changed = false;
    const role_info = role_comp.role_map.getPtr(role_id) orelse return error.RoleNotFound;

    if (preferredRoleWeaponId(role_info, weapon_comp, role_id)) |owned_weapon_id| {
        if (role_info.weapon != owned_weapon_id) {
            role_info.weapon = owned_weapon_id;
            role_changed = true;
        }
        if (weapon_comp.weapon_map.getPtr(owned_weapon_id)) |weapon_info| {
            if (weapon_info.role_id == null) {
                weapon_info.role_id = role_id;
                weapon_changed = true;
            }
        }
        if (clearWeaponOwnersExcept(weapon_comp, role_id, owned_weapon_id)) weapon_changed = true;
    } else {
        role_info.weapon = try createDefaultWeapon(fs, alloc, assets, role_comp, weapon_comp, role_id);
        role_changed = true;
        weapon_changed = true;
    }

    return role_changed or weapon_changed;
}

test "stale role weapon pointer never steals another role's weapon" {
    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = .empty,
        .equipment_map = .empty,
    };
    defer role_comp.role_map.deinit(std.testing.allocator);
    try role_comp.role_map.put(std.testing.allocator, 100, .{ .weapon = 11 });

    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = .empty,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);
    try weapon_comp.weapon_map.put(std.testing.allocator, 11, .{ .id = 201, .role_id = 200 });
    try weapon_comp.weapon_map.put(std.testing.allocator, 12, .{ .id = 202, .role_id = 100 });

    const role_info = role_comp.role_map.getPtr(100).?;
    try std.testing.expectEqual(@as(?i32, 12), preferredRoleWeaponId(role_info, &weapon_comp, 100));
    try std.testing.expectEqual(@as(?i32, 200), weapon_comp.weapon_map.get(11).?.role_id);
    try std.testing.expect(try roleWeaponNeedsChange(&role_comp, &weapon_comp, 100));
}

test "unassigned role weapon pointer can be claimed without stealing" {
    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = .empty,
        .equipment_map = .empty,
    };
    defer role_comp.role_map.deinit(std.testing.allocator);
    try role_comp.role_map.put(std.testing.allocator, 100, .{ .weapon = 11 });

    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = .empty,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);
    try weapon_comp.weapon_map.put(std.testing.allocator, 11, .{ .id = 201, .role_id = null });

    try std.testing.expectEqual(
        @as(?i32, 11),
        preferredRoleWeaponId(role_comp.role_map.getPtr(100).?, &weapon_comp, 100),
    );
}

test "role weapon consistency check avoids writes for a stable relation" {
    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = .empty,
        .equipment_map = .empty,
    };
    defer role_comp.role_map.deinit(std.testing.allocator);
    try role_comp.role_map.put(std.testing.allocator, 100, .{ .weapon = 11 });

    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = .empty,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);
    try weapon_comp.weapon_map.put(std.testing.allocator, 11, .{ .id = 201, .role_id = 100 });

    try std.testing.expect(!try roleWeaponNeedsChange(&role_comp, &weapon_comp, 100));
    try weapon_comp.weapon_map.put(std.testing.allocator, 12, .{ .id = 202, .role_id = 100 });
    try std.testing.expect(try roleWeaponNeedsChange(&role_comp, &weapon_comp, 100));
    try std.testing.expectError(error.RoleNotFound, roleWeaponNeedsChange(&role_comp, &weapon_comp, 999));
}

test "weapon memory snapshot membership is exact" {
    const snapshots = [_]WeaponMemorySnapshot{
        .{ .incr_id = 11, .item = .{ .id = 101 } },
        .{ .incr_id = 22, .item = .{ .id = 202 } },
    };
    try std.testing.expect(containsWeaponMemorySnapshot(&snapshots, 11));
    try std.testing.expect(containsWeaponMemorySnapshot(&snapshots, 22));
    try std.testing.expect(!containsWeaponMemorySnapshot(&snapshots, 33));
}

test "role weapon memory rollback removes new items and restores prior relations" {
    var role_info: RoleInfo = .{ .weapon = 77 };
    var weapon_map: std.array_hash_map.Auto(i32, WeaponItem) = .empty;

    const original_weapon: WeaponItem = .{ .id = 101, .role_id = null };
    try weapon_map.put(std.testing.allocator, 11, original_weapon);
    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = weapon_map,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);

    const snapshots = [_]WeaponMemorySnapshot{
        .{ .incr_id = 11, .item = original_weapon },
    };

    role_info.weapon = 22;
    weapon_comp.weapon_map.getPtr(11).?.role_id = 77;
    try weapon_comp.weapon_map.put(std.testing.allocator, 22, .{ .id = 202, .role_id = 77 });
    var current_keys: [2]i32 = undefined;

    restoreRoleWeaponMemory(
        &role_info,
        &weapon_comp,
        77,
        &snapshots,
        &current_keys,
    );
    try std.testing.expectEqual(@as(i32, 77), role_info.weapon);
    try std.testing.expectEqual(@as(usize, 1), weapon_comp.weapon_map.count());
    try std.testing.expectEqual(original_weapon, weapon_comp.weapon_map.get(11).?);
    try std.testing.expect(weapon_comp.weapon_map.get(22) == null);
}

pub fn ensureRoleWeapon(
    alloc: mem.Alloc,
    fs: *FileSystem,
    assets: *const Assets,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    role_id: i32,
) !bool {
    const role_info = role_comp.role_map.getPtr(role_id) orelse return error.RoleNotFound;
    if (!try roleWeaponNeedsChange(role_comp, weapon_comp, role_id)) return false;
    const original_role_weapon = role_info.weapon;

    // Snapshot every weapon record because saveAll serializes the complete map.
    // The counter is deliberately excluded: failed transactions may leave an ID
    // gap, but must never move the monotonic allocator backwards.
    const weapon_snapshots = try alloc.arena.alloc(WeaponMemorySnapshot, weapon_comp.weapon_map.count());
    var snapshot_count: usize = 0;
    var weapon_iterator = weapon_comp.weapon_map.iterator();
    while (weapon_iterator.next()) |entry| {
        weapon_snapshots[snapshot_count] = .{
            .incr_id = entry.key_ptr.*,
            .item = entry.value_ptr.*,
        };
        snapshot_count += 1;
    }

    const current_keys = try alloc.arena.alloc(i32, weapon_snapshots.len + 1);
    const role_path = try std.fmt.allocPrint(
        alloc.arena,
        "player/{}/{s}/{}",
        .{ role_comp.player_id, RoleInfo.data_dir, role_id },
    );
    const weapon_directory = try std.fmt.allocPrint(
        alloc.arena,
        "player/{}/{s}",
        .{ weapon_comp.player_id, WeaponItem.data_dir },
    );

    var file_snapshots: std.ArrayList(RoleWeaponFileSnapshot) = .empty;
    try file_snapshots.append(
        alloc.arena,
        try snapshotRoleWeaponFile(alloc.arena, fs, role_path),
    );
    try snapshotRoleWeaponDirectory(alloc.arena, fs, weapon_directory, &file_snapshots);

    const changed = try ensureRoleWeaponMemory(
        alloc,
        fs,
        assets,
        role_comp,
        weapon_comp,
        role_id,
    );
    if (!changed) return false;

    // Commit role and weapon files as one recoverable runtime transaction.
    // The filesystem API writes individual files, so this is rollback-on-error,
    // not crash/power-loss atomicity.
    saveRoleInfo(fs, alloc.arena, role_comp, role_id) catch |err| {
        if (!rollbackRoleWeaponFiles(fs, &.{weapon_directory}, file_snapshots.items)) {
            std.log.err("player({d}) weapon initialization rollback was incomplete", .{weapon_comp.player_id});
        }
        restoreRoleWeaponMemory(
            role_info,
            weapon_comp,
            original_role_weapon,
            weapon_snapshots,
            current_keys,
        );
        return err;
    };
    PlayerWeaponComponent.saveAll(alloc.gpa, fs, weapon_comp.player_id, weapon_comp.weapon_map) catch |err| {
        if (!rollbackRoleWeaponFiles(fs, &.{weapon_directory}, file_snapshots.items)) {
            std.log.err("player({d}) weapon initialization rollback was incomplete", .{weapon_comp.player_id});
        }
        restoreRoleWeaponMemory(
            role_info,
            weapon_comp,
            original_role_weapon,
            weapon_snapshots,
            current_keys,
        );
        return err;
    };

    // Cached equipment is invalidated only after the durable role/weapon pair
    // has been committed successfully.
    removeEquipmentCache(role_comp, alloc.gpa, role_id);
    return true;
}
test "role transfer never steals a stale weapon pointer owned by another role" {
    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = .empty,
        .equipment_map = .empty,
    };
    defer role_comp.role_map.deinit(std.testing.allocator);
    try role_comp.role_map.put(std.testing.allocator, 100, .{ .weapon = 11 });
    try role_comp.role_map.put(std.testing.allocator, 200, .{ .weapon = 0 });

    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = .empty,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);
    try weapon_comp.weapon_map.put(std.testing.allocator, 11, .{ .id = 201, .role_id = 300 });
    try weapon_comp.weapon_map.put(std.testing.allocator, 12, .{ .id = 202, .role_id = 100 });

    try std.testing.expect(moveSelectedWeapon(&role_comp, &weapon_comp, 100, 200));
    try std.testing.expectEqual(@as(?i32, 300), weapon_comp.weapon_map.get(11).?.role_id);
    try std.testing.expectEqual(@as(?i32, 200), weapon_comp.weapon_map.get(12).?.role_id);
    try std.testing.expectEqual(@as(i32, 0), role_comp.role_map.get(100).?.weapon);
    try std.testing.expectEqual(@as(i32, 12), role_comp.role_map.get(200).?.weapon);
}

test "role transfer leaves another role's weapon untouched when source has no owned weapon" {
    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = .empty,
        .equipment_map = .empty,
    };
    defer role_comp.role_map.deinit(std.testing.allocator);
    try role_comp.role_map.put(std.testing.allocator, 100, .{ .weapon = 11 });
    try role_comp.role_map.put(std.testing.allocator, 200, .{ .weapon = 0 });

    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = .empty,
    };
    defer weapon_comp.weapon_map.deinit(std.testing.allocator);
    try weapon_comp.weapon_map.put(std.testing.allocator, 11, .{ .id = 201, .role_id = 300 });

    try std.testing.expect(!moveSelectedWeapon(&role_comp, &weapon_comp, 100, 200));
    try std.testing.expectEqual(@as(?i32, 300), weapon_comp.weapon_map.get(11).?.role_id);
    try std.testing.expectEqual(@as(i32, 11), role_comp.role_map.get(100).?.weapon);
    try std.testing.expectEqual(@as(i32, 0), role_comp.role_map.get(200).?.weapon);
}

fn moveSelectedWeapon(
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    source_role_id: i32,
    target_role_id: i32,
) bool {
    var changed = false;
    if (source_role_id == target_role_id) return false;

    const source_role = role_comp.role_map.getPtr(source_role_id) orelse return false;
    const target_role = role_comp.role_map.getPtr(target_role_id) orelse return false;

    // The role's cached pointer may be stale and may point at a weapon
    // currently owned by an unrelated role. Only transfer a weapon that is
    // unassigned or actually owned by the source role.
    const selected_weapon_id = preferredRoleWeaponId(source_role, weapon_comp, source_role_id) orelse return false;

    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |kv| {
        if (kv.key_ptr.* == selected_weapon_id) continue;
        if (kv.value_ptr.role_id == null) continue;
        if (kv.value_ptr.role_id.? == source_role_id or kv.value_ptr.role_id.? == target_role_id) {
            kv.value_ptr.role_id = null;
            changed = true;
        }
    }

    if (weapon_comp.weapon_map.getPtr(selected_weapon_id)) |weapon_info| {
        if (weapon_info.role_id == null or weapon_info.role_id.? != target_role_id) {
            weapon_info.role_id = target_role_id;
            changed = true;
        }
    }

    if (target_role.weapon != selected_weapon_id) {
        target_role.weapon = selected_weapon_id;
        changed = true;
    }
    // Clear the source pointer even when it was stale and pointed at a
    // weapon owned by somebody else; retaining it would preserve a broken
    // cross-role reference after the transfer.
    if (source_role.weapon != 0) {
        source_role.weapon = 0;
        changed = true;
    }

    return changed;
}

const EchoRoleMemorySnapshot = struct {
    incr_id: i32,
    role_id: ?i32,
};

fn restoreEchoRoleMemory(
    echo_comp: *PlayerEchoComponent,
    snapshots: []const EchoRoleMemorySnapshot,
) void {
    for (snapshots) |snapshot| {
        if (echo_comp.echo_map.getPtr(snapshot.incr_id)) |echo| {
            echo.role_id = snapshot.role_id;
        }
    }
}

pub fn transferMainRoleState(
    alloc: mem.Alloc,
    fs: *FileSystem,
    assets: *const Assets,
    scene: ?*Scene,
    basic_comp: *PlayerBasicComponent,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    echo_comp: *PlayerEchoComponent,
    source_role_id: i32,
    target_role_id: i32,
    target_gender: ?i32,
    reset_context: ?MainRoleResetContext,
) !MainRoleTransferResult {
    var result: MainRoleTransferResult = .{};
    if (reset_context != null and scene == null) return error.MissingScene;
    if (!isMainRole(assets, target_role_id)) return error.RoleNotFound;

    const source_role = role_comp.role_map.getPtr(source_role_id) orelse return error.RoleNotFound;
    const target_role = role_comp.role_map.getPtr(target_role_id) orelse return error.RoleNotFound;

    if (source_role_id == target_role_id) {
        const original_selected_role_id = basic_comp.info.selected_main_role_id;
        const original_gender = basic_comp.info.attributes.sex;
        result.basic_changed = setSelectedMainRole(basic_comp, target_role_id);
        if (target_gender) |gender| {
            if (basic_comp.info.attributes.sex != gender) {
                basic_comp.info.attributes.sex = gender;
                result.basic_changed = true;
            }
        }
        if (result.basic_changed) {
            const basic_info_path = try std.fmt.allocPrint(
                alloc.arena,
                "player/{d}/basic_info",
                .{basic_comp.player_id},
            );
            const basic_snapshot = try snapshotRoleWeaponFile(alloc.arena, fs, basic_info_path);
            saveBasicInfo(fs, alloc.arena, basic_comp) catch |err| {
                if (!rollbackRoleWeaponFiles(fs, &.{}, &.{basic_snapshot})) {
                    std.log.err(
                        "player({d}) basic-info rollback was incomplete after save failure",
                        .{basic_comp.player_id},
                    );
                }
                basic_comp.info.selected_main_role_id = original_selected_role_id;
                basic_comp.info.attributes.sex = original_gender;
                return err;
            };
        }
        return result;
    }

    // Clone the target role through its existing ZON representation. This is
    // a deep copy of every dynamic progression/property slice, unlike a
    // shallow struct assignment which would alias memory freed by normalization.
    const target_role_serialized = try file_util.serializeZon(alloc.arena, target_role.*);
    var target_role_snapshot = try file_util.parseZon(
        RoleInfo,
        alloc.gpa,
        target_role_serialized,
        "role transfer rollback snapshot",
    );
    var target_snapshot_owned = true;
    defer if (target_snapshot_owned) target_role_snapshot.deinit(alloc.gpa);

    const weapon_snapshots = try alloc.arena.alloc(WeaponMemorySnapshot, weapon_comp.weapon_map.count());
    var weapon_snapshot_count: usize = 0;
    var weapon_iterator = weapon_comp.weapon_map.iterator();
    while (weapon_iterator.next()) |entry| {
        weapon_snapshots[weapon_snapshot_count] = .{
            .incr_id = entry.key_ptr.*,
            .item = entry.value_ptr.*,
        };
        weapon_snapshot_count += 1;
    }
    const current_weapon_keys = try alloc.arena.alloc(i32, weapon_snapshots.len + 2);

    const echo_snapshots = try alloc.arena.alloc(EchoRoleMemorySnapshot, echo_comp.echo_map.count());
    var echo_snapshot_count: usize = 0;
    var echo_iterator = echo_comp.echo_map.iterator();
    while (echo_iterator.next()) |entry| {
        echo_snapshots[echo_snapshot_count] = .{
            .incr_id = entry.key_ptr.*,
            .role_id = entry.value_ptr.role_id,
        };
        echo_snapshot_count += 1;
    }

    const original_source_weapon = source_role.weapon;
    const original_selected_main_role_id = basic_comp.info.selected_main_role_id;
    const original_gender = basic_comp.info.attributes.sex;
    const original_role_show_list = try alloc.arena.dupe(i32, basic_comp.info.role_show_list);
    const original_formation_info = if (scene) |scene_ptr| scene_ptr.formation_info else null;

    const player_root = try std.fmt.allocPrint(alloc.arena, "player/{d}", .{basic_comp.player_id});
    const source_role_path = try std.fmt.allocPrint(
        alloc.arena,
        "{s}/{s}/{}",
        .{ player_root, RoleInfo.data_dir, source_role_id },
    );
    const target_role_path = try std.fmt.allocPrint(
        alloc.arena,
        "{s}/{s}/{}",
        .{ player_root, RoleInfo.data_dir, target_role_id },
    );
    const weapon_directory = try std.fmt.allocPrint(alloc.arena, "{s}/{s}", .{ player_root, WeaponItem.data_dir });
    const echo_directory = try std.fmt.allocPrint(alloc.arena, "{s}/{s}", .{ player_root, EchoInfo.data_dir });
    const basic_info_path = try std.fmt.allocPrint(alloc.arena, "{s}/basic_info", .{player_root});

    var file_snapshots: std.ArrayList(RoleWeaponFileSnapshot) = .empty;
    try file_snapshots.append(alloc.arena, try snapshotRoleWeaponFile(alloc.arena, fs, source_role_path));
    try file_snapshots.append(alloc.arena, try snapshotRoleWeaponFile(alloc.arena, fs, target_role_path));
    try snapshotRoleWeaponDirectory(alloc.arena, fs, weapon_directory, &file_snapshots);
    try snapshotRoleWeaponDirectory(alloc.arena, fs, echo_directory, &file_snapshots);
    try file_snapshots.append(alloc.arena, try snapshotRoleWeaponFile(alloc.arena, fs, basic_info_path));

    var transfer_committed = false;
    errdefer if (!transfer_committed) {
        if (!rollbackRoleWeaponFiles(
            fs,
            &.{ weapon_directory, echo_directory },
            file_snapshots.items,
        )) {
            std.log.err(
                "player({d}) role/weapon/echo rollback was incomplete; persisted profile may require recovery",
                .{basic_comp.player_id},
            );
        }

        restoreRoleWeaponMemory(
            target_role,
            weapon_comp,
            target_role_snapshot.weapon,
            weapon_snapshots,
            current_weapon_keys,
        );
        source_role.weapon = original_source_weapon;

        target_role.deinit(alloc.gpa);
        target_role.* = target_role_snapshot;
        target_snapshot_owned = false;

        restoreEchoRoleMemory(echo_comp, echo_snapshots);
        basic_comp.info.selected_main_role_id = original_selected_main_role_id;
        basic_comp.info.attributes.sex = original_gender;
        if (basic_comp.info.role_show_list.len == original_role_show_list.len) {
            @memcpy(basic_comp.info.role_show_list, original_role_show_list);
        }
        if (scene) |scene_ptr| {
            if (original_formation_info) |formation_info| {
                scene_ptr.formation_info = formation_info;
            }
        }
    };

    var weapon_changed = false;
    if (try ensureRoleWeaponMemory(alloc, fs, assets, role_comp, weapon_comp, source_role_id)) {
        weapon_changed = true;
    }

    const selected_role_changed = setSelectedMainRole(basic_comp, target_role_id);
    const shown_role_changed = replaceBasicShowRole(basic_comp, source_role_id, target_role_id);
    var gender_changed = false;
    if (target_gender) |gender| {
        if (basic_comp.info.attributes.sex != gender) {
            basic_comp.info.attributes.sex = gender;
            gender_changed = true;
        }
    }
    result.basic_changed = selected_role_changed or shown_role_changed or gender_changed;
    const echo_changed = replaceEchoRoleId(echo_comp, source_role_id, target_role_id);
    if (scene) |scene_ptr| {
        result.formation_changed = replaceFormationRole(scene_ptr, source_role_id, target_role_id);
    }

    try copyMainRoleProgression(
        alloc.gpa,
        assets,
        source_role_id,
        source_role,
        target_role_id,
        target_role,
    );
    try normalizeTargetRoleInfo(alloc.gpa, assets, target_role, target_role_id);

    if (moveSelectedWeapon(role_comp, weapon_comp, source_role_id, target_role_id)) {
        weapon_changed = true;
    }
    if (try ensureRoleWeaponMemory(alloc, fs, assets, role_comp, weapon_comp, target_role_id)) {
        weapon_changed = true;
    }

    // Persist all role/weapon/echo records affected by this transfer as one
    // rollback-capable unit. Individual writes remain non-atomic across crashes.
    try saveRoleInfo(fs, alloc.arena, role_comp, target_role_id);
    if (source_role.weapon != original_source_weapon) {
        try saveRoleInfo(fs, alloc.arena, role_comp, source_role_id);
    }
    if (weapon_changed) {
        try PlayerWeaponComponent.saveAll(alloc.gpa, fs, weapon_comp.player_id, weapon_comp.weapon_map);
    }
    if (echo_changed) {
        try PlayerEchoComponent.saveAll(alloc.gpa, fs, echo_comp.player_id, echo_comp.echo_map);
    }
    if (result.basic_changed) {
        try saveBasicInfo(fs, alloc.arena, basic_comp);
    }
    var post_commit_error: ?anyerror = null;
    if (reset_context) |context| {
        if (result.formation_changed) {
            var scene_committed = false;
            resetRoles(
                scene.?,
                fs,
                assets,
                role_comp,
                weapon_comp,
                echo_comp,
                context.conn,
                alloc,
                &.{target_role_id},
                context.buff_timers,
                context.now_ms,
                context.io,
                &scene_committed,
            ) catch |err| {
                // Before the scene save, the transfer snapshot can restore
                // role/weapon/echo/basic-info and formation state. After that
                // durable commit point, preserve the transfer and surface the
                // cleanup/notification error without reverting committed data.
                if (!scene_committed) {
                    // Buff timers are derived state; discard any partial
                    // registration performed while preparing the failed scene
                    // transition. The next scheduler pass rebuilds them.
                    context.buff_timers.reset(alloc.gpa);
                    return err;
                }
                post_commit_error = err;
            };
        }
    }

    transfer_committed = true;
    target_role_snapshot.deinit(alloc.gpa);
    target_snapshot_owned = false;

    // The equipment cache is derived state. Invalidate only after all durable
    // role/weapon/echo writes have succeeded; consumers rebuild it on demand.
    removeEquipmentCache(role_comp, alloc.gpa, source_role_id);
    removeEquipmentCache(role_comp, alloc.gpa, target_role_id);

    if (post_commit_error) |err| return err;
    return result;
}

fn appendUniqueEntityId(
    ids: *std.ArrayList(i64),
    allocator: std.mem.Allocator,
    entity_id: i64,
) !void {
    if (std.mem.indexOfScalar(i64, ids.items, entity_id) != null) return;
    try ids.append(allocator, entity_id);
}

fn appendEntityRemovalOrder(
    ids: *std.ArrayList(i64),
    allocator: std.mem.Allocator,
    parent_id: i64,
    vision_entity_ids: []const i64,
    custom_entity_ids: []const i64,
) !void {
    // Concomitant entities must be retired before their owning role entity.
    for (vision_entity_ids) |entity_id| {
        try appendUniqueEntityId(ids, allocator, entity_id);
    }
    for (custom_entity_ids) |entity_id| {
        try appendUniqueEntityId(ids, allocator, entity_id);
    }
    try appendUniqueEntityId(ids, allocator, parent_id);
}

test "role entity rollback order includes every concomitant exactly once" {
    var ids: std.ArrayList(i64) = .empty;
    defer ids.deinit(std.testing.allocator);

    try appendEntityRemovalOrder(
        &ids,
        std.testing.allocator,
        100,
        &.{ 201, 202, 201 },
        &.{ 301, 202, 302 },
    );

    try std.testing.expectEqualSlices(i64, &.{ 201, 202, 301, 302, 100 }, ids.items);
}

test "role entity removal order deduplicates shared concomitants across parents" {
    var ids: std.ArrayList(i64) = .empty;
    defer ids.deinit(std.testing.allocator);

    try appendEntityRemovalOrder(&ids, std.testing.allocator, 100, &.{201}, &.{202});
    try appendEntityRemovalOrder(&ids, std.testing.allocator, 101, &.{201}, &.{203});

    try std.testing.expectEqualSlices(i64, &.{ 201, 202, 100, 203, 101 }, ids.items);
}

fn checkedFormationIndex(index: i32, formation_count: usize) !usize {
    const converted = std.math.cast(usize, index) orelse return error.InvalidCurrentFormation;
    if (converted >= formation_count) return error.InvalidCurrentFormation;
    return converted;
}

test "current formation index rejects negative and out-of-range values" {
    try std.testing.expectEqual(@as(usize, 0), try checkedFormationIndex(0, 20));
    try std.testing.expectEqual(@as(usize, 19), try checkedFormationIndex(19, 20));
    try std.testing.expectError(error.InvalidCurrentFormation, checkedFormationIndex(-1, 20));
    try std.testing.expectError(error.InvalidCurrentFormation, checkedFormationIndex(20, 20));
    try std.testing.expectError(error.InvalidCurrentFormation, checkedFormationIndex(0, 0));
}

const RoleResetFormationSnapshot = struct {
    slot_indices: [3]usize = undefined,
    role_ids: [3]i32 = undefined,
    entity_ids: [3]i64 = undefined,
    count: usize = 0,

    fn capture(formation: *const FormationInfo.Formation, role_ids: ?[]const i32) RoleResetFormationSnapshot {
        var snapshot: RoleResetFormationSnapshot = .{};
        for (formation.roles, 0..) |maybe_role, slot_index| {
            const role = maybe_role orelse continue;
            if (role_ids) |ids| {
                const selected = for (ids) |role_id| {
                    if (role_id == role.role_id) break true;
                } else false;
                if (!selected) continue;
            }
            snapshot.slot_indices[snapshot.count] = slot_index;
            snapshot.role_ids[snapshot.count] = role.role_id;
            snapshot.entity_ids[snapshot.count] = role.entity_id;
            snapshot.count += 1;
        }
        return snapshot;
    }

    fn restore(snapshot: RoleResetFormationSnapshot, formation: *FormationInfo.Formation) void {
        for (
            snapshot.slot_indices[0..snapshot.count],
            snapshot.role_ids[0..snapshot.count],
            snapshot.entity_ids[0..snapshot.count],
        ) |slot_index, role_id, entity_id| {
            if (formation.roles[slot_index]) |role_value| {
                if (role_value.role_id != role_id) continue;
                var restored_role = role_value;
                restored_role.entity_id = entity_id;
                formation.roles[slot_index] = restored_role;
            }
        }
    }
};

test "formation snapshot restores only selected slots after replacement preparation fails" {
    var formation: FormationInfo.Formation = .{
        .roles = .{
            .{ .role_id = 101, .entity_id = 9001 },
            .{ .role_id = 202, .entity_id = 9002 },
            .{ .role_id = 303, .entity_id = 9003 },
        },
    };
    const snapshot = RoleResetFormationSnapshot.capture(&formation, &.{202});

    // Simulate a replacement entity being assigned before a later protobuf
    // preparation step fails. Unselected formation slots must stay untouched.
    formation.roles[1].?.entity_id = 9202;
    formation.roles[2].?.entity_id = 9303;
    snapshot.restore(&formation);

    try std.testing.expectEqual(@as(i64, 9001), formation.roles[0].?.entity_id);
    try std.testing.expectEqual(@as(i64, 9002), formation.roles[1].?.entity_id);
    try std.testing.expectEqual(@as(i64, 9303), formation.roles[2].?.entity_id);
}

test "formation rollback does not apply an old entity ID to a different role in the same slot" {
    const original: FormationInfo.Formation = .{
        .roles = .{
            .{ .role_id = 101, .entity_id = 9001 },
            null,
            null,
        },
    };
    const snapshot = RoleResetFormationSnapshot.capture(&original, null);
    var changed = original;
    changed.roles[0] = .{ .role_id = 202, .entity_id = 9202 };

    snapshot.restore(&changed);

    try std.testing.expectEqual(@as(i32, 202), changed.roles[0].?.role_id);
    try std.testing.expectEqual(@as(i64, 9202), changed.roles[0].?.entity_id);
}

test "formation snapshot captures every occupied slot when no role filter is supplied" {
    const formation: FormationInfo.Formation = .{
        .roles = .{
            .{ .role_id = 101, .entity_id = 9001 },
            null,
            .{ .role_id = 303, .entity_id = 9003 },
        },
    };
    const snapshot = RoleResetFormationSnapshot.capture(&formation, null);

    try std.testing.expectEqual(@as(usize, 2), snapshot.count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.slot_indices[0]);
    try std.testing.expectEqual(@as(usize, 2), snapshot.slot_indices[1]);
    try std.testing.expectEqual(@as(i64, 9001), snapshot.entity_ids[0]);
    try std.testing.expectEqual(@as(i64, 9003), snapshot.entity_ids[1]);
}

const RoleEntityRollbackContext = struct {
    scene: *Scene,
    gpa: std.mem.Allocator,
    fs: *FileSystem,
};

fn rollbackRoleSceneEntity(context: *const RoleEntityRollbackContext, entity_id: i64) !void {
    try context.scene.rollbackSpawn(context.gpa, context.fs, entity_id);
}

fn rollbackRoleEntityTree(
    context: anytype,
    parent_id: i64,
    vision_entity_ids: []const i64,
    custom_entity_ids: []const i64,
    rollback_fn: anytype,
) bool {
    var rollback_failed = false;
    // Children must be retired before the parent that owns their references.
    for (vision_entity_ids) |entity_id| {
        rollback_fn(context, entity_id) catch |err| {
            rollback_failed = true;
            if (builtin.is_test) {
                std.log.warn("failed to roll back role vision entity {d}: {t}", .{ entity_id, err });
            } else {
                std.log.err("failed to roll back role vision entity {d}: {t}", .{ entity_id, err });
            }
        };
    }
    for (custom_entity_ids) |entity_id| {
        rollback_fn(context, entity_id) catch |err| {
            rollback_failed = true;
            if (builtin.is_test) {
                std.log.warn("failed to roll back custom concomitant entity {d}: {t}", .{ entity_id, err });
            } else {
                std.log.err("failed to roll back custom concomitant entity {d}: {t}", .{ entity_id, err });
            }
        };
    }
    rollback_fn(context, parent_id) catch |err| {
        rollback_failed = true;
        if (builtin.is_test) {
            std.log.warn("failed to roll back parent role entity {d}: {t}", .{ parent_id, err });
        } else {
            std.log.err("failed to roll back parent role entity {d}: {t}", .{ parent_id, err });
        }
    };
    return !rollback_failed;
}

const RoleEntityRollbackTestContext = struct {
    allocator: std.mem.Allocator,
    fail_id: ?i64 = null,
    attempted_ids: std.ArrayList(i64) = .empty,

    fn deinit(context: *RoleEntityRollbackTestContext) void {
        context.attempted_ids.deinit(context.allocator);
    }
};

fn testRoleEntityRollback(context: *RoleEntityRollbackTestContext, entity_id: i64) !void {
    try context.attempted_ids.append(context.allocator, entity_id);
    if (context.fail_id == entity_id) return error.InjectedEntityRollbackFailure;
}

test "role entity rollback attempts every child and parent after a child failure" {
    var context: RoleEntityRollbackTestContext = .{
        .allocator = std.testing.allocator,
        .fail_id = 21,
    };
    defer context.deinit();

    const rollback_succeeded = rollbackRoleEntityTree(
        &context,
        100,
        &.{ 11, 12 },
        &.{ 21, 22 },
        testRoleEntityRollback,
    );

    try std.testing.expect(!rollback_succeeded);
    try std.testing.expectEqualSlices(i64, &.{ 11, 12, 21, 22, 100 }, context.attempted_ids.items);
}

const RoleResetPushContext = struct {
    conn: *Connection,
    alloc: mem.Alloc,
    io: std.Io,
};

fn pushConnectionRoleResetNotification(context: *const RoleResetPushContext, message: anytype) !void {
    try context.conn.push(context.alloc.gpa, context.io, message);
}

fn publishRoleResetNotifications(
    comptime push: anytype,
    context: anytype,
    remove_notify: pb.EntityRemoveNotify,
    role_entity_add_notify: pb.EntityAddNotify,
    concom_entity_add_notify: pb.EntityAddNotify,
    group_formation_notify: pb.UpdateGroupFormationNotify,
) !void {
    var first_push_error: ?anyerror = null;
    push(context, remove_notify) catch |err| {
        first_push_error = err;
        if (builtin.is_test) {
            std.log.warn("failed to publish old-entity removal after role reset: {t}", .{err});
        } else {
            std.log.err("failed to publish old-entity removal after role reset: {t}", .{err});
        }
    };
    push(context, role_entity_add_notify) catch |err| {
        if (first_push_error == null) first_push_error = err;
        if (builtin.is_test) {
            std.log.warn("failed to publish replacement role entities after role reset: {t}", .{err});
        } else {
            std.log.err("failed to publish replacement role entities after role reset: {t}", .{err});
        }
    };
    push(context, concom_entity_add_notify) catch |err| {
        if (first_push_error == null) first_push_error = err;
        if (builtin.is_test) {
            std.log.warn("failed to publish concomitant entities after role reset: {t}", .{err});
        } else {
            std.log.err("failed to publish concomitant entities after role reset: {t}", .{err});
        }
    };
    push(context, group_formation_notify) catch |err| {
        if (first_push_error == null) first_push_error = err;
        if (builtin.is_test) {
            std.log.warn("failed to publish updated group formation after role reset: {t}", .{err});
        } else {
            std.log.err("failed to publish updated group formation after role reset: {t}", .{err});
        }
    };
    if (first_push_error) |err| return err;
}

const RoleResetPushTestContext = struct {
    attempts: usize = 0,
    fail_at: usize = 0,
};

fn failSelectedRoleResetPush(context: *RoleResetPushTestContext, _: anytype) !void {
    context.attempts += 1;
    if (context.attempts == context.fail_at) return error.TestPushFailure;
}

test "role reset attempts every notification after an earlier push fails" {
    var context: RoleResetPushTestContext = .{ .fail_at = 1 };
    const group_formations: std.ArrayList(pb.GroupFormation) = .empty;

    try std.testing.expectError(
        error.TestPushFailure,
        publishRoleResetNotifications(
            failSelectedRoleResetPush,
            &context,
            .{ .IsRemove = true },
            .{ .RemoveTagIds = false },
            .{ .RemoveTagIds = false },
            .{ .GroupFormation = group_formations },
        ),
    );
    try std.testing.expectEqual(@as(usize, 4), context.attempts);
}

test "role reset attempts all remaining notifications for every possible push failure" {
    const group_formations: std.ArrayList(pb.GroupFormation) = .empty;
    for (1..5) |fail_at| {
        var context: RoleResetPushTestContext = .{ .fail_at = fail_at };
        try std.testing.expectError(
            error.TestPushFailure,
            publishRoleResetNotifications(
                failSelectedRoleResetPush,
                &context,
                .{ .IsRemove = true },
                .{ .RemoveTagIds = false },
                .{ .RemoveTagIds = false },
                .{ .GroupFormation = group_formations },
            ),
        );
        try std.testing.expectEqual(@as(usize, 4), context.attempts);
    }
}

pub fn resetRoles(
    scene: *Scene,
    fs: *FileSystem,
    assets: *const Assets,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    echo_comp: *PlayerEchoComponent,
    conn: *Connection,
    alloc: mem.Alloc,
    role_ids: ?[]const i32,
    buff_timers: *BuffTimerScheduler,
    now_ms: i64,
    io: std.Io,
    scene_committed: *bool,
) !void {
    scene_committed.* = false;
    // Entity protobuf construction can register timers before the formation
    // reaches its durable commit point. On any pre-commit failure, discard
    // those speculative registrations so the next scheduler pass rebuilds
    // exclusively from the restored live scene.
    errdefer if (!scene_committed.*) buff_timers.reset(alloc.gpa);
    const log = std.log.scoped(.reset_formation);
    const instance_dungeon = assets.tables.instance_dungeon.getDataById(scene.instance_id) orelse {
        log.err(
            "player({d}) last scene instance id {d} doesn't exist; refusing to commit a role transfer without a valid scene configuration",
            .{ scene.player_id, scene.instance_id },
        );
        return error.SceneInstanceDungeonNotFound;
    };

    const formation_index = try checkedFormationIndex(
        scene.formation_info.cur_formation,
        scene.formation_info.formations.len,
    );
    const formation = &scene.formation_info.formations[formation_index];

    const original_formation = RoleResetFormationSnapshot.capture(formation, role_ids);
    var removed_entity_ids: std.ArrayList(i64) = .empty;
    try removed_entity_ids.appendSlice(alloc.arena, original_formation.entity_ids[0..original_formation.count]);

    var new_entity_ids: [3]i64 = undefined;
    var new_entity_count: usize = 0;
    var replacement_entities_ready = false;
    const rollback_context = RoleEntityRollbackContext{
        .scene = scene,
        .gpa = alloc.gpa,
        .fs = fs,
    };
    errdefer if (!replacement_entities_ready) {
        while (new_entity_count > 0) {
            new_entity_count -= 1;
            const entity_id = new_entity_ids[new_entity_count];

            // RoleEntityTemplates may spawn vision/custom concomitant entities
            // alongside the role entity. Attempt every child rollback before
            // the parent, even when an earlier filesystem cleanup fails.
            if (scene.net_id_map.get(entity_id)) |entity_index| {
                const storage = scene.entities.get(entity_index);
                if (storage.concomitant) |concomitant| {
                    _ = rollbackRoleEntityTree(
                        &rollback_context,
                        entity_id,
                        concomitant.vision_entity_id,
                        concomitant.custom_entity_ids,
                        rollbackRoleSceneEntity,
                    );
                } else {
                    _ = rollbackRoleEntityTree(
                        &rollback_context,
                        entity_id,
                        &.{},
                        &.{},
                        rollbackRoleSceneEntity,
                    );
                }
            } else {
                _ = rollbackRoleEntityTree(
                    &rollback_context,
                    entity_id,
                    &.{},
                    &.{},
                    rollbackRoleSceneEntity,
                );
            }
        }

        original_formation.restore(formation);
    };

    var remove_notify: pb.EntityRemoveNotify = .{ .IsRemove = true };
    var remove_infos: std.ArrayList(pb.EntityRemoveInfo) = .empty;
    defer remove_infos.deinit(alloc.gpa);

    var role_entity_pbs: std.ArrayList(pb.EntityPb) = .empty;
    defer role_entity_pbs.deinit(alloc.gpa);
    var concom_entity_pbs: std.ArrayList(pb.EntityPb) = .empty;
    defer concom_entity_pbs.deinit(alloc.gpa);

    for (&formation.roles) |*maybe_role| if (maybe_role.*) |*role| {
        if (role_ids) |ids| {
            const should_reset = for (ids) |id| {
                if (id == role.role_id) break true;
            } else false;
            if (!should_reset) continue;
        }
        const entity = try RoleEntityTemplates.createRoleEntity(
            fs,
            scene,
            alloc,
            scene.player_id,
            assets,
            role_comp,
            weapon_comp,
            echo_comp,
            instance_dungeon,
            role.role_id,
        );
        new_entity_ids[new_entity_count] = entity.net_id;
        new_entity_count += 1;
        role.entity_id = entity.net_id;
        const storage = scene.entities.get(entity.index);
        const entity_pb = try entity_proto.build(
            alloc,
            assets,
            scene,
            buff_timers,
            entity.net_id,
            now_ms,
        );
        try role_entity_pbs.append(alloc.gpa, entity_pb);

        if (storage.concomitant) |concomitant| {
            for (concomitant.vision_entity_id) |concom_id| {
                if (!scene.net_id_map.contains(concom_id)) continue;
                const concom_pb = try entity_proto.build(
                    alloc,
                    assets,
                    scene,
                    buff_timers,
                    concom_id,
                    now_ms,
                );
                try concom_entity_pbs.append(alloc.gpa, concom_pb);
            }
            for (concomitant.custom_entity_ids) |concom_id| {
                if (!scene.net_id_map.contains(concom_id)) continue;
                const concom_pb = try entity_proto.build(
                    alloc,
                    assets,
                    scene,
                    buff_timers,
                    concom_id,
                    now_ms,
                );
                try concom_entity_pbs.append(alloc.gpa, concom_pb);
            }
        }
    };

    // Prepare every formation notification before sending the first one.
    // This prevents a later allocation/build failure from leaving the client
    // with only a prefix of the replacement-formation update.
    var role_entity_add_notify: pb.EntityAddNotify = .{ .RemoveTagIds = false };
    role_entity_add_notify.EntityPbs = role_entity_pbs;
    var concom_entity_add_notify: pb.EntityAddNotify = .{ .RemoveTagIds = false };
    concom_entity_add_notify.EntityPbs = concom_entity_pbs;

    var fight_role_infos: std.ArrayList(pb.FightRoleInfo) = .empty;
    defer fight_role_infos.deinit(alloc.gpa);
    for (formation.roles) |maybe_slot| {
        const slot = maybe_slot orelse continue;
        try fight_role_infos.append(alloc.gpa, .{
            .RoleId = slot.role_id,
            .EntityId = slot.entity_id,
            .OnStageWithoutControl = false,
        });
    }

    var fight_role_infos_wrapper: std.ArrayList(pb.FightRoleInfos) = .empty;
    defer fight_role_infos_wrapper.deinit(alloc.gpa);
    try fight_role_infos_wrapper.append(alloc.gpa, .{
        .GroupType = 1,
        .FightRoleInfos = fight_role_infos,
        .CurRole = formation.cur_role,
        .LivingStatus = .Alive,
        .IsFixedLocation = false,
    });

    var group_formations: std.ArrayList(pb.GroupFormation) = .empty;
    defer group_formations.deinit(alloc.gpa);
    try group_formations.append(alloc.gpa, .{
        .PlayerId = scene.player_id,
        .FightRoleInfos = fight_role_infos_wrapper,
        .CurrentGroupType = 1,
    });

    // Build one complete retirement list (children before parents) and the
    // matching client payload before changing the old entity set.
    var retired_entity_ids: std.ArrayList(i64) = .empty;
    defer retired_entity_ids.deinit(alloc.gpa);
    for (removed_entity_ids.items) |entity_id| {
        const entity_index = scene.net_id_map.get(entity_id) orelse continue;
        const storage = scene.entities.get(entity_index);
        if (storage.concomitant) |concomitant| {
            try appendEntityRemovalOrder(
                &retired_entity_ids,
                alloc.gpa,
                entity_id,
                concomitant.vision_entity_id,
                concomitant.custom_entity_ids,
            );
        } else {
            try appendEntityRemovalOrder(&retired_entity_ids, alloc.gpa, entity_id, &.{}, &.{});
        }
    }
    for (retired_entity_ids.items) |entity_id| {
        try remove_infos.append(alloc.gpa, .{ .EntityId = entity_id });
    }
    remove_notify.RemoveInfos = remove_infos;

    // Prepare every allocation, in-memory removal plan, and old-entity file
    // snapshot before the durable commit point. A preparation failure can then
    // still roll back the replacement entities and original formation.
    var removal_batch = try scene.prepareRemoveMany(alloc.gpa, fs, retired_entity_ids.items);
    defer removal_batch.deinit();

    // Persist the new formation while old entity records are still intact.
    // After this succeeds, the prepared batch can retire old entities without
    // any further allocation-dependent preparation.
    try buff_timers.ensureAllRegistered(alloc.gpa, scene, assets, now_ms);
    buff_timers.syncAllLeftDurations(scene, now_ms);
    try scene.save(fs, alloc.gpa);

    // The scene save is the durable commit point for the new formation. From
    // here on, a cleanup failure must retain the replacement entities and the
    // caller must not roll back the already-persisted role transfer.
    scene_committed.* = true;
    replacement_entities_ready = true;

    switch (try removal_batch.commit(scene, fs)) {
        .removed => {},
        .deferred_cleanup => log.warn(
            "old formation entities were retired in memory; persistent directory cleanup is queued for retry",
            .{},
        ),
    }

    // ensureAllRegistered ran before old entities were retired. Drop those
    // now-stale timer entries and let the next scheduler pass rebuild from
    // the committed replacement scene.
    buff_timers.reset(alloc.gpa);

    // The scene is already committed and cannot be rolled back because a
    // transport write failed. Attempt every prepared update so one transient
    // enqueue error does not suppress all later formation notifications.
    const push_context = RoleResetPushContext{
        .conn = conn,
        .alloc = alloc,
        .io = io,
    };
    try publishRoleResetNotifications(
        pushConnectionRoleResetNotification,
        &push_context,
        remove_notify,
        role_entity_add_notify,
        concom_entity_add_notify,
        .{ .GroupFormation = group_formations },
    );
}
