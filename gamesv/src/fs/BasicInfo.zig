const BasicInfo = @This();
const std = @import("std");
const pb = @import("proto").pb;

const Allocator = std.mem.Allocator;

pub const default: BasicInfo = .{
    .attributes = .{},
};

/// Builds a clean first-login profile while preserving the gender selected
/// by the local login account. Existing profile files are never rewritten.
pub fn newPlayer(sex: i32) BasicInfo {
    var info = default;
    info.attributes.sex = sex;
    return info;
}

attributes: struct {
    pub const pb_attr_count = blk: {
        var count: usize = 0;
        for (std.meta.fields(@This())) |field| {
            if (@hasField(pb.PlayerAttrKey, toPascalCase(field.name))) {
                count += 1;
            }
        }

        break :blk count;
    };

    level: i32 = 1,
    exp: i32 = 0,
    coin: i32 = 0,
    rare_coin: i32 = 0,
    head_photo: i32 = 82001209,
    head_frame: i32 = 0,
    area_id: i32 = 1,
    name: []const u8 = "漂泊者",
    sign: []const u8 = "",
    sex: i32 = 0,
    origin_world_level: i32 = 1,
    cur_world_level: i32 = 1,
    world_level_time_stamp: i32 = 0,
    cash_coin: i32 = 0,
    world_permission: i32 = 0,

    pub fn toProto(attrs: @This()) [pb_attr_count]pb.PlayerAttr {
        var list: [pb_attr_count]pb.PlayerAttr = undefined;
        inline for (comptime std.meta.fields(@This()), 0..) |field, i| {
            list[i] = .{
                .Key = @field(pb.PlayerAttrKey, toPascalCase(field.name)),
                .ValueType = if (field.type == i32) .Int32 else .String,
                .Value = if (field.type == i32)
                    .{ .Int32Value = @field(attrs, field.name) }
                else
                    .{ .StringValue = @field(attrs, field.name) },
            };
        }

        return list;
    }
},
role_show_list: []i32 = &.{},
selected_main_role_id: i32 = 0,
cur_card_id: i32 = 0,
cur_player_title_id: i32 = 0,
last_modify_name_time: i64 = 0,
birthday: i32 = 0,
display_birthday: bool = false,

pub fn deinit(info: BasicInfo, gpa: Allocator) void {
    std.zon.parse.free(gpa, info);
}

fn toPascalCase(comptime snake_case: []const u8) []const u8 {
    var result: []const u8 = "";
    var next_upper = true;

    for (snake_case) |c| {
        if (c == '_') {
            next_upper = true;
            continue;
        }

        if (next_upper) {
            result = result ++ .{std.ascii.toUpper(c)};
            next_upper = false;
        } else {
            result = result ++ .{c};
        }
    }

    return result;
}

test "new player profile preserves the account gender value without remapping" {
    const first = BasicInfo.newPlayer(17);
    const second = BasicInfo.newPlayer(23);

    try std.testing.expectEqual(@as(i32, 17), first.attributes.sex);
    try std.testing.expectEqual(@as(i32, 23), second.attributes.sex);
    try std.testing.expectEqual(@as(i32, 1), second.attributes.level);
    try std.testing.expectEqual(@as(i32, 0), second.attributes.coin);
}

test "new player profile contains no developer test grants" {
    const info = BasicInfo.default;
    try std.testing.expectEqual(@as(i32, 1), info.attributes.level);
    try std.testing.expectEqual(@as(i32, 0), info.attributes.exp);
    try std.testing.expectEqual(@as(i32, 0), info.attributes.coin);
    try std.testing.expectEqual(@as(i32, 0), info.attributes.rare_coin);
    try std.testing.expectEqual(@as(i32, 0), info.attributes.cash_coin);
    try std.testing.expectEqualStrings("漂泊者", info.attributes.name);
    try std.testing.expectEqualStrings("", info.attributes.sign);
    try std.testing.expectEqual(@as(i32, 1), info.attributes.origin_world_level);
    try std.testing.expectEqual(@as(i32, 1), info.attributes.cur_world_level);
    try std.testing.expectEqual(@as(i32, 0), info.birthday);
    try std.testing.expect(!info.display_birthday);
}
