const Scene = @This();
const std = @import("std");
const builtin = @import("builtin");
const pb = @import("proto").pb;
const Assets = @import("../data/Assets.zig");
const FileSystem = @import("common").FileSystem;
const SceneInstance = @import("../fs/SceneInstance.zig");
const FormationInfo = @import("../fs/FormationInfo.zig");
const ExploreToolsInfo = @import("../fs/ExploreToolsInfo.zig");
const file_util = @import("../fs/file_util.zig");
const comp_util = @import("component/comp_util.zig");
const EntityComponentStorage = @import("component/entity/EntityComponentStorage.zig");
const PlayerSceneComponent = @import("component/player/PlayerSceneComponent.zig");
const FsmWakeScheduler = @import("schedulers/FsmWakeScheduler.zig");
const incr = @import("../fs/incr.zig");

const Allocator = std.mem.Allocator;

player_id: i32,
instance_id: i32,
instance: SceneInstance,
formation_info: FormationInfo,
explore_tools_info: ExploreToolsInfo,
entities: std.MultiArrayList(EntityComponentStorage) = .empty,
net_id_map: std.array_hash_map.Auto(i64, usize) = .empty,
scene_time: TimeInfo = .{},
active_battle_entities: std.AutoHashMapUnmanaged(i64, void) = .empty,
fsm_hate_states: std.AutoHashMapUnmanaged(i64, bool) = .empty,
combine_relations: std.AutoHashMapUnmanaged(i64, CombineRelation) = .empty,
pending_combine_detaches: std.ArrayListUnmanaged(CombineDetach) = .empty,
debug_spawn_routes: std.AutoHashMapUnmanaged(i64, DebugSpawnRoute) = .empty,
debug_spawn_route_owners: std.AutoHashMapUnmanaged(i64, i64) = .empty,
fsm_wakes: FsmWakeScheduler = .{},
pending_entity_cleanup: std.ArrayList(i64) = .empty,
player_in_battle: bool = false,
battle_state_notified: bool = false,
battle_state_dirty: bool = false,

pub const DebugSpawnRoute = struct {
    source_map_id: i32,
    repeat_boss: bool,
    owner_count: usize,

    pub fn matches(route: DebugSpawnRoute, source_map_id: i32, repeat_boss: bool) bool {
        return route.source_map_id == source_map_id and route.repeat_boss == repeat_boss;
    }
};

pub const CombineRelation = struct {
    target_entity_id: i64,
    part_index: i32,
    position: pb.Vector,
    rotation: pb.Rotator,

    pub fn matches(relation: CombineRelation, other: CombineRelation) bool {
        return relation.target_entity_id == other.target_entity_id and
            relation.part_index == other.part_index and
            std.meta.eql(relation.position, other.position) and
            std.meta.eql(relation.rotation, other.rotation);
    }
};

pub const CombineDetach = struct {
    combine_entity_id: i64,
    target_entity_id: i64,
};

pub const CombineRegisterResult = enum {
    added,
    existing,
};

pub const TimeInfo = @import("SceneTime.zig");

pub const Entity = struct {
    pub const ConfigComponent = @import("component/entity/ConfigComponent.zig");
    pub const PositionComponent = @import("component/entity/PositionComponent.zig");
    pub const PlayerIDComponent = @import("component/entity/PlayerIDComponent.zig");
    pub const VisibleMarker = @import("component/entity/VisibleMarker.zig");
    pub const ActorVisibleMarker = @import("component/entity/ActorVisibleMarker.zig");
    pub const DirectControlMarker = @import("component/entity/DirectControlMarker.zig");
    pub const AttributeComponent = @import("component/entity/AttributeComponent.zig");
    pub const TagComponent = @import("component/entity/TagComponent.zig");
    pub const PartComponent = @import("component/entity/PartComponent.zig");
    pub const FightBuffComponent = @import("component/entity/FightBuffComponent.zig");
    pub const CharacterAttachComponent = @import("component/entity/CharacterAttachComponent.zig");
    pub const ConcomitantComponent = @import("component/entity/ConcomitantComponent.zig");
    pub const EquipComponent = @import("component/entity/EquipComponent.zig");
    pub const FollowerComponent = @import("component/entity/FollowerComponent.zig");
    pub const VehicleComponent = @import("component/entity/VehicleComponent.zig");
    pub const NpcDriveVehicleComponent = @import("component/entity/NpcDriveVehicleComponent.zig");
    pub const MotorOutlookComponent = @import("component/entity/MotorOutlookComponent.zig");
    pub const MotorDaCtxComponent = @import("component/entity/MotorDaCtxComponent.zig");
    pub const LogicStateComponent = @import("component/entity/LogicStateComponent.zig");
    pub const MonsterAiComponent = @import("component/entity/MonsterAiComponent.zig");
    pub const PassiveGaSkillComponent = @import("component/entity/PassiveGaSkillComponent.zig");
    pub const PlayerBattleBinder = @import("component/entity/PlayerBattleBinder.zig");
    pub const SummonerComponent = @import("component/entity/SummonerComponent.zig");
    pub const FollowShooterComponent = @import("component/entity/FollowShooterComponent.zig");
    pub const FollowEntityComponent = @import("component/entity/FollowEntityComponent.zig");
    pub const FsmComponent = @import("component/entity/FsmComponent.zig");
    pub const VisionSkillComponent = @import("component/entity/VisionSkillComponent.zig");
    pub const BaseSkinComponent = @import("component/entity/BaseSkinComponent.zig");
    pub const WeaponSkinComponent = @import("component/entity/WeaponSkinComponent.zig");
    pub const OrnamentComponent = @import("component/entity/OrnamentComponent.zig");
    pub const CalabashSkinComponent = @import("component/entity/CalabashSkinComponent.zig");
    pub const StateTagComponent = @import("component/entity/StateTagComponent.zig");

    index: usize,
    net_id: i64,
};

pub fn Query(comptime types: []const type) type {
    return struct {
        const Q = @This();
        pub const scene_query_types = types;
        pub const Item = @Tuple(types);

        iterator: Iterator,

        pub fn byNetId(query: Q, net_id: i64) ?Item {
            inline for (types) |ty| {
                if (ty == Entity) break;
            } else @compileError("can't extract components by net_id when the identifier is not queried");

            if (query.iterator.net_id_map) |map| {
                const index = map.get(net_id) orelse return null;
                var it = query.iterator;
                it.index = index;
                return it.peekCurrent(it.entities.slice());
            }

            var it = query.iterator;
            while (it.next()) |item| {
                inline for (types, 0..) |ty, i| {
                    if (ty == Entity and item[i].net_id == net_id) return item;
                }
            } else return null;
        }

        pub fn byEntityHandle(query: Q, entity: Entity) ?Item {
            var it = query.iterator;
            it.index = entity.index;

            return it.peekCurrent(it.entities.slice());
        }

        pub const Iterator = struct {
            entities: *std.MultiArrayList(EntityComponentStorage),
            net_id_map: ?*const std.array_hash_map.Auto(i64, usize) = null,
            index: usize = 0,

            pub fn next(it: *Iterator) ?Item {
                const slice = it.entities.slice();
                while (it.index < it.entities.len) : (it.index += 1) {
                    if (it.peekCurrent(slice)) |item| {
                        it.index += 1;
                        return item;
                    }
                }

                return null;
            }

            fn peekCurrent(it: *Iterator, slice: std.MultiArrayList(EntityComponentStorage).Slice) ?Item {
                @setEvalBranchQuota(2_000);
                var item: Item = undefined;

                inline for (types, 0..) |Component, i| {
                    if (Component == Entity) {
                        item[i] = .{
                            .index = it.index,
                            .net_id = slice.items(.entity_id)[it.index].net_id,
                        };

                        continue;
                    }

                    const index = comptime EntityComponentStorage.fieldIndexForType(Component);
                    const items = slice.items(@enumFromInt(index));
                    const requested_optional = comptime std.meta.activeTag(@typeInfo(Component)) == .optional;
                    const is_component_optional = comptime EntityComponentStorage.isComponentOptional(Component);

                    if (requested_optional and is_component_optional) {
                        item[i] = if (items[it.index]) |*comp| comp else null;
                    } else if (is_component_optional) {
                        // if the request is non-optional and component is null, skip this entity right away
                        item[i] = if (items[it.index]) |*comp| comp else return null;
                    } else {
                        item[i] = &items[it.index];
                    }
                }

                return item;
            }
        };
    };
}

pub fn clear_entities(scene: *Scene, arena: *std.heap.ArenaAllocator, fs: *FileSystem) !void {
    const entity_dir = try std.fmt.allocPrint(
        arena.allocator(),
        "player/{d}/scene/{d}/entity",
        .{ scene.player_id, scene.instance_id },
    );

    try fs.deleteTree(entity_dir);
}

pub fn init(
    gpa: Allocator,
    fs: *FileSystem,
    player_id: i32,
    instance_id: i32,
) !Scene {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var instance: ?SceneInstance = try file_util.loadOrCreateZon(
        SceneInstance,
        gpa,
        arena.allocator(),
        fs,
        "player/{d}/scene/{d}/instance",
        .{ player_id, instance_id },
    );
    errdefer if (instance) |*value| value.deinit(gpa);
    instance.?.buff_handle = 0;

    var formation_info: ?FormationInfo = try file_util.loadOrCreateZon(
        FormationInfo,
        gpa,
        arena.allocator(),
        fs,
        "player/{d}/formation_info",
        .{player_id},
    );
    errdefer if (formation_info) |*value| value.deinit(gpa);

    var explore_tools_info: ?ExploreToolsInfo = try file_util.loadOrCreateZon(
        ExploreToolsInfo,
        gpa,
        arena.allocator(),
        fs,
        "player/{d}/explore_tools_info",
        .{player_id},
    );
    errdefer if (explore_tools_info) |*value| value.deinit(gpa);

    var scene: Scene = .{
        .player_id = player_id,
        .instance_id = instance_id,
        .instance = instance.?,
        .formation_info = formation_info.?,
        .explore_tools_info = explore_tools_info.?,
    };
    instance = null;
    formation_info = null;
    explore_tools_info = null;

    // Ownership has moved to scene. Initialization must not remove persisted
    // entity files: the caller may still have an active scene using this directory.
    // Entity-directory cleanup is deferred until the replacement scene commits.
    errdefer scene.deinitMemory(gpa);

    return scene;
}

pub fn deinitMemory(scene: *Scene, gpa: Allocator) void {
    scene.instance.deinit(gpa);
    scene.formation_info.deinit(gpa);
    scene.explore_tools_info.deinit(gpa);

    for (0..scene.entities.len) |i| {
        var entity = scene.entities.get(i);
        entity.deinit(gpa);
    }

    scene.entities.deinit(gpa);
    scene.net_id_map.deinit(gpa);
    scene.active_battle_entities.deinit(gpa);
    scene.fsm_hate_states.deinit(gpa);
    scene.combine_relations.deinit(gpa);
    scene.pending_combine_detaches.deinit(gpa);
    scene.debug_spawn_routes.deinit(gpa);
    scene.debug_spawn_route_owners.deinit(gpa);
    scene.fsm_wakes.deinit(gpa);
    scene.pending_entity_cleanup.deinit(gpa);
}

pub fn deinit(scene: *Scene, gpa: Allocator, fs: *FileSystem) void {
    scene.deinitMemory(gpa);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    scene.clear_entities(&arena, fs) catch return;
}

pub fn spawn(scene: *Scene, gpa: Allocator, fs: *FileSystem, components: anytype) !Entity {
    return try spawnWithOptionalNetId(scene, gpa, fs, components, null);
}

pub fn spawnWithNetId(scene: *Scene, gpa: Allocator, fs: *FileSystem, net_id: i64, components: anytype) !Entity {
    // Validation is performed inside spawnWithOptionalNetId after its
    // component-storage rollback handler is installed. This gives callers a
    // consistent ownership contract even when the requested ID is rejected.
    return try spawnWithOptionalNetId(scene, gpa, fs, components, net_id);
}

pub fn initFsmRuntimes(scene: *Scene, gpa: Allocator, now_ms: i64) !void {
    const slice = scene.entities.slice();
    for (slice.items(.entity_id), slice.items(.fsm)) |entity_id, *optional_fsm| {
        if (optional_fsm.*) |*fsm| {
            try fsm.initRuntime(gpa, now_ms);
            try scene.fsm_wakes.markDirty(gpa, entity_id.net_id);
        }
    }
}

pub fn setFsmEncounterTarget(scene: *Scene, gpa: Allocator, fsm_entity_id: i64, target_entity_id: ?i64) !bool {
    const fsm_index = scene.net_id_map.get(fsm_entity_id) orelse return error.EntityNotFound;
    const fsm_slot = &scene.entities.items(.fsm)[fsm_index];
    const fsm = if (fsm_slot.*) |*component| component else return error.EntityFsmNotFound;

    const target = if (target_entity_id) |target_id| blk: {
        if (!scene.net_id_map.contains(target_id)) return error.TargetEntityNotFound;
        break :blk std.math.cast(i32, target_id) orelse return error.FsmBlackboardTargetOutOfRange;
    } else null;

    const changed = fsm.setEncounterTarget(target);
    if (changed) {
        _ = fsm.markDirty(Entity.FsmComponent.WakeReason.blackboard);
        try scene.fsm_wakes.markDirty(gpa, fsm_entity_id);
    }
    return changed;
}

pub fn markFsmDirty(scene: *Scene, gpa: Allocator, entity_id: i64, reason: Entity.FsmComponent.WakeMask) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    const fsm_slot = &scene.entities.items(.fsm)[index];
    const fsm = if (fsm_slot.*) |*component| component else return;
    if (fsm.markDirty(reason)) try scene.fsm_wakes.markDirty(gpa, entity_id);
}

pub fn updateFsmHateTarget(scene: *Scene, gpa: Allocator, entity_id: i64, has_target: bool) !bool {
    const index = scene.net_id_map.get(entity_id) orelse return false;
    const previous = scene.fsm_hate_states.get(entity_id);
    try scene.fsm_hate_states.put(gpa, entity_id, has_target);
    if (previous != null and previous.? == has_target) return false;

    const entity_changed = try scene.refreshFsmHateAtIndex(gpa, index, false);
    try scene.refreshSummonedFsmHate(gpa, entity_id);
    return entity_changed;
}

fn refreshFsmHateAtIndex(scene: *Scene, gpa: Allocator, index: usize, enqueue: bool) !bool {
    const fsm_slot = &scene.entities.items(.fsm)[index];
    const fsm = if (fsm_slot.*) |*component| component else return false;
    const entity_id = scene.entities.items(.entity_id)[index].net_id;
    var in_hate = scene.fsm_hate_states.get(entity_id) orelse false;

    if (in_hate) {
        if (scene.entities.items(.summoner)[index]) |summoner| {
            if (scene.net_id_map.contains(summoner.summoner_id)) {
                in_hate = scene.fsm_hate_states.get(summoner.summoner_id) orelse false;
            }
        }
    }

    if (!fsm.setInHate(in_hate)) return false;
    const should_wake = fsm.markDirty(Entity.FsmComponent.WakeReason.hate);
    if (enqueue and should_wake) try scene.fsm_wakes.markDirty(gpa, entity_id);
    return true;
}

fn refreshSummonedFsmHate(scene: *Scene, gpa: Allocator, summoner_id: i64) !void {
    const slice = scene.entities.slice();
    for (slice.items(.summoner), 0..) |optional_summoner, index| {
        const summoner = optional_summoner orelse continue;
        if (summoner.summoner_id != summoner_id) continue;
        _ = try scene.refreshFsmHateAtIndex(gpa, index, true);
    }
}

pub fn markFsmRootDirty(
    scene: *Scene,
    gpa: Allocator,
    entity_id: i64,
    fsm_id: i32,
    reason: Entity.FsmComponent.WakeMask,
) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    const fsm_slot = &scene.entities.items(.fsm)[index];
    const fsm = if (fsm_slot.*) |*component| component else return;
    if (fsm.markRootDirty(fsm_id, reason)) try scene.fsm_wakes.markDirty(gpa, entity_id);
}

pub fn queueFsmSync(scene: *Scene, gpa: Allocator, entity_id: i64) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    if (scene.entities.items(.fsm)[index] == null) return;
    try scene.fsm_wakes.markDirty(gpa, entity_id);
}

pub fn syncFsmDeadlines(
    scene: *Scene,
    gpa: Allocator,
    entity_id: i64,
    fsm: *Entity.FsmComponent,
) !void {
    for (fsm.runtime_nodes) |runtime| {
        if (runtime.next_timer_due_ms) |due_ms| {
            try scene.fsm_wakes.upsert(gpa, .{
                .entity_id = entity_id,
                .fsm_id = runtime.fsm_id,
                .kind = .root_timer,
                .due_ms = due_ms,
            });
        } else {
            scene.fsm_wakes.cancel(entity_id, runtime.fsm_id, .root_timer);
        }

        if (runtime.delayed_suicide_due_ms) |due_ms| {
            try scene.fsm_wakes.upsert(gpa, .{
                .entity_id = entity_id,
                .fsm_id = runtime.fsm_id,
                .kind = .delayed_suicide,
                .due_ms = due_ms,
            });
        } else {
            scene.fsm_wakes.cancel(entity_id, runtime.fsm_id, .delayed_suicide);
        }

        if (runtime.delayed_destroy_due_ms) |due_ms| {
            try scene.fsm_wakes.upsert(gpa, .{
                .entity_id = entity_id,
                .fsm_id = runtime.fsm_id,
                .kind = .delayed_destroy,
                .due_ms = due_ms,
            });
        } else {
            scene.fsm_wakes.cancel(entity_id, runtime.fsm_id, .delayed_destroy);
        }
    }

    if (fsm.pendingDeadline()) |due_ms| {
        try scene.fsm_wakes.upsert(gpa, .{
            .entity_id = entity_id,
            .kind = .pending_timeout,
            .due_ms = due_ms,
        });
    } else {
        scene.fsm_wakes.cancel(entity_id, 0, .pending_timeout);
    }

    if (fsm.paralysis_active and fsm.paralysis_next_ms != null) {
        try scene.fsm_wakes.upsert(gpa, .{
            .entity_id = entity_id,
            .kind = .paralysis,
            .due_ms = fsm.paralysis_next_ms.?,
        });
    } else {
        scene.fsm_wakes.cancel(entity_id, 0, .paralysis);
    }
}

pub fn hateTargetsFormation(scene: *const Scene, hate_list: []const pb.AiHateEntity) bool {
    const formation_index = std.math.cast(usize, scene.formation_info.cur_formation) orelse return false;
    if (formation_index >= scene.formation_info.formations.len) return false;
    const formation = scene.formation_info.formations[formation_index];

    for (hate_list) |hate| {
        if (hate.HatredValue < 1) continue;
        for (formation.roles) |maybe_role| {
            const role = maybe_role orelse continue;
            if (role.entity_id == hate.EntityId) return true;
        }
    }
    return false;
}

pub fn setBattleEntityActive(scene: *Scene, gpa: Allocator, entity_id: i64, active: bool) !void {
    if (active) {
        try scene.active_battle_entities.put(gpa, entity_id, {});
    } else {
        _ = scene.active_battle_entities.remove(entity_id);
    }
    scene.updateBattleState();
}

pub fn updateBattleEntityFromHate(
    scene: *Scene,
    gpa: Allocator,
    entity_id: i64,
    hate_list: []const pb.AiHateEntity,
) !void {
    try scene.setBattleEntityActive(gpa, entity_id, scene.hateTargetsFormation(hate_list));
}

pub fn forceBattleState(scene: *Scene, mode: bool) void {
    scene.active_battle_entities.clearRetainingCapacity();
    scene.player_in_battle = mode;
    scene.battle_state_dirty = scene.player_in_battle != scene.battle_state_notified;
}

pub fn combineRelation(scene: *const Scene, combine_entity_id: i64) ?CombineRelation {
    return scene.combine_relations.get(combine_entity_id);
}

pub fn registerCombineRelation(
    scene: *Scene,
    gpa: Allocator,
    combine_entity_id: i64,
    relation: CombineRelation,
) !CombineRegisterResult {
    if (scene.combine_relations.get(combine_entity_id)) |existing| {
        if (existing.matches(relation)) return .existing;
        return error.CombineRelationConflict;
    }

    try scene.combine_relations.put(gpa, combine_entity_id, relation);
    return .added;
}

pub fn detachCombineRelation(
    scene: *Scene,
    combine_entity_id: i64,
    target_entity_id: i64,
) ?CombineRelation {
    const relation = scene.combine_relations.get(combine_entity_id) orelse return null;
    if (relation.target_entity_id != target_entity_id) return null;
    _ = scene.combine_relations.remove(combine_entity_id);
    return relation;
}

pub fn removeCombineRelationsForEntity(scene: *Scene, gpa: Allocator, entity_id: i64) !void {
    var affected: std.ArrayList(i64) = .empty;
    defer affected.deinit(gpa);

    var detach_count: usize = 0;
    var iterator = scene.combine_relations.iterator();
    while (iterator.next()) |entry| {
        if (entry.key_ptr.* != entity_id and entry.value_ptr.target_entity_id != entity_id) continue;
        try affected.append(gpa, entry.key_ptr.*);
        if (entry.value_ptr.target_entity_id == entity_id and entry.key_ptr.* != entity_id) detach_count += 1;
    }

    try scene.pending_combine_detaches.ensureUnusedCapacity(gpa, detach_count);
    for (affected.items) |combine_entity_id| {
        const relation = scene.combine_relations.get(combine_entity_id) orelse continue;
        _ = scene.combine_relations.remove(combine_entity_id);
        if (relation.target_entity_id == entity_id and combine_entity_id != entity_id) {
            scene.pending_combine_detaches.appendAssumeCapacity(.{
                .combine_entity_id = combine_entity_id,
                .target_entity_id = relation.target_entity_id,
            });
        }
    }
}

pub fn pendingCombineDetaches(scene: *const Scene) []const CombineDetach {
    return scene.pending_combine_detaches.items;
}

pub fn clearPendingCombineDetaches(scene: *Scene) void {
    scene.pending_combine_detaches.clearRetainingCapacity();
}

pub fn pendingUpdateWakeDelayMs(scene: *const Scene) ?i64 {
    return pendingUpdateWakeDelay(scene.battle_state_dirty, scene.pending_combine_detaches.items.len);
}

fn pendingUpdateWakeDelay(battle_state_dirty: bool, pending_detach_count: usize) ?i64 {
    return if (battle_state_dirty or pending_detach_count != 0) 0 else null;
}

pub fn signalFsmDissolveCombine(scene: *Scene, gpa: Allocator, entity_id: i64) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    const fsm_slot = &scene.entities.items(.fsm)[index];
    if (fsm_slot.*) |*fsm| {
        fsm.signalDissolveCombine();
        _ = fsm.markDirty(Entity.FsmComponent.WakeReason.dissolve);
        try scene.fsm_wakes.markDirty(gpa, entity_id);
    }
}

pub fn noteFsmSkillStart(scene: *Scene, gpa: Allocator, entity_id: i64, skill_id: i32, now_ms: i64) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    const fsm_slot = &scene.entities.items(.fsm)[index];
    if (fsm_slot.*) |*fsm| {
        try fsm.initRuntime(gpa, now_ms);
        fsm.noteSkillStart(skill_id);
    }
}

pub fn signalFsmSkillEnd(scene: *Scene, gpa: Allocator, entity_id: i64, skill_id: i32, now_ms: i64) !void {
    const index = scene.net_id_map.get(entity_id) orelse return;
    const fsm_slot = &scene.entities.items(.fsm)[index];
    if (fsm_slot.*) |*fsm| {
        try fsm.initRuntime(gpa, now_ms);
        if (fsm.signalSkillEnd(skill_id)) try scene.fsm_wakes.markDirty(gpa, entity_id);
    }
}

pub fn removeCombineNotify(detach: CombineDetach) pb.CombatReceiveData {
    return .{ .Message = .{ .CombatNotifyData = .{
        .CombatCommon = .{ .EntityId = detach.combine_entity_id },
        .Message = .{ .RemoveCombineRelationNotify = .{
            .CombineEntity = detach.combine_entity_id,
            .TargetEntity = detach.target_entity_id,
        } },
    } } };
}

pub fn debugSpawnRoute(scene: *const Scene, config_id: i64) ?DebugSpawnRoute {
    return scene.debug_spawn_routes.get(config_id);
}

pub fn registerDebugSpawnRoute(
    scene: *Scene,
    gpa: Allocator,
    net_id: i64,
    config_id: i64,
    source_map_id: i32,
    repeat_boss: bool,
) !void {
    if (scene.debug_spawn_route_owners.contains(net_id)) return error.DebugSpawnRouteOwnerExists;

    if (scene.debug_spawn_routes.getPtr(config_id)) |route| {
        if (!route.matches(source_map_id, repeat_boss)) return error.DebugSpawnRouteConflict;
        try scene.debug_spawn_route_owners.put(gpa, net_id, config_id);
        route.owner_count += 1;
        return;
    }

    try scene.debug_spawn_routes.put(gpa, config_id, .{
        .source_map_id = source_map_id,
        .repeat_boss = repeat_boss,
        .owner_count = 1,
    });
    errdefer _ = scene.debug_spawn_routes.remove(config_id);
    try scene.debug_spawn_route_owners.put(gpa, net_id, config_id);
}

pub fn unregisterDebugSpawnRoute(scene: *Scene, net_id: i64) void {
    const config_id = scene.debug_spawn_route_owners.get(net_id) orelse return;
    _ = scene.debug_spawn_route_owners.remove(net_id);

    const route = scene.debug_spawn_routes.getPtr(config_id) orelse return;
    if (route.owner_count > 1) {
        route.owner_count -= 1;
    } else {
        _ = scene.debug_spawn_routes.remove(config_id);
    }
}

pub fn appendBattleStateNotify(
    scene: *Scene,
    arena: Allocator,
    data: *std.ArrayList(pb.CombatReceiveData),
) !bool {
    if (!scene.battle_state_dirty) return false;

    try data.append(arena, .{ .Message = .{
        .CombatNotifyData = .{
            .CombatCommon = .{ .EntityId = scene.currentRoleEntityId() },
            .Message = .{
                .PlayerBattleStateChangeNotify = .{
                    .PlayerId = scene.player_id,
                    .InBattle = scene.player_in_battle,
                },
            },
        },
    } });
    scene.battle_state_notified = scene.player_in_battle;
    scene.battle_state_dirty = false;
    return true;
}

fn currentRoleEntityId(scene: *const Scene) i64 {
    const formation_index = std.math.cast(usize, scene.formation_info.cur_formation) orelse return -1;
    if (formation_index >= scene.formation_info.formations.len) return -1;
    const formation = scene.formation_info.formations[formation_index];
    for (formation.roles) |maybe_role| {
        const role = maybe_role orelse continue;
        if (role.role_id == formation.cur_role) return role.entity_id;
    }
    return -1;
}

fn updateBattleState(scene: *Scene) void {
    scene.player_in_battle = scene.active_battle_entities.count() != 0;
    scene.battle_state_dirty = scene.player_in_battle != scene.battle_state_notified;
}

test "scene pending updates wake only for pending work" {
    try std.testing.expect(pendingUpdateWakeDelay(false, 0) == null);
    try std.testing.expectEqual(@as(?i64, 0), pendingUpdateWakeDelay(true, 0));
    try std.testing.expectEqual(@as(?i64, 0), pendingUpdateWakeDelay(false, 1));
    try std.testing.expectEqual(@as(?i64, 0), pendingUpdateWakeDelay(true, 1));
}

fn registerEntityId(
    map: *std.array_hash_map.Auto(i64, usize),
    gpa: Allocator,
    net_id: i64,
    entity_index: usize,
) !void {
    if (map.contains(net_id)) return error.EntityIdAlreadyExists;
    try map.put(gpa, net_id, entity_index);
}

test "entity ID registration never replaces an existing entity index" {
    const allocator = std.testing.allocator;
    var map: std.array_hash_map.Auto(i64, usize) = .empty;
    defer map.deinit(allocator);

    try registerEntityId(&map, allocator, 77, 3);
    try std.testing.expectError(error.EntityIdAlreadyExists, registerEntityId(&map, allocator, 77, 9));
    try std.testing.expectEqual(@as(usize, 3), map.get(77).?);
    try registerEntityId(&map, allocator, 78, 4);
    try std.testing.expectEqual(@as(usize, 4), map.get(78).?);
}

fn spawnWithOptionalNetId(scene: *Scene, gpa: Allocator, fs: *FileSystem, components: anytype, requested_net_id: ?i64) !Entity {
    const log = std.log.scoped(.entity_spawn);
    var storage: EntityComponentStorage = undefined;
    var storage_initialized = false;

    inline for (comptime std.meta.fields(EntityComponentStorage)) |storage_field| {
        if (comptime std.mem.eql(u8, storage_field.name, "entity_id")) continue;

        const is_optional = comptime std.meta.activeTag(@typeInfo(storage_field.type)) == .optional;
        inline for (comptime std.meta.fields(@TypeOf(components)), 0..) |param_field, i| {
            if ((!is_optional and param_field.type == storage_field.type) or
                (is_optional and (param_field.type == storage_field.type or ?param_field.type == storage_field.type)))
            {
                @field(storage, storage_field.name) = components[i];
                break;
            }
        } else if (!is_optional) {
            log.err("missing required component '" ++ @typeName(storage_field.type) ++ "'", .{});
            return error.MissingRequiredComponent;
        } else {
            @field(storage, storage_field.name) = null;
        }
    }
    storage_initialized = true;

    var id: i64 = 0;
    var id_registered = false;
    var entity_appended = false;
    var rollback_plan: EntityRemovalPlan = .{};
    var rollback_plan_prepared = false;
    errdefer {
        if (entity_appended) {
            // The removal plan and all bookkeeping capacity were prepared
            // before insertion. Rollback therefore does not need to allocate
            // after the entity has become visible in the live scene.
            const delete_error: ?anyerror = blk: {
                delete(fs, scene.player_id, scene.instance_id, id) catch |err| break :blk err;
                break :blk null;
            };
            if (scene.net_id_map.get(id)) |index| {
                scene.removeEntityState(gpa, index, id, &rollback_plan);
                if (delete_error) |err| {
                    scene.pending_entity_cleanup.appendAssumeCapacity(id);
                    log.err(
                        "failed to delete partially-created entity {d}; deferred cleanup queued: {t}",
                        .{ id, err },
                    );
                }
            } else {
                log.err("spawned entity {d} disappeared before rollback", .{id});
                if (delete_error) |err| {
                    log.err("failed to delete partially-created entity {d}: {t}", .{ id, err });
                }
            }
        } else {
            if (id_registered) _ = scene.net_id_map.swapRemove(id);
            if (storage_initialized) storage.deinit(gpa);
        }
        if (rollback_plan_prepared) rollback_plan.deinit(gpa);
    }

    if (requested_net_id) |net_id| {
        if (net_id <= 0) return error.InvalidEntityId;
        if (scene.net_id_map.contains(net_id)) return error.EntityIdAlreadyExists;
    }

    // Reserve enough deferred-cleanup slots for this entity and every
    // entity already in the scene. A later transaction rollback may need to
    // retire several newly-created parents and children while memory is tight.
    try scene.pending_entity_cleanup.ensureUnusedCapacity(gpa, scene.entities.len + 1);

    id = requested_net_id orelse try scene.nextEntityId(fs, gpa);
    // A stale or externally modified counter must never replace an entity
    // already present in this scene. In particular, rollback must not remove
    // another entity's map entry when insertion of a colliding ID is rejected.
    if (scene.net_id_map.contains(id)) return error.EntityIdAlreadyExists;
    if (requested_net_id != null) {
        const next_id = std.math.add(i64, id, 1) catch return error.EntityIdExhausted;
        try scene.ensureNextEntityIdAtLeast(fs, gpa, next_id);
    }

    rollback_plan = try scene.prepareEntityRemoval(gpa, id);
    rollback_plan_prepared = true;
    // One slot is consumed by insertion; keep another available for the
    // swap-remove index repair performed by the rollback path.
    try scene.net_id_map.ensureUnusedCapacity(gpa, 2);
    // Reserve enough detach capacity for any relation already registered in
    // the scene; rollbackSpawn can then retire this entity without growing the
    // scene-owned queue while handling a later allocation failure.
    try scene.pending_combine_detaches.ensureUnusedCapacity(gpa, scene.combine_relations.count());
    // Both spawn-time relationship refresh and rollback-time reference cleanup
    // may dirty existing FSMs. Reserve for both passes, plus the new entity.
    const rollback_fsm_capacity = std.math.mul(usize, scene.entities.len + 1, 2) catch
        return error.EntityRollbackCapacityOverflow;
    try scene.fsm_wakes.ensureDirtyCapacity(gpa, rollback_fsm_capacity);

    storage.entity_id = .{ .net_id = id };
    if (storage.motor_da_ctx) |*comp| {
        if (comp.context_id == 0) comp.context_id = id;
    }
    if (storage.fsm) |*fsm| {
        try fsm.initRuntime(gpa, std.Io.Clock.awake.now(fs.io).toMilliseconds());
    }

    try registerEntityId(&scene.net_id_map, gpa, id, scene.entities.len);
    id_registered = true;
    try scene.entities.append(gpa, storage);
    entity_appended = true;
    _ = try scene.refreshFsmHateAtIndex(gpa, scene.entities.len - 1, false);
    try scene.refreshSummonedFsmHate(gpa, id);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try storage.save(arena.allocator(), fs, scene.player_id, scene.instance_id);

    if (storage.fsm != null) try scene.fsm_wakes.markDirty(gpa, id);

    return .{ .index = scene.entities.len - 1, .net_id = id };
}

pub fn delete(
    fs: *FileSystem,
    player_id: i32,
    scene_id: i32,
    net_id: i64,
) !void {
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(
        path_buf[0..],
        "player/{d}/scene/{d}/entity/{d}",
        .{ player_id, scene_id, net_id },
    );
    try fs.deleteTree(path);
}

pub const EntityRemovalPlan = struct {
    affected_combine_ids: std.ArrayList(i64) = .empty,
    detach_count: usize = 0,

    fn deinit(plan: *EntityRemovalPlan, gpa: Allocator) void {
        plan.affected_combine_ids.deinit(gpa);
    }
};

pub fn remove(scene: *Scene, gpa: Allocator, fs: *FileSystem, net_id: i64) !void {
    const index = scene.net_id_map.get(net_id) orelse return;
    var plan = try scene.prepareEntityRemoval(gpa, net_id);
    defer plan.deinit(gpa);

    // All memory needed by the in-memory removal is reserved before the
    // entity directory is deleted. A preparation failure leaves disk and
    // memory untouched; after deletion, committing the plan cannot allocate.
    try delete(fs, scene.player_id, scene.instance_id, net_id);
    scene.removeEntityState(gpa, index, net_id, &plan);
}

pub fn rollbackSpawn(scene: *Scene, gpa: Allocator, fs: *FileSystem, net_id: i64) !void {
    const index = scene.net_id_map.get(net_id) orelse return;
    // Rollback is commonly entered while handling an allocation failure.
    // Keep the temporary relation snapshot outside the caller's allocator so
    // that cleanup has a better chance of completing under memory pressure.
    var plan = try scene.prepareEntityRemovalWithPlanAllocator(
        gpa,
        std.heap.page_allocator,
        net_id,
    );
    defer plan.deinit(std.heap.page_allocator);
    try scene.pending_entity_cleanup.ensureUnusedCapacity(gpa, 1);

    const delete_error: ?anyerror = blk: {
        delete(fs, scene.player_id, scene.instance_id, net_id) catch |err| break :blk err;
        break :blk null;
    };

    scene.removeEntityState(gpa, index, net_id, &plan);
    if (delete_error) |err| {
        // The spawned entity is no longer part of the live scene, but its
        // directory may survive a partial/failed delete. Keep a retry record
        // so a later successful scene save can finish the cleanup.
        scene.pending_entity_cleanup.appendAssumeCapacity(net_id);
        scene.retryPendingEntityCleanup(fs);
        if (std.mem.indexOfScalar(i64, scene.pending_entity_cleanup.items, net_id) != null) {
            return err;
        }
        // The immediate retry completed the cleanup; treat rollback as
        // successful even though the first directory deletion was transiently
        // rejected.
    }
}

pub const EntityFileSnapshot = struct {
    path: []const u8,
    content: []const u8,
};

pub const RemoveManyResult = enum {
    removed,
    deferred_cleanup,
};

const EntityBatchFileContext = struct {
    fs: *FileSystem,
    player_id: i32,
    instance_id: i32,
};

fn deleteEntityDirectoryForBatch(context: EntityBatchFileContext, entity_id: i64) !void {
    try delete(context.fs, context.player_id, context.instance_id, entity_id);
}

fn restoreEntityFileForBatch(context: EntityBatchFileContext, snapshot: EntityFileSnapshot) !void {
    try context.fs.writeFile(snapshot.path, snapshot.content);
}

const EntityBatchDeleteOutcome = struct {
    failed_entity_id: ?i64 = null,
    delete_error: ?anyerror = null,
    restore_failed: bool = false,
};

fn executeEntityBatchDeletes(
    context: anytype,
    entity_ids: []const i64,
    snapshots: []const EntityFileSnapshot,
    delete_fn: anytype,
    restore_fn: anytype,
) EntityBatchDeleteOutcome {
    for (entity_ids) |entity_id| {
        delete_fn(context, entity_id) catch |delete_err| {
            var outcome: EntityBatchDeleteOutcome = .{
                .failed_entity_id = entity_id,
                .delete_error = delete_err,
            };
            for (snapshots) |snapshot| {
                restore_fn(context, snapshot) catch {
                    outcome.restore_failed = true;
                };
            }
            return outcome;
        };
    }
    return .{};
}

const EntityBatchDeleteTestContext = struct {
    allocator: Allocator,
    fail_delete_id: ?i64 = null,
    fail_restore_path: ?[]const u8 = null,
    deleted_ids: std.ArrayList(i64) = .empty,
    restored_paths: std.ArrayList([]const u8) = .empty,

    fn deinit(context: *EntityBatchDeleteTestContext) void {
        context.deleted_ids.deinit(context.allocator);
        context.restored_paths.deinit(context.allocator);
    }
};

fn testDeleteEntityDirectory(context: *EntityBatchDeleteTestContext, entity_id: i64) !void {
    try context.deleted_ids.append(context.allocator, entity_id);
    if (context.fail_delete_id == entity_id) return error.InjectedDeleteFailure;
}

fn testRestoreEntityFile(context: *EntityBatchDeleteTestContext, snapshot: EntityFileSnapshot) !void {
    try context.restored_paths.append(context.allocator, snapshot.path);
    if (context.fail_restore_path) |path| {
        if (std.mem.eql(u8, path, snapshot.path)) return error.InjectedRestoreFailure;
    }
}

test "entity batch deletion restores every snapshot after a partial delete failure" {
    const allocator = std.testing.allocator;
    var context: EntityBatchDeleteTestContext = .{
        .allocator = allocator,
        .fail_delete_id = 11,
    };
    defer context.deinit();

    const entity_ids = [_]i64{ 10, 11, 12 };
    const snapshots = [_]EntityFileSnapshot{
        .{ .path = "entity/10/component", .content = "old-10" },
        .{ .path = "entity/11/component", .content = "old-11" },
    };
    const outcome = executeEntityBatchDeletes(
        &context,
        &entity_ids,
        &snapshots,
        testDeleteEntityDirectory,
        testRestoreEntityFile,
    );

    try std.testing.expectEqual(@as(?i64, 11), outcome.failed_entity_id);
    try std.testing.expect(outcome.delete_error != null);
    try std.testing.expect(!outcome.restore_failed);
    try std.testing.expectEqualSlices(i64, &.{ 10, 11 }, context.deleted_ids.items);
    try std.testing.expectEqual(@as(usize, 2), context.restored_paths.items.len);
    try std.testing.expectEqualStrings("entity/10/component", context.restored_paths.items[0]);
    try std.testing.expectEqualStrings("entity/11/component", context.restored_paths.items[1]);
}

test "entity batch deletion reports restore failure but continues restoring remaining files" {
    const allocator = std.testing.allocator;
    var context: EntityBatchDeleteTestContext = .{
        .allocator = allocator,
        .fail_delete_id = 7,
        .fail_restore_path = "entity/7/b",
    };
    defer context.deinit();

    const entity_ids = [_]i64{ 7, 8 };
    const snapshots = [_]EntityFileSnapshot{
        .{ .path = "entity/7/a", .content = "old-a" },
        .{ .path = "entity/7/b", .content = "old-b" },
        .{ .path = "entity/7/c", .content = "old-c" },
    };
    const outcome = executeEntityBatchDeletes(
        &context,
        &entity_ids,
        &snapshots,
        testDeleteEntityDirectory,
        testRestoreEntityFile,
    );

    try std.testing.expectEqual(@as(?i64, 7), outcome.failed_entity_id);
    try std.testing.expect(outcome.delete_error != null);
    try std.testing.expect(outcome.restore_failed);
    try std.testing.expectEqual(@as(usize, 3), context.restored_paths.items.len);
    try std.testing.expectEqualStrings("entity/7/c", context.restored_paths.items[2]);
}

test "entity batch deletion succeeds without invoking restore callbacks" {
    const allocator = std.testing.allocator;
    var context: EntityBatchDeleteTestContext = .{ .allocator = allocator };
    defer context.deinit();

    const entity_ids = [_]i64{ 4, 5, 6 };
    const snapshots = [_]EntityFileSnapshot{
        .{ .path = "entity/4/component", .content = "old-4" },
    };
    const outcome = executeEntityBatchDeletes(
        &context,
        &entity_ids,
        &snapshots,
        testDeleteEntityDirectory,
        testRestoreEntityFile,
    );

    try std.testing.expect(outcome.delete_error == null);
    try std.testing.expect(outcome.failed_entity_id == null);
    try std.testing.expect(!outcome.restore_failed);
    try std.testing.expectEqualSlices(i64, &.{ 4, 5, 6 }, context.deleted_ids.items);
    try std.testing.expectEqual(@as(usize, 0), context.restored_paths.items.len);
}

pub const RemoveManyBatch = struct {
    arena_state: std.heap.ArenaAllocator,
    gpa: Allocator,
    entity_ids: []const i64 = &.{},
    plans: []EntityRemovalPlan = @constCast(&[_]EntityRemovalPlan{}),
    prepared: usize = 0,
    file_snapshots: []const EntityFileSnapshot = &.{},
    committed: bool = false,

    pub fn deinit(batch: *RemoveManyBatch) void {
        for (batch.plans[0..batch.prepared]) |*plan| plan.deinit(batch.gpa);
        batch.arena_state.deinit();
    }

    /// Apply a fully-prepared batch. All memory required for in-memory
    /// retirement and all rollback snapshots were acquired before the caller's
    /// durable scene-save commit point.
    pub fn commit(batch: *RemoveManyBatch, scene: *Scene, fs: *FileSystem) !RemoveManyResult {
        if (batch.committed) return error.RemoveManyBatchAlreadyCommitted;
        batch.committed = true;
        if (batch.entity_ids.len == 0) return .removed;

        const file_context = EntityBatchFileContext{
            .fs = fs,
            .player_id = scene.player_id,
            .instance_id = scene.instance_id,
        };
        const file_result = executeEntityBatchDeletes(
            file_context,
            batch.entity_ids,
            batch.file_snapshots,
            deleteEntityDirectoryForBatch,
            restoreEntityFileForBatch,
        );
        if (file_result.delete_error) |delete_err| {
            // The caller has committed the replacement formation. Retire old
            // entities in memory and queue their directories for cleanup.
            for (batch.entity_ids, 0..) |pending_id, i| {
                scene.pending_entity_cleanup.appendAssumeCapacity(pending_id);
                const index = scene.net_id_map.get(pending_id) orelse continue;
                scene.removeEntityState(batch.gpa, index, pending_id, &batch.plans[i]);
            }
            // Retry once immediately after the committed in-memory retirement.
            // A transient delete failure can then be cleared without waiting
            // for another gameplay save; persistent failures remain queued.
            scene.retryPendingEntityCleanup(fs);
            if (file_result.restore_failed) {
                std.log.err(
                    "batch entity removal for player({d}) failed at entity {d} ({t}) and file restoration was incomplete; queued cleanup for {d} entities",
                    .{ scene.player_id, file_result.failed_entity_id.?, delete_err, batch.entity_ids.len },
                );
            } else {
                std.log.warn(
                    "batch entity removal for player({d}) deferred at entity {d} after {t}; queued cleanup for {d} entities",
                    .{ scene.player_id, file_result.failed_entity_id.?, delete_err, batch.entity_ids.len },
                );
            }
            return .deferred_cleanup;
        }

        for (batch.entity_ids, 0..) |entity_id, i| {
            const index = scene.net_id_map.get(entity_id) orelse continue;
            scene.removeEntityState(batch.gpa, index, entity_id, &batch.plans[i]);
        }
        return .removed;
    }
};

pub fn prepareRemoveMany(scene: *Scene, gpa: Allocator, fs: *FileSystem, entity_ids: []const i64) !RemoveManyBatch {
    var batch: RemoveManyBatch = .{
        .arena_state = std.heap.ArenaAllocator.init(gpa),
        .gpa = gpa,
    };
    errdefer batch.deinit();
    const arena = batch.arena_state.allocator();

    var unique_ids: std.ArrayList(i64) = .empty;
    for (entity_ids) |entity_id| {
        if (!scene.net_id_map.contains(entity_id)) continue;
        if (std.mem.indexOfScalar(i64, unique_ids.items, entity_id) != null) continue;
        try unique_ids.append(arena, entity_id);
    }
    batch.entity_ids = try unique_ids.toOwnedSlice(arena);
    if (batch.entity_ids.len == 0) return batch;

    // Prepare every in-memory removal and all scheduler/index capacity before
    // the durable scene save. Once prepared, commit performs no allocations.
    batch.plans = try arena.alloc(EntityRemovalPlan, batch.entity_ids.len);
    for (batch.entity_ids, 0..) |entity_id, i| {
        batch.plans[i] = try scene.prepareEntityRemoval(gpa, entity_id);
        batch.prepared += 1;
    }
    try scene.net_id_map.ensureUnusedCapacity(gpa, batch.entity_ids.len);
    try scene.pending_combine_detaches.ensureUnusedCapacity(gpa, blk: {
        var total: usize = 0;
        for (batch.plans) |plan| total += plan.detach_count;
        break :blk total;
    });
    try scene.fsm_wakes.ensureDirtyCapacity(gpa, scene.entities.len);
    try scene.pending_entity_cleanup.ensureUnusedCapacity(gpa, batch.entity_ids.len);

    // Snapshot persisted entity files before the caller commits the new
    // formation. If saving later fails, this batch is discarded without
    // changing the old entity set.
    var file_snapshots: std.ArrayList(EntityFileSnapshot) = .empty;
    for (batch.entity_ids) |entity_id| {
        const entity_path = try std.fmt.allocPrint(
            arena,
            "player/{d}/scene/{d}/entity/{d}",
            .{ scene.player_id, scene.instance_id, entity_id },
        );
        const entries = (try fs.readDir(entity_path)) orelse continue;
        defer entries.deinit();

        for (entries.entries) |entry| {
            if (entry.kind != .file) continue;
            const file_content = (try fs.readFile(arena, entry.path)) orelse
                return error.EntityFileDisappearedDuringRemoval;
            try file_snapshots.append(arena, .{
                .path = try arena.dupe(u8, entry.path),
                .content = try arena.dupe(u8, file_content),
            });
        }
    }
    batch.file_snapshots = try file_snapshots.toOwnedSlice(arena);
    return batch;
}

pub fn removeMany(scene: *Scene, gpa: Allocator, fs: *FileSystem, entity_ids: []const i64) !RemoveManyResult {
    var batch = try scene.prepareRemoveMany(gpa, fs, entity_ids);
    defer batch.deinit();
    return batch.commit(scene, fs);
}

fn retryPendingEntityCleanupWith(queue: *std.ArrayList(i64), context: anytype, delete_fn: anytype) void {
    var index: usize = 0;
    while (index < queue.items.len) {
        const entity_id = queue.items[index];
        delete_fn(context, entity_id) catch {
            index += 1;
            continue;
        };
        _ = queue.swapRemove(index);
    }
}

const EntityCleanupContext = struct {
    scene: *Scene,
    fs: *FileSystem,
};

fn deletePendingEntityDirectory(context: *EntityCleanupContext, entity_id: i64) !void {
    delete(context.fs, context.scene.player_id, context.scene.instance_id, entity_id) catch |err| {
        std.log.warn(
            "deferred cleanup of entity {d} for player({d}) remains pending: {t}",
            .{ entity_id, context.scene.player_id, err },
        );
        return err;
    };
}

fn retryPendingEntityCleanup(scene: *Scene, fs: *FileSystem) void {
    var context: EntityCleanupContext = .{ .scene = scene, .fs = fs };
    retryPendingEntityCleanupWith(&scene.pending_entity_cleanup, &context, deletePendingEntityDirectory);
}

const PendingCleanupTestContext = struct {
    allocator: Allocator,
    fail_once_id: ?i64 = null,
    failed_once: bool = false,
    attempted: std.ArrayList(i64) = .empty,

    fn deinit(context: *PendingCleanupTestContext) void {
        context.attempted.deinit(context.allocator);
    }
};

fn testDeletePendingEntity(context: *PendingCleanupTestContext, entity_id: i64) !void {
    try context.attempted.append(context.allocator, entity_id);
    if (context.fail_once_id == entity_id and !context.failed_once) {
        context.failed_once = true;
        return error.InjectedTransientDeleteFailure;
    }
}

test "pending entity cleanup retains transient failures and retries them later" {
    const allocator = std.testing.allocator;
    var queue: std.ArrayList(i64) = .empty;
    defer queue.deinit(allocator);
    try queue.appendSlice(allocator, &.{ 11, 12 });

    var context: PendingCleanupTestContext = .{
        .allocator = allocator,
        .fail_once_id = 11,
    };
    defer context.deinit();

    retryPendingEntityCleanupWith(&queue, &context, testDeletePendingEntity);
    try std.testing.expectEqual(@as(usize, 1), queue.items.len);
    try std.testing.expectEqual(@as(i64, 11), queue.items[0]);

    retryPendingEntityCleanupWith(&queue, &context, testDeletePendingEntity);
    try std.testing.expectEqual(@as(usize, 0), queue.items.len);
    try std.testing.expectEqualSlices(i64, &.{ 11, 12, 11 }, context.attempted.items);
}

fn prepareEntityRemovalWithPlanAllocator(
    scene: *Scene,
    gpa: Allocator,
    plan_allocator: Allocator,
    net_id: i64,
) !EntityRemovalPlan {
    var plan: EntityRemovalPlan = .{};
    errdefer plan.deinit(plan_allocator);

    // Reserve all scene-owned capacity with the allocator that owns the scene.
    // The temporary list of affected relation IDs can use a separate allocator
    // so emergency rollback is not defeated by the same exhausted arena.
    try scene.net_id_map.ensureUnusedCapacity(gpa, 1);
    try scene.fsm_wakes.ensureDirtyCapacity(gpa, scene.entities.len);

    var iterator = scene.combine_relations.iterator();
    while (iterator.next()) |entry| {
        if (entry.key_ptr.* != net_id and entry.value_ptr.target_entity_id != net_id) continue;
        try plan.affected_combine_ids.append(plan_allocator, entry.key_ptr.*);
        if (entry.value_ptr.target_entity_id == net_id and entry.key_ptr.* != net_id) {
            plan.detach_count += 1;
        }
    }

    try scene.pending_combine_detaches.ensureUnusedCapacity(gpa, plan.detach_count);
    return plan;
}

fn prepareEntityRemoval(scene: *Scene, gpa: Allocator, net_id: i64) !EntityRemovalPlan {
    return scene.prepareEntityRemovalWithPlanAllocator(gpa, gpa, net_id);
}

fn removeEntityState(
    scene: *Scene,
    gpa: Allocator,
    index: usize,
    net_id: i64,
    plan: *const EntityRemovalPlan,
) void {
    // Apply the already-prepared combine relation changes without allocating.
    for (plan.affected_combine_ids.items) |combine_entity_id| {
        const relation = scene.combine_relations.get(combine_entity_id) orelse continue;
        _ = scene.combine_relations.remove(combine_entity_id);
        if (relation.target_entity_id == net_id and combine_entity_id != net_id) {
            scene.pending_combine_detaches.appendAssumeCapacity(.{
                .combine_entity_id = combine_entity_id,
                .target_entity_id = relation.target_entity_id,
            });
        }
    }

    // Scheduler capacity was reserved by prepareEntityRemoval, so clearing
    // references and refreshing summoned FSM state cannot allocate.
    scene.clearFsmEncounterTargetReferences(gpa, net_id) catch unreachable;
    scene.fsm_wakes.cancelEntity(net_id);
    scene.unregisterDebugSpawnRoute(net_id);
    _ = scene.active_battle_entities.remove(net_id);
    scene.updateBattleState();
    var storage = scene.entities.get(index);
    storage.deinit(gpa);
    scene.entities.swapRemove(index);
    _ = scene.net_id_map.swapRemove(net_id);
    _ = scene.fsm_hate_states.remove(net_id);
    if (index < scene.entities.len) {
        const swapped_id = scene.entities.items(.entity_id)[index].net_id;
        scene.net_id_map.put(gpa, swapped_id, index) catch unreachable;
    }
    scene.refreshSummonedFsmHate(gpa, net_id) catch unreachable;
}

fn clearFsmEncounterTargetReferences(scene: *Scene, gpa: Allocator, target_entity_id: i64) !void {
    const target_id = std.math.cast(i32, target_entity_id) orelse return;
    const slice = scene.entities.slice();
    for (slice.items(.entity_id), slice.items(.fsm)) |entity_id, *optional_fsm| {
        if (optional_fsm.*) |*fsm| {
            if (fsm.clearEncounterTargetReference(target_id)) {
                _ = fsm.markDirty(Entity.FsmComponent.WakeReason.blackboard);
                try scene.fsm_wakes.markDirty(gpa, entity_id.net_id);
            }
        }
    }
}

const SceneFileSnapshot = struct {
    path: []const u8,
    content: []const u8,
};

const SceneSaveSnapshot = struct {
    files: []SceneFileSnapshot,
    missing_metadata_paths: []const []const u8,
    existing_entity_directories: []const []const u8,
    entity_root: []const u8,
    entity_root_existed: bool,
};

fn snapshotSceneSaveFiles(scene: *Scene, fs: *FileSystem, arena: Allocator) !SceneSaveSnapshot {
    var files: std.ArrayList(SceneFileSnapshot) = .empty;
    var missing_metadata_paths: std.ArrayList([]const u8) = .empty;

    const metadata_paths = [_][]const u8{
        try std.fmt.allocPrint(arena, "player/{d}/scene/{d}/instance", .{ scene.player_id, scene.instance_id }),
        try std.fmt.allocPrint(arena, "player/{d}/formation_info", .{scene.player_id}),
        try std.fmt.allocPrint(arena, "player/{d}/explore_tools_info", .{scene.player_id}),
    };
    for (metadata_paths) |path| {
        if (try fs.readFile(arena, path)) |data| {
            try files.append(arena, .{
                .path = try arena.dupe(u8, path),
                .content = try arena.dupe(u8, data),
            });
        } else {
            try missing_metadata_paths.append(arena, try arena.dupe(u8, path));
        }
    }

    const entity_root = try std.fmt.allocPrint(
        arena,
        "player/{d}/scene/{d}/entity",
        .{ scene.player_id, scene.instance_id },
    );
    var existing_entity_directories: std.ArrayList([]const u8) = .empty;
    const entity_root_entries = try fs.readDir(entity_root);
    if (entity_root_entries) |entries| {
        defer entries.deinit();
        for (entries.entries) |entry| {
            if (entry.kind == .directory) {
                try existing_entity_directories.append(arena, try arena.dupe(u8, entry.path));
                continue;
            }
            if (entry.kind != .file) continue;
            const data = (try fs.readFile(arena, entry.path)) orelse
                return error.SceneFileDisappearedDuringSaveSnapshot;
            try files.append(arena, .{
                .path = try arena.dupe(u8, entry.path),
                .content = try arena.dupe(u8, data),
            });
        }
    }

    return .{
        .files = try files.toOwnedSlice(arena),
        .missing_metadata_paths = try missing_metadata_paths.toOwnedSlice(arena),
        .existing_entity_directories = try existing_entity_directories.toOwnedSlice(arena),
        .entity_root = entity_root,
        .entity_root_existed = entity_root_entries != null,
    };
}

fn deleteSceneFileIfPresent(fs: *FileSystem, path: []const u8) !void {
    fs.deleteFile(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn restoreSceneFileSnapshots(context: anytype, snapshots: []const SceneFileSnapshot, restore_fn: anytype) bool {
    var restore_failed = false;
    for (snapshots) |file| {
        restore_fn(context, file) catch {
            restore_failed = true;
        };
    }
    return !restore_failed;
}

fn restoreSceneFileSnapshot(fs: *FileSystem, file: SceneFileSnapshot) !void {
    fs.writeFile(file.path, file.content) catch |err| {
        if (builtin.is_test) {
            std.log.warn("failed to restore scene file {s} after save failure: {t}", .{ file.path, err });
        } else {
            std.log.err("failed to restore scene file {s} after save failure: {t}", .{ file.path, err });
        }
        return err;
    };
}

const SceneFileRestoreTestContext = struct {
    allocator: Allocator,
    fail_path: ?[]const u8 = null,
    attempted_paths: std.ArrayList([]const u8) = .empty,

    fn deinit(context: *SceneFileRestoreTestContext) void {
        context.attempted_paths.deinit(context.allocator);
    }
};

fn testRestoreSceneFile(context: *SceneFileRestoreTestContext, file: SceneFileSnapshot) !void {
    try context.attempted_paths.append(context.allocator, file.path);
    if (context.fail_path) |path| {
        if (std.mem.eql(u8, path, file.path)) return error.InjectedSceneFileRestoreFailure;
    }
}

test "scene save rollback attempts every file after an earlier restore failure" {
    const allocator = std.testing.allocator;
    var context: SceneFileRestoreTestContext = .{
        .allocator = allocator,
        .fail_path = "player/1/scene/2/entity/10/role",
    };
    defer context.deinit();

    const snapshots = [_]SceneFileSnapshot{
        .{ .path = "player/1/scene/2/instance", .content = "instance-before" },
        .{ .path = "player/1/scene/2/entity/10/role", .content = "role-before" },
        .{ .path = "player/1/formation_info", .content = "formation-before" },
    };
    try std.testing.expect(!restoreSceneFileSnapshots(&context, &snapshots, testRestoreSceneFile));
    try std.testing.expectEqual(@as(usize, 3), context.attempted_paths.items.len);
    for (snapshots, 0..) |snapshot, index| {
        try std.testing.expectEqualStrings(snapshot.path, context.attempted_paths.items[index]);
    }
}

fn hasSceneDirectorySnapshot(snapshot: SceneSaveSnapshot, path: []const u8) bool {
    for (snapshot.existing_entity_directories) |existing_path| {
        if (std.mem.eql(u8, existing_path, path)) return true;
    }
    return false;
}

fn restoreSceneSaveFiles(fs: *FileSystem, snapshot: SceneSaveSnapshot) bool {
    var restore_failed = !restoreSceneFileSnapshots(fs, snapshot.files, restoreSceneFileSnapshot);
    for (snapshot.missing_metadata_paths) |path| {
        deleteSceneFileIfPresent(fs, path) catch |err| {
            restore_failed = true;
            if (builtin.is_test) {
                std.log.warn("failed to remove newly-created scene metadata file {s}: {t}", .{ path, err });
            } else {
                std.log.err("failed to remove newly-created scene metadata file {s}: {t}", .{ path, err });
            }
        };
    }

    // Entity.save may have created component files and empty entity directories
    // that were absent before the save. Remove both kinds of artifacts so a
    // failed first-time scene save cannot leave phantom entity directories.
    const maybe_entries = fs.readDir(snapshot.entity_root) catch |err| blk: {
        restore_failed = true;
        if (builtin.is_test) {
            std.log.warn("failed to enumerate scene files during save rollback: {t}", .{err});
        } else {
            std.log.err("failed to enumerate scene files during save rollback: {t}", .{err});
        }
        break :blk null;
    };
    if (maybe_entries) |entries| {
        defer entries.deinit();
        for (entries.entries) |entry| {
            if (entry.kind == .file) {
                const existed = for (snapshot.files) |file| {
                    if (std.mem.eql(u8, file.path, entry.path)) break true;
                } else false;
                if (!existed) {
                    deleteSceneFileIfPresent(fs, entry.path) catch |err| {
                        restore_failed = true;
                        if (builtin.is_test) {
                            std.log.warn("failed to remove partial scene file {s}: {t}", .{ entry.path, err });
                        } else {
                            std.log.err("failed to remove partial scene file {s}: {t}", .{ entry.path, err });
                        }
                    };
                }
            } else if (entry.kind == .directory and !hasSceneDirectorySnapshot(snapshot, entry.path)) {
                fs.deleteTree(entry.path) catch |err| {
                    restore_failed = true;
                    if (builtin.is_test) {
                        std.log.warn("failed to remove partial scene directory {s}: {t}", .{ entry.path, err });
                    } else {
                        std.log.err("failed to remove partial scene directory {s}: {t}", .{ entry.path, err });
                    }
                };
            }
        }
    }

    if (!snapshot.entity_root_existed) {
        fs.deleteTree(snapshot.entity_root) catch |err| {
            restore_failed = true;
            if (builtin.is_test) {
                std.log.warn("failed to remove newly-created scene entity root {s}: {t}", .{ snapshot.entity_root, err });
            } else {
                std.log.err("failed to remove newly-created scene entity root {s}: {t}", .{ snapshot.entity_root, err });
            }
        };
    }
    return !restore_failed;
}

fn saveWithRollback(
    context: anytype,
    snapshot: anytype,
    save_fn: anytype,
    restore_fn: anytype,
) !void {
    save_fn(context) catch |save_err| {
        if (!restore_fn(context, snapshot)) {
            // Fault-injection tests intentionally exercise this unrecoverable
            // rollback path. Keep the diagnostic visible without making Zig's
            // test runner treat an expected test scenario as a failed test.
            if (builtin.is_test) {
                std.log.warn(
                    "scene save failed with {t}, and restoring its pre-save snapshot also failed",
                    .{save_err},
                );
            } else {
                std.log.err(
                    "scene save failed with {t}, and restoring its pre-save snapshot also failed",
                    .{save_err},
                );
            }
            return error.SceneSaveRollbackFailed;
        }
        return save_err;
    };
}

const SceneSaveContext = struct {
    scene: *Scene,
    fs: *FileSystem,
    arena: Allocator,
};

fn saveSceneWithContext(context: *SceneSaveContext) !void {
    try saveUnchecked(context.scene, context.fs, context.arena);
}

fn restoreSceneWithContext(context: *SceneSaveContext, snapshot: SceneSaveSnapshot) bool {
    return restoreSceneSaveFiles(context.fs, snapshot);
}

const SceneSaveTestContext = struct {
    save_fails: bool = false,
    restore_succeeds: bool = true,
    save_attempts: usize = 0,
    restore_attempts: usize = 0,
};

fn testSceneSave(context: *SceneSaveTestContext) !void {
    context.save_attempts += 1;
    if (context.save_fails) return error.InjectedSceneSaveFailure;
}

fn testSceneRestore(context: *SceneSaveTestContext, _: u8) bool {
    context.restore_attempts += 1;
    return context.restore_succeeds;
}

test "scene save restores snapshot after a partial save failure" {
    var context: SceneSaveTestContext = .{ .save_fails = true };
    try std.testing.expectError(
        error.InjectedSceneSaveFailure,
        saveWithRollback(&context, @as(u8, 1), testSceneSave, testSceneRestore),
    );
    try std.testing.expectEqual(@as(usize, 1), context.save_attempts);
    try std.testing.expectEqual(@as(usize, 1), context.restore_attempts);
}

test "scene save reports rollback failure instead of hiding inconsistent disk state" {
    var context: SceneSaveTestContext = .{
        .save_fails = true,
        .restore_succeeds = false,
    };
    try std.testing.expectError(
        error.SceneSaveRollbackFailed,
        saveWithRollback(&context, @as(u8, 1), testSceneSave, testSceneRestore),
    );
    try std.testing.expectEqual(@as(usize, 1), context.save_attempts);
    try std.testing.expectEqual(@as(usize, 1), context.restore_attempts);
}

test "scene save does not invoke rollback after a successful save" {
    var context: SceneSaveTestContext = .{};
    try saveWithRollback(&context, @as(u8, 1), testSceneSave, testSceneRestore);
    try std.testing.expectEqual(@as(usize, 1), context.save_attempts);
    try std.testing.expectEqual(@as(usize, 0), context.restore_attempts);
}

fn saveUnchecked(scene: *Scene, fs: *FileSystem, arena: Allocator) !void {
    const instance_path = try std.fmt.allocPrint(arena, "player/{d}/scene/{d}/instance", .{ scene.player_id, scene.instance_id });
    try comp_util.saveStruct(fs, scene.instance, instance_path, arena);
    const formation_path = try std.fmt.allocPrint(arena, "player/{d}/formation_info", .{scene.player_id});
    try comp_util.saveStruct(fs, scene.formation_info, formation_path, arena);
    const explore_tools_path = try std.fmt.allocPrint(arena, "player/{d}/explore_tools_info", .{scene.player_id});
    try comp_util.saveStruct(fs, scene.explore_tools_info, explore_tools_path, arena);

    for (0..scene.entities.len) |i| {
        const entity = scene.entities.get(i);
        try entity.save(arena, fs, scene.player_id, scene.instance_id);
    }
}

pub fn save(scene: *Scene, fs: *FileSystem, gpa: Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const snapshot = try snapshotSceneSaveFiles(scene, fs, arena);
    var context: SceneSaveContext = .{
        .scene = scene,
        .fs = fs,
        .arena = arena,
    };
    try saveWithRollback(&context, snapshot, saveSceneWithContext, restoreSceneWithContext);

    // Pending entity-directory cleanup is retried only after the current scene
    // state has been durably saved, so a transient deletion failure cannot
    // roll back or block an otherwise successful gameplay save.
    scene.retryPendingEntityCleanup(fs);
}

pub fn saveLastScene(scene: *Scene, scene_comp: *PlayerSceneComponent, fs: *FileSystem, gpa: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const last_scene_info = try std.fmt.allocPrint(arena.allocator(), "player/{}/last_scene", .{scene.player_id});
    try comp_util.saveStruct(fs, scene_comp.last_scene_info, last_scene_info, arena.allocator());
}

pub fn saveEntity(
    scene: *Scene,
    fs: *FileSystem,
    gpa: Allocator,
    entity: Entity,
) !void {
    const storage = scene.entities.get(entity.index);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try storage.save(arena.allocator(), fs, scene.player_id, scene.instance_id);
}

pub fn saveComponents(
    scene: *Scene,
    fs: *FileSystem,
    gpa: Allocator,
    entity: Entity,
    comptime components: []const type,
) !void {
    const storage = scene.entities.get(entity.index);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try storage.savePartial(arena.allocator(), fs, scene.player_id, scene.instance_id, components);
}

pub fn saveInstance(scene: *Scene, fs: *FileSystem, gpa: Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const path = try std.fmt.allocPrint(
        arena.allocator(),
        "player/{d}/scene/{d}/instance",
        .{ scene.player_id, scene.instance_id },
    );
    try comp_util.saveStruct(fs, scene.instance, path, arena.allocator());
}

pub fn nextEntityId(scene: *Scene, fs: *FileSystem, gpa: Allocator) !i64 {
    const incr_path = try scene.entityCounterPath(gpa);
    defer gpa.free(incr_path);

    return try incr.next(i64, fs, incr_path);
}

pub fn ensureNextEntityIdAtLeast(scene: *Scene, fs: *FileSystem, gpa: Allocator, next_id: i64) !void {
    const incr_path = try scene.entityCounterPath(gpa);
    defer gpa.free(incr_path);
    try incr.ensureAtLeast(i64, fs, incr_path, next_id);
}

fn entityCounterPath(scene: *Scene, gpa: Allocator) ![]u8 {
    return try std.fmt.allocPrint(
        gpa,
        "player/{d}/scene/{d}/entity/next",
        .{ scene.player_id, scene.instance_id },
    );
}

const BuffAdditionEntry = @import("../logic/events.zig").BuffAdditionEntry;
pub fn buildFightBuffInfos(
    scene: *Scene,
    role_buffs: std.ArrayListUnmanaged(BuffAdditionEntry),
    net_id: i64,
    gpa: Allocator,
) ![]pb.FightBuffInformation {
    var infos: std.ArrayList(pb.FightBuffInformation) = .empty;
    errdefer infos.deinit(gpa);
    const original_buff_handle = scene.instance.buff_handle;
    errdefer scene.instance.buff_handle = original_buff_handle;
    for (role_buffs.items) |entry| {
        scene.*.instance.buff_handle += 1;
        try infos.append(gpa, Assets.DataTables.createBuffInformation(
            scene.instance.buff_handle,
            entry.id,
            net_id,
            net_id,
            entry.is_active,
        ));
    }
    return infos.toOwnedSlice(gpa);
}
