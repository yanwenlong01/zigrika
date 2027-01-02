const std = @import("std");
const pb = @import("proto").pb;
const mem = @import("../../mem.zig");
const FileSystem = @import("common").FileSystem;
const sliceToArrayList = @import("../component/entity/EntityComponentStorage.zig").sliceToArrayList;
const Assets = @import("../../data/Assets.zig");
const RoleEntityTemplates = @import("../templates/RoleEntityTemplates.zig");
const PlayerEntityTemplates = @import("../templates/PlayerEntityTemplates.zig");
const EventQueue = @import("../EventQueue.zig");
const PlayerID = @import("../PlayerID.zig");
const Scene = @import("../Scene.zig");
const SceneInstance = @import("../../fs/SceneInstance.zig");
const Connection = @import("../../network/Connection.zig");
const BuffTimerScheduler = @import("../schedulers/BuffTimerScheduler.zig");
const DirtySaveQueue = @import("../schedulers/DirtySaveQueue.zig");
const PlayerBasicComponent = @import("../component/player/PlayerBasicComponent.zig");
const PlayerSceneComponent = @import("../component/player/PlayerSceneComponent.zig");
const PlayerRoleComponent = @import("../component/player/PlayerRoleComponent.zig");
const PlayerWeaponComponent = @import("../component/player/PlayerWeaponComponent.zig");
const PlayerMotorComponent = @import("../component/player/PlayerMotorComponent.zig");
const PlayerEchoComponent = @import("../component/player/PlayerEchoComponent.zig");
const file_util = @import("../../fs/file_util.zig");
const FormationInfo = @import("../../fs/FormationInfo.zig");
const RoleInfo = @import("../../fs/RoleInfo.zig");
const WeaponItem = @import("../../fs/WeaponItem.zig");
const autopilot = @import("../helpers/autopilot.zig");
const RoleHelper = @import("../helpers/role.zig");
const Entity = Scene.Entity;
const Io = std.Io;
const lahai_roi_dungeon_id = 906;

// Embed join-scene patches in the gamesv executable. Reading these from the
// process working directory made successful scene entry depend on launching
// the server from the repository root and copying the scripts beside the
// deployed binary. The executable must remain self-contained after deployment.
const uid_watermark_patch = @embedFile("../../assets/scripts/join_scene_patches/uid_watermark.js");
const join_scene_patches = [_][]const u8{
    @embedFile("../../assets/scripts/join_scene_patches/goon_camera.js"),
    @embedFile("../../assets/scripts/join_scene_patches/camera_bindata.js"),
    @embedFile("../../assets/scripts/join_scene_patches/censorshipfix.js"),
    @embedFile("../../assets/scripts/join_scene_patches/debug_disable.js"),
    @embedFile("../../assets/scripts/join_scene_patches/main_watermask_disable.js"),
    @embedFile("../../assets/scripts/join_scene_patches/flight_fix.js"),
    @embedFile("../../assets/scripts/join_scene_patches/motorcycle.js"),
    @embedFile("../../assets/scripts/join_scene_patches/global_spawn.js"),
    @embedFile("../../assets/scripts/join_scene_patches/red_dot_remover.js"),
    @embedFile("../../assets/scripts/join_scene_patches/chat_limit.js"),
    @embedFile("../../assets/scripts/join_scene_patches/lily_is_cute.js"),
};

test "join-scene patches are embedded and the player watermark remains parameterized" {
    try std.testing.expect(std.mem.indexOf(u8, uid_watermark_patch, "{PLR_UID}") != null);
    try std.testing.expectEqual(@as(usize, 11), join_scene_patches.len);
    for (join_scene_patches) |patch| {
        try std.testing.expect(patch.len != 0);
    }
}
const roulette_slot_count = 8;
fn ensureValidFormation(
    formation_info: *FormationInfo,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
) !void {
    if (formation_info.formations.len == 0) return error.NoFormationSlots;

    var formation_index = std.math.cast(usize, formation_info.cur_formation) orelse 0;
    if (formation_index >= formation_info.formations.len) formation_index = 0;

    const is_empty = for (formation_info.formations[formation_index].roles) |maybe_role| {
        if (maybe_role != null) break false;
    } else true;

    if (is_empty) {
        var found_formation = false;
        for (formation_info.formations, 0..) |candidate, index| {
            const candidate_is_empty = for (candidate.roles) |maybe_role| {
                if (maybe_role != null) break false;
            } else true;
            if (!candidate_is_empty) {
                formation_index = index;
                found_formation = true;
                break;
            }
        }
        if (!found_formation) return error.EmptyFormation;
    }

    formation_info.cur_formation = @intCast(formation_index);
    const formation = &formation_info.formations[formation_index];
    var first_role_id: ?i32 = null;
    var current_role_found = false;

    for (formation.roles, 0..) |maybe_role, index| {
        const role = maybe_role orelse continue;
        for (formation.roles[0..index]) |previous_maybe_role| {
            if (previous_maybe_role) |previous_role| {
                if (previous_role.role_id == role.role_id) return error.DuplicateFormationRole;
            }
        }

        const role_info = role_comp.role_map.getPtr(role.role_id) orelse
            return error.FormationRoleNotFound;
        _ = weapon_comp.weapon_map.get(role_info.weapon) orelse
            return error.FormationWeaponNotFound;

        if (first_role_id == null) first_role_id = role.role_id;
        if (role.role_id == formation.cur_role) current_role_found = true;
    }

    const fallback_role_id = first_role_id orelse return error.EmptyFormation;
    if (!current_role_found) formation.cur_role = fallback_role_id;

    for (&formation.roles) |*maybe_role| {
        if (maybe_role.*) |*role| role.entity_id = -1;
    }
}

fn seedInitialFormation(formation_info: *FormationInfo, role_id: i32) void {
    formation_info.cur_formation = 0;
    formation_info.formations[0].cur_role = role_id;
    formation_info.formations[0].roles[0] = .{ .role_id = role_id };
}

fn ensureInitialPlayerFormation(
    formation_info: *FormationInfo,
    basic_comp: *PlayerBasicComponent,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    fs: *FileSystem,
    assets: *const Assets,
    alloc: mem.Alloc,
) !void {
    const gender = basic_comp.info.attributes.sex;
    const role_id = RoleHelper.selectedMainRoleId(
        assets,
        role_comp,
        gender,
        basic_comp.info.selected_main_role_id,
    ) orelse return error.InitialMainRoleNotFound;

    // Guard the initial formation independently of selection fallback
    // behavior: a first-time player must never receive another gender's role.
    if (!RoleHelper.isMainRoleForGender(assets, gender, role_id)) {
        return error.InitialMainRoleNotFound;
    }

    _ = try RoleHelper.ensureRoleWeapon(alloc, fs, assets, role_comp, weapon_comp, role_id);
    seedInitialFormation(formation_info, role_id);

    if (RoleHelper.setSelectedMainRole(basic_comp, role_id)) {
        try RoleHelper.saveBasicInfo(fs, alloc.arena, basic_comp);
    }
}

test "initial player formation seeds exactly one selected main role" {
    var formation_info: FormationInfo = .default;
    seedInitialFormation(&formation_info, 12345);

    try std.testing.expectEqual(@as(i32, 0), formation_info.cur_formation);
    try std.testing.expectEqual(@as(i32, 12345), formation_info.formations[0].cur_role);
    try std.testing.expect(formation_info.formations[0].roles[0] != null);
    try std.testing.expectEqual(@as(i32, 12345), formation_info.formations[0].roles[0].?.role_id);
    try std.testing.expect(formation_info.formations[0].roles[1] == null);
    try std.testing.expect(formation_info.formations[0].roles[2] == null);
}

fn rouletteSkillIds(arena: std.mem.Allocator, ids: []const i32) !std.ArrayList(i32) {
    const items = try arena.alloc(i32, roulette_slot_count);
    @memset(items, 0);
    const count = @min(ids.len, roulette_slot_count);
    @memcpy(items[0..count], ids[0..count]);
    return sliceToArrayList(i32, items);
}

fn notifyTransportRoadways(fs: *FileSystem, alloc: mem.Alloc, scene: *Scene, conn: *Connection, assets: *const Assets, io: std.Io) !void {
    const instance_dungeon = assets.tables.instance_dungeon.getDataById(scene.instance_id) orelse return;
    const roads = try autopilot.roadIdsForMap(fs, alloc, instance_dungeon.MapConfigId);
    if (roads.items.len == 0) return;

    try conn.push(alloc.gpa, io, pb.SceneRoadSyncNotify{
        .InstanceId = scene.instance_id,
        .EnabledRoads = roads,
    });
}

fn notifyInfrastructureRoadData(alloc: mem.Alloc, conn: *Connection, assets: *const Assets, io: std.Io) !void {
    var roads: std.ArrayList(pb.InfrOneRoad) = .empty;
    for (assets.tables.infr_road_build.items) |cfg| {
        if (cfg.DungeonId != lahai_roi_dungeon_id) continue;

        try roads.append(alloc.arena, .{
            .RoadId = cfg.Id,
            .status = .InfrStatusComplete,
            .CompleteTime = 0,
            .TotalGiftCount = 0,
            .LastGiftTime = 0,
        });
    }

    try conn.push(alloc.gpa, io, pb.InfrRoadUpdateNotify{
        .RoadInfo = .{ .Roads = roads },
    });
}

fn containsI32(items: []const i32, value: i32) bool {
    for (items) |item| {
        if (item == value) return true;
    }
    return false;
}

fn appendUniqueI32(items: *std.ArrayList(i32), arena: std.mem.Allocator, value: i32) !void {
    if (containsI32(items.items, value)) return;
    try items.append(arena, value);
}

fn appendCompletedRoadDataLayers(scene_info: *pb.SceneInformation, assets: *const Assets, arena: std.mem.Allocator) !void {
    var repaired_layers: std.ArrayList(i32) = .empty;
    var unrepaired_layers: std.ArrayList(i32) = .empty;

    for (assets.tables.infr_road_build.items) |cfg| {
        if (cfg.DungeonId != lahai_roi_dungeon_id) continue;

        for (cfg.LoadDataLayers) |layer| {
            try appendUniqueI32(&repaired_layers, arena, layer);
        }
        for (cfg.UnloadDataLayers) |layer| {
            try appendUniqueI32(&unrepaired_layers, arena, layer);
        }
    }

    var data_layers: std.ArrayList(i32) = .empty;
    for (scene_info.DataLayers.items) |layer| {
        if (!containsI32(unrepaired_layers.items, layer)) {
            try appendUniqueI32(&data_layers, arena, layer);
        }
    }
    for (repaired_layers.items) |layer| {
        try appendUniqueI32(&data_layers, arena, layer);
    }

    scene_info.DataLayers = data_layers;
}

pub fn handleScenePendingUpdates(
    _: EventQueue.Dequeue(.scene_pending_updates),
    scene: *Scene,
    conn: *Connection,
    alloc: mem.Alloc,
    io: std.Io,
) !void {
    var data: std.ArrayList(pb.CombatReceiveData) = .empty;
    _ = try scene.appendBattleStateNotify(alloc.arena, &data);
    const combine_detaches = scene.pendingCombineDetaches();
    for (combine_detaches) |detach| try data.append(alloc.arena, Scene.removeCombineNotify(detach));
    if (data.items.len == 0) return;

    try conn.push(alloc.gpa, io, pb.CombatReceivePackNotify{ .Data = data });
    for (combine_detaches) |detach| try scene.signalFsmDissolveCombine(alloc.gpa, detach.combine_entity_id);
    scene.clearPendingCombineDetaches();
}

pub fn exploreSkillNotify(alloc: mem.Alloc, scene: *Scene, conn: *Connection, io: std.Io) !void {
    var roulette_info: std.ArrayList(pb.ExploreSkillRoulette) = .empty;
    defer roulette_info.deinit(alloc.gpa);
    try roulette_info.append(alloc.gpa, .{
        .SkillIds = try rouletteSkillIds(alloc.arena, scene.explore_tools_info.roulette),
        .ExtraItemId = scene.explore_tools_info.explore_extra_item_id,
        .ExploreSkill = scene.explore_tools_info.active_explore_skill,
    });
    try roulette_info.append(alloc.gpa, .{
        .SkillIds = try rouletteSkillIds(alloc.arena, scene.explore_tools_info.function_roulette),
        .ExtraItemId = scene.explore_tools_info.function_extra_item_id,
        .ExploreSkill = scene.explore_tools_info.active_function_skill,
    });
    try roulette_info.append(alloc.gpa, .{});
    try roulette_info.append(alloc.gpa, .{
        .SkillIds = try rouletteSkillIds(alloc.arena, scene.explore_tools_info.motorcycle_roulette),
        .ExtraItemId = scene.explore_tools_info.motorcycle_extra_item_id,
        .ExploreSkill = scene.explore_tools_info.active_motorcycle_skill,
    });

    const vision_explore_notify: pb.VisionExploreSkillNotify = .{
        .ExploreSkill = scene.explore_tools_info.active_explore_skill,
    };
    try conn.push(alloc.gpa, io, pb.ExploreToolAllNotify{
        .ExploreSkill = scene.explore_tools_info.active_explore_skill,
        .SkillList = sliceToArrayList(i32, scene.explore_tools_info.unlocked_explore_skills),
    });
    try conn.push(alloc.gpa, io, pb.ExploreSkillRouletteUpdateNotify{
        .RouletteInfo = roulette_info,
    });
    try conn.push(alloc.gpa, io, vision_explore_notify);
}

const SceneDataState = enum {
    new_player,
    new_instance,
    existing,
};

fn classifySceneData(
    instance_present: bool,
    formation_present: bool,
    explore_tools_present: bool,
) !SceneDataState {
    if (formation_present != explore_tools_present) return error.IncompleteSceneData;

    if (!formation_present) {
        if (instance_present) return error.IncompleteSceneData;
        return .new_player;
    }

    return if (instance_present) .existing else .new_instance;
}

fn inspect_scene_data(
    fs: *FileSystem,
    arena: std.mem.Allocator,
    player_id: i32,
    instance_id: i32,
) !SceneDataState {
    const basic_info_path = try std.fmt.allocPrint(arena, "player/{d}/basic_info", .{player_id});
    const instance_path = try std.fmt.allocPrint(arena, "player/{d}/scene/{d}/instance", .{ player_id, instance_id });
    const formation_path = try std.fmt.allocPrint(arena, "player/{d}/formation_info", .{player_id});
    const explore_tools_path = try std.fmt.allocPrint(arena, "player/{d}/explore_tools_info", .{player_id});

    const basic_info_content = try fs.readFile(arena, basic_info_path);
    if (basic_info_content == null) return error.MissingBasicInfo;
    if (basic_info_content.?.len == 0) return error.EmptyBasicInfo;

    const instance_content = try fs.readFile(arena, instance_path);
    const formation_content = try fs.readFile(arena, formation_path);
    const explore_tools_content = try fs.readFile(arena, explore_tools_path);

    if (instance_content) |content| {
        if (content.len == 0) return error.EmptySceneDataFile;
    }
    if (formation_content) |content| {
        if (content.len == 0) return error.EmptySceneDataFile;
    }
    if (explore_tools_content) |content| {
        if (content.len == 0) return error.EmptySceneDataFile;
    }

    return try classifySceneData(
        instance_content != null,
        formation_content != null,
        explore_tools_content != null,
    );
}

test "scene data classification distinguishes new players from new instances" {
    try std.testing.expectEqual(SceneDataState.new_player, try classifySceneData(false, false, false));
    try std.testing.expectEqual(SceneDataState.new_instance, try classifySceneData(false, true, true));
    try std.testing.expectEqual(SceneDataState.existing, try classifySceneData(true, true, true));
    try std.testing.expectError(error.IncompleteSceneData, classifySceneData(true, false, false));
    try std.testing.expectError(error.IncompleteSceneData, classifySceneData(false, true, false));
    try std.testing.expectError(error.IncompleteSceneData, classifySceneData(false, false, true));
}

const SceneFileSnapshot = struct {
    path: []const u8,
    content: ?[]const u8,
};

const RoleWeaponMemorySnapshot = struct {
    role_id: i32,
    weapon_id: i32,
};

const WeaponMemorySnapshot = struct {
    incr_id: i32,
    item: WeaponItem,
};

fn containsWeaponSnapshot(snapshots: []const WeaponMemorySnapshot, incr_id: i32) bool {
    for (snapshots) |snapshot| {
        if (snapshot.incr_id == incr_id) return true;
    }
    return false;
}

test "first scene rollback restores selected role and weapon ownership in memory" {
    var role_map: std.array_hash_map.Auto(i32, RoleInfo) = .empty;
    defer role_map.deinit(std.testing.allocator);
    try role_map.put(std.testing.allocator, 1501, .{ .weapon = 7 });

    var weapon_map: std.array_hash_map.Auto(i32, WeaponItem) = .empty;
    defer weapon_map.deinit(std.testing.allocator);
    try weapon_map.put(std.testing.allocator, 7, .{ .id = 2101, .role_id = 1501 });

    var basic_comp: PlayerBasicComponent = .{ .player_id = 1, .info = .default };
    basic_comp.info.selected_main_role_id = 1501;

    var role_comp: PlayerRoleComponent = .{
        .player_id = 1,
        .role_map = role_map,
        .equipment_map = .empty,
    };
    var weapon_comp: PlayerWeaponComponent = .{
        .player_id = 1,
        .weapon_map = weapon_map,
    };

    role_comp.role_map.getPtr(1501).?.weapon = 8;
    weapon_comp.weapon_map.getPtr(7).?.role_id = null;
    try weapon_comp.weapon_map.put(std.testing.allocator, 8, .{ .id = 2102, .role_id = 1501 });
    basic_comp.info.selected_main_role_id = 1502;

    const role_snapshots = [_]RoleWeaponMemorySnapshot{.{ .role_id = 1501, .weapon_id = 7 }};
    const weapon_snapshots = [_]WeaponMemorySnapshot{.{
        .incr_id = 7,
        .item = .{ .id = 2101, .role_id = 1501 },
    }};
    var scratch_keys: [2]i32 = undefined;

    restoreFirstSceneMemory(
        &basic_comp,
        &role_comp,
        &weapon_comp,
        1501,
        &role_snapshots,
        &weapon_snapshots,
        &scratch_keys,
    );

    try std.testing.expectEqual(@as(i32, 1501), basic_comp.info.selected_main_role_id);
    try std.testing.expectEqual(@as(i32, 7), role_comp.role_map.get(1501).?.weapon);
    try std.testing.expectEqual(@as(usize, 1), weapon_comp.weapon_map.count());
    try std.testing.expectEqual(@as(?i32, 1501), weapon_comp.weapon_map.get(7).?.role_id);
    try std.testing.expect(!weapon_comp.weapon_map.contains(8));
}

fn restoreFirstSceneMemory(
    basic_comp: *PlayerBasicComponent,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    selected_main_role_id: i32,
    role_snapshots: []const RoleWeaponMemorySnapshot,
    weapon_snapshots: []const WeaponMemorySnapshot,
    scratch_keys: []i32,
) void {
    basic_comp.info.selected_main_role_id = selected_main_role_id;

    for (role_snapshots) |snapshot| {
        if (role_comp.role_map.getPtr(snapshot.role_id)) |role| {
            role.weapon = snapshot.weapon_id;
        }
    }

    var current_count: usize = 0;
    var iterator = weapon_comp.weapon_map.iterator();
    while (iterator.next()) |entry| {
        if (current_count >= scratch_keys.len) {
            std.log.err("weapon map grew beyond the reserved first-scene rollback capacity", .{});
            break;
        }
        scratch_keys[current_count] = entry.key_ptr.*;
        current_count += 1;
    }

    for (scratch_keys[0..current_count]) |incr_id| {
        if (!containsWeaponSnapshot(weapon_snapshots, incr_id)) {
            _ = weapon_comp.weapon_map.fetchSwapRemove(incr_id);
        }
    }

    for (weapon_snapshots) |snapshot| {
        if (weapon_comp.weapon_map.getPtr(snapshot.incr_id)) |item| {
            item.* = snapshot.item;
        }
    }
}

fn snapshotSceneFile(
    arena: std.mem.Allocator,
    fs: *FileSystem,
    path: []const u8,
) !SceneFileSnapshot {
    return .{
        .path = path,
        .content = try fs.readFile(arena, path),
    };
}

fn snapshotDirectoryFiles(
    arena: std.mem.Allocator,
    fs: *FileSystem,
    directory: []const u8,
    snapshots: *std.ArrayList(SceneFileSnapshot),
) !void {
    const dir = try fs.readDir(directory) orelse return;
    defer dir.deinit();

    for (dir.entries) |entry| {
        if (entry.kind != .file) continue;
        try snapshots.append(arena, try snapshotSceneFile(arena, fs, entry.path));
    }
}

fn hasSnapshot(snapshots: []const SceneFileSnapshot, path: []const u8) bool {
    for (snapshots) |snapshot| {
        if (std.mem.eql(u8, snapshot.path, path)) return true;
    }
    return false;
}

fn rollbackDirectoriesToSnapshot(
    fs: *FileSystem,
    directories: []const []const u8,
    snapshots: []const SceneFileSnapshot,
) void {
    const log = std.log.scoped(.scene_init_rollback);
    for (directories) |directory| {
        const dir = fs.readDir(directory) catch |err| {
            log.err("failed to enumerate candidate directory {s} during rollback: {t}", .{ directory, err });
            continue;
        } orelse continue;
        defer dir.deinit();

        for (dir.entries) |entry| {
            if (entry.kind != .file or hasSnapshot(snapshots, entry.path)) continue;
            fs.deleteFile(entry.path) catch |err| {
                log.err("failed to remove newly-created candidate file {s}: {t}", .{ entry.path, err });
            };
        }
    }

    rollbackSceneFiles(fs, snapshots);
}

fn rollbackSceneFiles(
    fs: *FileSystem,
    snapshots: []const SceneFileSnapshot,
) void {
    const log = std.log.scoped(.scene_init_rollback);
    for (snapshots) |snapshot| {
        if (snapshot.content) |content| {
            fs.writeFile(snapshot.path, content) catch |err| {
                log.err("failed to restore scene file {s}: {t}", .{ snapshot.path, err });
            };
        } else {
            fs.deleteFile(snapshot.path) catch |err| {
                log.err("failed to remove newly created scene file {s}: {t}", .{ snapshot.path, err });
            };
        }
    }
}

pub fn onInitialSceneJoin(
    event: EventQueue.Dequeue(.initial_scene_join),
    events: *EventQueue,
    fs: *FileSystem,
    alloc: mem.Alloc,
    player_id: PlayerID,
    assets: *const Assets,
    scene_comp: *PlayerSceneComponent,
    basic_comp: *PlayerBasicComponent,
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    cur_scene: *?Scene,
    buff_timers: *BuffTimerScheduler,
    dirty_saves: *DirtySaveQueue,
    io: Io,
) !void {
    const log = std.log.scoped(.initial_scene_join);
    const target_instance_id = scene_comp.last_scene_info.instance_id;
    log.info("starting initial scene join for player {d}, instance {d}", .{ player_id.id, target_instance_id });
    const scene_data_state = try inspect_scene_data(fs, alloc.arena, scene_comp.player_id, target_instance_id);
    log.info("player {d} scene data classified as {t}", .{ player_id.id, scene_data_state });

    const now_ms = (Io.Clock.awake).now(io).toMilliseconds();

    // Persist the active scene before preparing its replacement. Keep the
    // current in-memory scene and its timer scheduler alive until the candidate
    // scene has been fully initialized, saved, and queued for transition.
    if (cur_scene.*) |*active_scene| {
        try DirtySaveQueue.saveAllBuffs(
            alloc.gpa,
            fs,
            active_scene,
            buff_timers,
            assets,
            now_ms,
        );
    }

    try dirty_saves.flush(
        alloc.gpa,
        fs,
        role_comp,
        weapon_comp,
        if (cur_scene.*) |*active_scene| active_scene else null,
        buff_timers,
        assets,
        now_ms,
    );

    const instance_dungeon = assets.tables.instance_dungeon.getDataById(target_instance_id) orelse {
        log.err(
            "player({d}) last scene instance id {d} doesn't exist",
            .{ player_id.id, target_instance_id },
        );
        return error.InstanceDungeonNotFound;
    };

    // Snapshot after flushing the active scene: rollback must preserve those
    // legitimate saves while undoing only candidate-scene writes.
    const player_root = try std.fmt.allocPrint(alloc.arena, "player/{d}", .{scene_comp.player_id});
    const basic_info_path = try std.fmt.allocPrint(alloc.arena, "{s}/basic_info", .{player_root});
    const formation_path = try std.fmt.allocPrint(alloc.arena, "{s}/formation_info", .{player_root});
    const explore_tools_path = try std.fmt.allocPrint(alloc.arena, "{s}/explore_tools_info", .{player_root});
    const role_dir_path = try std.fmt.allocPrint(alloc.arena, "{s}/{s}", .{ player_root, RoleInfo.data_dir });
    const weapon_dir_path = try std.fmt.allocPrint(alloc.arena, "{s}/weapon", .{player_root});
    const scene_dir_path = try std.fmt.allocPrint(alloc.arena, "{s}/scene/{d}", .{ player_root, target_instance_id });

    var scene_file_snapshots: std.ArrayList(SceneFileSnapshot) = .empty;
    try scene_file_snapshots.append(alloc.arena, try snapshotSceneFile(alloc.arena, fs, basic_info_path));
    try scene_file_snapshots.append(alloc.arena, try snapshotSceneFile(alloc.arena, fs, formation_path));
    try scene_file_snapshots.append(alloc.arena, try snapshotSceneFile(alloc.arena, fs, explore_tools_path));
    try snapshotDirectoryFiles(alloc.arena, fs, role_dir_path, &scene_file_snapshots);
    try snapshotDirectoryFiles(alloc.arena, fs, weapon_dir_path, &scene_file_snapshots);
    try snapshotDirectoryFiles(alloc.arena, fs, scene_dir_path, &scene_file_snapshots);

    var scene_data_committed = false;
    errdefer if (!scene_data_committed) rollbackDirectoriesToSnapshot(
        fs,
        &.{ scene_dir_path, role_dir_path, weapon_dir_path },
        scene_file_snapshots.items,
    );

    const original_selected_main_role_id = basic_comp.info.selected_main_role_id;
    var role_memory_snapshots: std.ArrayList(RoleWeaponMemorySnapshot) = .empty;
    var role_iterator = role_comp.role_map.iterator();
    while (role_iterator.next()) |entry| {
        try role_memory_snapshots.append(alloc.arena, .{
            .role_id = entry.key_ptr.*,
            .weapon_id = entry.value_ptr.weapon,
        });
    }

    const weapon_restore_keys = try alloc.arena.alloc(i32, weapon_comp.weapon_map.count() + 1);
    var weapon_memory_snapshots: std.ArrayList(WeaponMemorySnapshot) = .empty;
    var weapon_iterator = weapon_comp.weapon_map.iterator();
    while (weapon_iterator.next()) |entry| {
        try weapon_memory_snapshots.append(alloc.arena, .{
            .incr_id = entry.key_ptr.*,
            .item = entry.value_ptr.*,
        });
    }

    errdefer if (!scene_data_committed) restoreFirstSceneMemory(
        basic_comp,
        role_comp,
        weapon_comp,
        original_selected_main_role_id,
        role_memory_snapshots.items,
        weapon_memory_snapshots.items,
        weapon_restore_keys,
    );

    var next_scene = try Scene.init(alloc.gpa, fs, player_id.id, instance_dungeon.Id);
    // A candidate scene does not own the persisted entity directory until the
    // transition commits. On failure, release only its in-memory allocations.
    errdefer next_scene.deinitMemory(alloc.gpa);

    if (next_scene.instance.players.len == 0) {
        next_scene.instance.players = try alloc.gpa.alloc(SceneInstance.Player, 1);
        next_scene.instance.players[0] = .{
            .id = player_id.id,
            .location = event.data.location orelse .{
                @floatFromInt(instance_dungeon.BornPosition[0]),
                @floatFromInt(instance_dungeon.BornPosition[1]),
                @floatFromInt(instance_dungeon.BornPosition[2]),
            },
            .rotation = event.data.rotation orelse .{
                @floatFromInt(instance_dungeon.BornRotation[0]),
                @floatFromInt(instance_dungeon.BornRotation[1]),
                @floatFromInt(instance_dungeon.BornRotation[2]),
            },
        };
    } else {
        var existing_player: ?*SceneInstance.Player = null;
        for (next_scene.instance.players) |*scene_player| {
            if (scene_player.id == player_id.id) {
                existing_player = scene_player;
                break;
            }
        }

        const scene_player = existing_player orelse return error.PlayerNotFoundInScene;
        if (event.data.location) |location| {
            scene_player.location = location;
            scene_player.rotation = event.data.rotation orelse .{
                @floatFromInt(instance_dungeon.BornRotation[0]),
                @floatFromInt(instance_dungeon.BornRotation[1]),
                @floatFromInt(instance_dungeon.BornRotation[2]),
            };
        }
    }

    if (scene_data_state == .new_player) {
        log.info("initializing first scene data for player {d}, gender {d}", .{ player_id.id, basic_comp.info.attributes.sex });
        // The first Scene. Basic data should be initialized.
        next_scene.explore_tools_info.unlocked_explore_skills = blk: {
            var list: std.ArrayList(i32) = .empty;
            for (assets.tables.explore_tools.items) |tool| {
                if (tool.Authorization.map.entries.len == 0) {
                    try list.append(alloc.gpa, tool.PhantomSkillId);
                }
            }
            break :blk try list.toOwnedSlice(alloc.gpa);
        };

        next_scene.explore_tools_info.roulette = blk: {
            const default_roulette: []const i32 = &.{ 6002, 1001, 1007 };
            const additional_roulette: []const i32 = &.{ 1015, 1029, 1009 };

            var list: std.ArrayList(i32) = .empty;
            for (default_roulette) |skill_id| {
                try list.append(alloc.gpa, skill_id);
            }
            for (assets.tables.explore_tools.items) |tool| {
                if (std.mem.indexOfScalar(i32, additional_roulette, tool.PhantomSkillId) != null) {
                    try list.append(alloc.gpa, tool.PhantomSkillId);
                }
            }
            while (list.items.len < roulette_slot_count) {
                try list.append(alloc.gpa, 0);
            }
            break :blk try list.toOwnedSlice(alloc.gpa);
        };

        next_scene.explore_tools_info.motorcycle_roulette = try alloc.gpa.dupe(i32, &[_]i32{ 6001, 6003, 6007, 6011, 6012, 6020, 0, 0 });

        // A brand-new player has no persisted formation. Seed it from the
        // player's selected gender and the loaded main-role data before the
        // common formation validator runs.
        try ensureInitialPlayerFormation(
            &next_scene.formation_info,
            basic_comp,
            role_comp,
            weapon_comp,
            fs,
            assets,
            alloc,
        );
    }

    try ensureValidFormation(&next_scene.formation_info, role_comp, weapon_comp);

    var next_buff_timers: BuffTimerScheduler = .{};
    errdefer next_buff_timers.deinit(alloc.gpa);
    const new_scene_now_ms = (Io.Clock.awake).now(io).toMilliseconds();
    try next_buff_timers.ensureAllRegistered(alloc.gpa, &next_scene, assets, new_scene_now_ms);
    next_buff_timers.syncAllLeftDurations(&next_scene, new_scene_now_ms);
    try next_scene.save(fs, alloc.gpa);
    log.info("candidate scene {d} saved for player {d}", .{ next_scene.instance_id, player_id.id });

    // Enqueue before the no-fail ownership swap. If enqueue fails, the old
    // scene remains active and the candidate is discarded by errdefer.
    try events.enqueue(.scene_switch, .{
        .pending_flow = event.data.pending_flow,
    });

    if (cur_scene.*) |*active_scene| {
        if (active_scene.instance_id == next_scene.instance_id) {
            // The replacement owns the shared entity directory after commit.
            // Release the old scene's memory without deleting that directory.
            active_scene.deinitMemory(alloc.gpa);
        } else {
            active_scene.deinit(alloc.gpa, fs);
        }
    }

    buff_timers.reset(alloc.gpa);
    buff_timers.* = next_buff_timers;
    next_buff_timers = .{};
    cur_scene.* = next_scene;
    scene_data_committed = true;
    log.info("initial scene {d} committed for player {d}", .{ cur_scene.*.?.instance_id, player_id.id });

    // The replacement now owns this scene instance. Only now may transient
    // entity files from a previous visit be cleared. Cleanup is best-effort:
    // a filesystem cleanup error must not roll back an already queued transition.
    var cleanup_arena = std.heap.ArenaAllocator.init(alloc.gpa);
    defer cleanup_arena.deinit();
    if (cur_scene.*) |*committed_scene| {
        committed_scene.clear_entities(&cleanup_arena, fs) catch |err| {
            log.err(
                "failed to clear transient entity files after scene commit for player({d}) instance({d}): {t}",
                .{ player_id.id, committed_scene.instance_id, err },
            );
        };
    }
}
pub fn notifyJoinScene(
    event: EventQueue.Dequeue(.scene_switch),
    events: *EventQueue,
    fs: *FileSystem,
    assets: *const Assets,
    conn: *Connection,
    alloc: mem.Alloc,
    player_id: PlayerID,
    scene_comp: *PlayerSceneComponent,
    basic_comp: *PlayerBasicComponent, // we'll have to be able to query for component of each individual player if we're going to implement MP
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    motor_comp: *PlayerMotorComponent,
    echo_comp: *PlayerEchoComponent,
    scene: *Scene,
    buff_timers: *BuffTimerScheduler,
    io: Io,
) !void {
    const log = std.log.scoped(.scene_join);
    try exploreSkillNotify(alloc, scene, conn, io);
    var scene_info: pb.SceneInformation = .{
        .InstanceId = scene.instance_id,
        .OwnerId = scene.instance.owner_id,
        .CurContextId = player_id.id,
        .Mode = .Single,
        .SceneBulletOwnerId = 2, // todo: unhardcode this
    };

    scene_info.TimeInfo = .{
        .Hour = scene.instance.map_time.hour,
        .Minute = scene.instance.map_time.minute,
        .OwnerTimeClockTimeSpan = scene.instance.map_time.owner_clock_time_span,
    };

    const instance_dungeon = assets.tables.instance_dungeon.getDataById(scene_comp.last_scene_info.instance_id) orelse {
        // TODO: fallback to default instance id?
        log.err(
            "player({d}) last scene instance id {d} doesn't exist",
            .{ player_id.id, scene_comp.last_scene_info.instance_id },
        );
        return;
    };
    if (instance_dungeon.Id == lahai_roi_dungeon_id) {
        try appendCompletedRoadDataLayers(&scene_info, assets, alloc.arena);
    }

    for (scene.instance.players) |scene_player| {
        if (scene_player.id == player_id.id) {
            var fight_role_groups: std.ArrayList(pb.FightRoleInfos) = .empty;

            const formation = &scene.formation_info.formations[@intCast(scene.formation_info.cur_formation)];
            var infos: pb.FightRoleInfos = .{
                .GroupType = scene_player.group_type,
                .CurRole = formation.cur_role,
                .LivingStatus = .Alive, // TODO: keep track of this
            };

            const motorcycle_entity = try PlayerEntityTemplates.createMotorcycleEntity(
                fs,
                scene,
                alloc,
                player_id.id,
                assets,
                motor_comp,
            );
            const player_scene_entity = try PlayerEntityTemplates.createPlayerSceneEntity(fs, scene, alloc, player_id.id, assets, motorcycle_entity.net_id);
            _ = try PlayerEntityTemplates.ensureMotorcycleCompanionEntity(
                fs,
                scene,
                alloc,
                player_id.id,
                assets,
                motorcycle_entity,
                player_scene_entity,
            );
            _ = try PlayerEntityTemplates.createSceneBattleEntity(fs, scene, alloc, player_id.id, assets);

            for (&formation.roles) |*maybe_role| if (maybe_role.*) |*role| {
                const entity = try RoleEntityTemplates.createRoleEntity(
                    fs,
                    scene,
                    alloc,
                    player_id.id,
                    assets,
                    role_comp,
                    weapon_comp,
                    echo_comp,
                    instance_dungeon,
                    role.role_id,
                );
                role.entity_id = entity.net_id;
                try infos.FightRoleInfos.append(alloc.arena, .{
                    .RoleId = role.role_id,
                    .EntityId = entity.net_id,
                    .OnStageWithoutControl = role.on_stage_without_control,
                });
            };

            try fight_role_groups.append(alloc.arena, infos);

            try scene_info.PlayerInfos.append(alloc.arena, .{
                .PlayerId = player_id.id,
                .PlayerName = basic_comp.info.attributes.name,
                .Level = basic_comp.info.attributes.level,
                .GroupType = scene_player.group_type,
                .Location = .{ // maybe it should be extracted from the active entity instead of storing it? Not quite sure.
                    .X = scene_player.location[0],
                    .Y = scene_player.location[1],
                    .Z = scene_player.location[2],
                },
                .Rotation = .{
                    .Roll = scene_player.rotation[0],
                    .Pitch = scene_player.rotation[1],
                    .Yaw = scene_player.rotation[2],
                },
                .FightRoleInfos = fight_role_groups,
                .CurRole = formation.cur_role,
                .VehiclePlayerData = .{},
                .PlayerPrefix = 1,
                .PlayerGEIncHandle = 0,
                .Gravity = .{},
            });

            break;
        }
    } else {
        // Shouldn't happen unless scene instance file is corrupted. Maybe should log it as well?
        return error.PlayerNotFoundInScene;
    }
    const now_ms = (Io.Clock.awake).now(io).toMilliseconds();
    try buff_timers.ensureAllRegistered(alloc.gpa, scene, assets, now_ms);
    buff_timers.syncAllLeftDurations(scene, now_ms);
    const fsm_clock: Io.Clock = .awake;
    try scene.initFsmRuntimes(alloc.gpa, fsm_clock.now(io).toMilliseconds());
    try scene.save(fs, alloc.gpa);

    var aoi: pb.PlayerSceneAoiData = .{};

    const entities = scene.entities.slice();
    for (0..entities.len) |index| {
        const storage = entities.get(index);
        const entity = try storage.entityToProto(storage.entity_id.net_id, alloc, assets);
        try aoi.Entities.append(alloc.arena, entity);
    }

    scene_info.AoiData = aoi;
    log.info("sending JoinSceneNotify for player {d}, instance {d}, entities {d}", .{ player_id.id, scene.instance_id, aoi.Entities.items.len });

    try conn.push(alloc.gpa, io, pb.JoinSceneNotify{
        .MaxEntityId = 0,
        .SceneInfo = scene_info,
        .TransitionOption = .{},
    });

    try events.enqueue(.after_scene_join, .{
        .pending_flow = event.data.pending_flow,
    });
}

pub fn formationUpdateNotify(
    _: EventQueue.Dequeue(.update_formations),
    conn: *Connection,
    scene: *Scene,
    query: Scene.Query(&.{
        Entity,
        *Entity.AttributeComponent,
    }),
    role_comp: *PlayerRoleComponent,
    weapon_comp: *PlayerWeaponComponent,
    alloc: mem.Alloc,
    io: std.Io,
) !void {
    const log = std.log.scoped(.update_formations);

    var update_formation_notify: pb.UpdateFormationNotify = .default;
    const main_scene_player = scene.instance.players[0];
    var formations: std.ArrayList(pb.FightFormationNotifyInfo) = .empty;

    for (scene.formation_info.formations, 1..) |formation, i| {
        const has_any_role = for (formation.roles) |maybe_role| {
            if (maybe_role != null) break true;
        } else false;
        if (!has_any_role) continue;
        const id: i32 = @intCast(i);
        var role_infos: std.ArrayList(pb.FormationRoleInfo) = .empty;

        for (formation.roles) |maybe_role| {
            const role = maybe_role orelse continue;

            const role_info = role_comp.role_map.get(role.role_id) orelse {
                log.warn("role {} not found in role_map, skipping", .{role.role_id});
                continue;
            };
            const weapon_info = weapon_comp.weapon_map.get(role_info.weapon) orelse {
                log.warn("weapon {} not found for formation role {}, skipping", .{ role_info.weapon, role.role_id });
                continue;
            };
            var dress_list: std.ArrayList(i32) = .empty;
            defer dress_list.deinit(alloc.arena);
            for (role_info.ornaments) |ornament| {
                try dress_list.append(alloc.arena, ornament.ornament_id);
            }

            if (role.entity_id != -1) {
                if (query.byNetId(role.entity_id)) |comps| {
                    const attribute_comp = comps[1];
                    try role_infos.append(alloc.arena, pb.FormationRoleInfo{
                        .roleId = role.role_id,
                        .MaxHp = attribute_comp.attributes[@intFromEnum(pb.EAttributeType.LifeMax)].current,
                        .CurHp = attribute_comp.attributes[@intFromEnum(pb.EAttributeType.Life)].current,
                        .Level = attribute_comp.attributes[@intFromEnum(pb.EAttributeType.Lv)].current,
                        .RoleSkinId = role_info.role_skin_id,
                        .WeaponBreachLevel = weapon_info.breach,
                        .WeaponId = weapon_info.id,
                        .WeaponSkinId = role_info.weapon_skin_id,
                        .DressList = dress_list,
                    });
                    continue;
                }
            }

            try role_infos.append(alloc.arena, pb.FormationRoleInfo{
                .roleId = role.role_id,
                .MaxHp = role_info.base_prop[@intFromEnum(pb.EAttributeType.LifeMax)],
                .CurHp = role_info.base_prop[@intFromEnum(pb.EAttributeType.Life)],
                .Level = role_info.level,
                .SkillBranchId = role_info.skill_branch,
                .RoleSkinId = role_info.role_skin_id,
                .WeaponBreachLevel = weapon_info.breach,
                .WeaponId = weapon_info.id,
                .WeaponSkinId = role_info.weapon_skin_id,
                .DressList = dress_list,
            });
        }

        try formations.append(alloc.arena, pb.FightFormationNotifyInfo{
            .FormationId = id,
            .Name = formation.name orelse "",
            .CurRole = formation.cur_role,
            .RoleInfos = role_infos,
            .IsCurrent = scene.formation_info.cur_formation == i - 1,
        });
    }

    try update_formation_notify.PlayersFormations.append(alloc.arena, pb.PlayerFightFormations{
        .Formations = formations,
        .PlayerId = main_scene_player.id,
    });

    for (update_formation_notify.PlayersFormations.items) |pf| {
        log.debug("Player {} formations:", .{pf.PlayerId});
        for (pf.Formations.items) |f| {
            log.debug(
                "  Formation {} cur={} roles={any}, is_current {}",
                .{ f.FormationId, f.CurRole, f.RoleInfos.items, f.IsCurrent },
            );
        }
    }

    try conn.push(alloc.gpa, io, update_formation_notify);
}

pub fn afterSceneJoin(
    event: EventQueue.Dequeue(.after_scene_join),
    events: *EventQueue,
    scene: *Scene,
    conn: *Connection,
    fs: *FileSystem,
    assets: *const Assets,
    io: Io,
    player_id: PlayerID,
    alloc: mem.Alloc,
) !void {
    try conn.push(alloc.gpa, io, pb.AfterJoinSceneNotify{});
    try conn.push(alloc.gpa, io, pb.SwitchBattleModeNotify{});
    try notifyTransportRoadways(fs, alloc, scene, conn, assets, io);
    try notifyInfrastructureRoadData(alloc, conn, assets, io);

    const rtc: Io.Clock = .real;
    const monotonic_clock: Io.Clock = .awake;
    const now_ms = rtc.now(io).toMilliseconds();
    const monotonic_now = monotonic_clock.now(io).toMilliseconds();
    scene.scene_time.reset(now_ms, monotonic_now);
    try scene.initFsmRuntimes(alloc.gpa, monotonic_now);
    try conn.push(alloc.gpa, io, pb.TimeCheckNotify{
        .ClientTime = 0,
        .ServerTime = now_ms,
        .ServerCombatTime = now_ms,
        .ServerStopTime = now_ms,
        .ServerFlowTimestamp = scene.scene_time.currentFlowTimestamp(monotonic_now),
    });
    try events.enqueue(.update_formations, .{});

    var formation_attrs: std.ArrayList(pb.FormationAttr) = .empty;
    try formation_attrs.appendSlice(alloc.arena, &.{
        .{ .AttrId = 1, .Ratio = 2400, .BaseMaxValue = 24000, .MaxValue = 24000, .CurrentValue = 22000 },
        .{ .AttrId = 10, .Ratio = 2400, .BaseMaxValue = 7000, .MaxValue = 15000, .CurrentValue = 7000 },
        .{ .AttrId = 14, .Ratio = 0, .BaseMaxValue = 10000, .MaxValue = 10000, .CurrentValue = 10000 },
    });
    const formation_attr_notify: pb.FormationAttrNotify = .{
        .Duration = 1534854458,
        .FormationAttrs = formation_attrs,
    };
    try conn.push(alloc.gpa, io, formation_attr_notify);

    const uid_str = try std.fmt.allocPrint(alloc.gpa, "{d}", .{player_id.id});
    defer alloc.gpa.free(uid_str);

    const watermark_js = try std.mem.replaceOwned(u8, alloc.gpa, uid_watermark_patch, "{PLR_UID}", uid_str);
    defer alloc.gpa.free(watermark_js);
    try conn.push(alloc.gpa, io, pb.JSPatchNotify{ .Content = watermark_js });

    for (join_scene_patches) |content| {
        try conn.push(alloc.gpa, io, pb.JSPatchNotify{ .Content = content });
    }

    // shitty solution for a shitty problem...
    if (event.data.pending_flow) |flow| {
        try conn.push(alloc.gpa, io, pb.FlowStartNotify{
            .FlowIncId = flow.inc_id,
            .FlowListName = flow.namespace,
            .FlowId = flow.id,
            .StateId = flow.state,
        });
    }
}
