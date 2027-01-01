const WeaponItem = @This();
const std = @import("std");
const pb = @import("proto").pb;
const Assets = @import("../data/Assets.zig");

const Allocator = std.mem.Allocator;

pub const data_dir = "weapon";
pub const shared_incr_id = true;

id: i32,
func_value: i32 = 0,
level: i32 = 1,
exp: i32 = 0,
breach: i32 = 0,
reson_level: i32 = 1,
role_id: ?i32 = null,

pub fn toProto(item: WeaponItem, incr_id: i32) pb.WeaponItem {
    return .{
        .Id = item.id,
        .IncrId = incr_id,
        .FuncValue = item.func_value,
        .WeaponLevel = item.level,
        .WeaponExp = item.exp,
        .WeaponBreach = item.breach,
        .WeaponResonLevel = item.reson_level,
        .RoleId = item.role_id orelse 0,
    };
}

pub fn defaultFuncValue(assets: *const Assets, item_id: i32) i32 {
    return if (isGold(assets, item_id)) 0 else 1;
}

/// A new account starts without a blanket weapon grant. The selected protagonist's
/// configured starter weapon is created and bound by RoleHelper.ensureRoleWeapon.
pub fn addDefaults(
    _: Allocator,
    _: *const Assets,
    _: *std.array_hash_map.Auto(i32, WeaponItem),
) !void {}

pub fn deinit(item: WeaponItem, gpa: Allocator) void {
    std.zon.parse.free(gpa, item);
}

fn isGold(assets: *const Assets, item_id: i32) bool {
    const config = assets.tables.weapon_conf.getDataById(item_id) orelse return false;
    return config.QualityId >= 5;
}

test "new player weapon defaults do not grant the entire weapon table" {
    var map: std.array_hash_map.Auto(i32, WeaponItem) = .empty;
    defer map.deinit(std.testing.allocator);

    try addDefaults(std.testing.allocator, undefined, &map);
    try std.testing.expectEqual(@as(usize, 0), map.count());
}
