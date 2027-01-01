const PlayerComponentStorage = @This();
const std = @import("std");
const common = @import("common");
const Assets = @import("../../../data/Assets.zig");
const EchoInfo = @import("../../../fs/EchoInfo.zig");
const PlayerID = @import("../../PlayerID.zig");
const special_item_incr = @import("../../../fs/special_item_incr.zig");

const Allocator = std.mem.Allocator;
const FileSystem = common.FileSystem;

fs: *FileSystem,
id: PlayerID,
basic: @import("PlayerBasicComponent.zig"),
role: @import("PlayerRoleComponent.zig"),
weapon: @import("PlayerWeaponComponent.zig"),
echo: @import("PlayerEchoComponent.zig"),
cosmetic: @import("PlayerCosmeticComponent.zig"),
inventory: @import("PlayerInventoryComponent.zig"),
gacha: @import("PlayerGachaComponent.zig"),
guide: @import("PlayerGuideComponent.zig"),
map: @import("PlayerMapComponent.zig"),
music: @import("PlayerMusicComponent.zig"),
scene: @import("PlayerSceneComponent.zig"),
motor: @import("PlayerMotorComponent.zig"),
settings: @import("PlayerSettingsComponent.zig"),

pub fn init(gpa: Allocator, fs: *FileSystem, assets: *const Assets, player_id: i32) !PlayerComponentStorage {
    // BasicInfo must be loaded first: first-time role seeding is gender-specific.
    var basic = try @import("PlayerBasicComponent.zig").init(gpa, fs, player_id);
    errdefer basic.deinit(gpa);

    var role = try @import("PlayerRoleComponent.zig").init(
        gpa,
        fs,
        assets,
        player_id,
        basic.info.attributes.sex,
    );
    errdefer role.deinit(gpa);
    var weapon = try @import("PlayerWeaponComponent.zig").init(gpa, fs, assets, player_id);
    errdefer weapon.deinit(gpa);
    var echo = try @import("PlayerEchoComponent.zig").init(gpa, fs, assets, player_id);
    errdefer echo.deinit(gpa);

    const next_special_item_id = @max(
        special_item_incr.nextAfterMaps(.{ &weapon.weapon_map, &echo.echo_map }),
        EchoInfo.nextAfterPresetGroups(echo.preset_info.groups),
    );
    try special_item_incr.ensureAtLeast(
        gpa,
        fs,
        player_id,
        next_special_item_id,
    );
    var cosmetic = try @import("PlayerCosmeticComponent.zig").init(gpa, fs, assets, player_id);
    errdefer cosmetic.deinit(gpa);
    var inventory = try @import("PlayerInventoryComponent.zig").init(gpa, fs, assets, player_id);
    errdefer inventory.deinit(gpa);
    var gacha = try @import("PlayerGachaComponent.zig").init(gpa, fs, player_id);
    errdefer gacha.deinit(gpa);
    var guide = try @import("PlayerGuideComponent.zig").init(gpa, fs, player_id);
    errdefer guide.deinit(gpa);
    var map = try @import("PlayerMapComponent.zig").init(gpa, fs, player_id);
    errdefer map.deinit(gpa);
    var music = try @import("PlayerMusicComponent.zig").init(gpa, fs, player_id);
    errdefer music.deinit(gpa);
    var scene = try @import("PlayerSceneComponent.zig").init(gpa, fs, player_id);
    errdefer scene.deinit(gpa);
    var motor = try @import("PlayerMotorComponent.zig").init(gpa, fs, assets, player_id);
    errdefer motor.deinit(gpa);
    var settings = try @import("PlayerSettingsComponent.zig").init(gpa, fs, player_id);
    errdefer settings.deinit(gpa);

    return .{
        .fs = fs,
        .id = .{ .id = player_id },
        .basic = basic,
        .role = role,
        .weapon = weapon,
        .echo = echo,
        .cosmetic = cosmetic,
        .inventory = inventory,
        .gacha = gacha,
        .guide = guide,
        .map = map,
        .music = music,
        .scene = scene,
        .motor = motor,
        .settings = settings,
    };
}

pub fn deinit(pcs: *PlayerComponentStorage, gpa: Allocator) void {
    pcs.basic.deinit(gpa);
    pcs.role.deinit(gpa);
    pcs.weapon.deinit(gpa);
    pcs.echo.deinit(gpa);
    pcs.cosmetic.deinit(gpa);
    pcs.inventory.deinit(gpa);
    pcs.gacha.deinit(gpa);
    pcs.guide.deinit(gpa);
    pcs.map.deinit(gpa);
    pcs.music.deinit(gpa);
    pcs.scene.deinit(gpa);
    pcs.motor.deinit(gpa);
    pcs.settings.deinit(gpa);
}

pub fn hasComponent(comptime Component: type) bool {
    if (comptime std.meta.activeTag(@typeInfo(Component)) != .pointer) return false;

    const ComponentType = comptime std.meta.Child(Component);
    inline for (comptime std.meta.fields(PlayerComponentStorage)) |field| {
        if (field.type == ComponentType) {
            return true;
        }
    }

    return false;
}

pub inline fn extract(pcs: *PlayerComponentStorage, comptime Component: type) Component {
    if (comptime std.meta.activeTag(@typeInfo(Component)) != .pointer) return null;

    const ComponentType = comptime std.meta.Child(Component);
    inline for (comptime std.meta.fields(PlayerComponentStorage)) |field| {
        if (field.type == ComponentType) {
            return &@field(pcs, field.name);
        }
    }

    @compileError("no component of type '" ++ @typeName(Component) ++ "' in PlayerComponentStorage");
}
