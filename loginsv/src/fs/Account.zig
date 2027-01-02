const Account = @This();
const std = @import("std");
const common = @import("common");
const zon = std.zon;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const FileSystem = common.FileSystem;

user_id: []const u8,
user_name: []const u8,
token: []const u8,
sex: i32 = 0,

/// Keep the login-service identifier contract aligned with gamesv.
/// Account IDs are opaque identifiers, but are also used as one path
/// component below state/account and therefore must not contain separators
/// or traversal components.
fn isSafeAccountId(user_id: []const u8) bool {
    if (user_id.len == 0 or user_id.len > 128) return false;
    if (std.mem.eql(u8, user_id, ".") or std.mem.eql(u8, user_id, "..")) return false;

    for (user_id) |c| {
        const alphanumeric = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9');
        if (!alphanumeric and c != '-' and c != '_' and c != '.' and c != '@') return false;
    }
    return true;
}

fn identityMatches(account: Account, user_id: []const u8, token: []const u8) bool {
    return std.mem.eql(u8, account.user_id, user_id) and
        token.len != 0 and
        std.mem.eql(u8, account.token, token);
}

fn resolveAccountSex(existing_sex: i32, requested_sex: ?i32) i32 {
    // Keep the latest explicit selection available for first-profile
    // creation and for correcting a rejected pre-profile selection. If a game
    // profile already exists, gamesv treats that persisted gender as
    // authoritative rather than trusting this login-service value.
    return requested_sex orelse existing_sex;
}

pub fn loadOrCreate(
    arena: Allocator,
    fs: *FileSystem,
    user_id: []const u8,
    user_name: []const u8,
    token: []const u8,
    sex: ?i32,
) !Account {
    const log = std.log.scoped(.account);

    // Reject invalid identifiers before constructing or accessing a state path.
    if (!isSafeAccountId(user_id)) return error.InvalidAccountId;
    try fs.account_lock.lock(fs.io);
    defer fs.account_lock.unlock(fs.io);
    // gamesv requires a non-empty bearer token. Reject it here as well so the
    // login endpoint cannot report success for an account gamesv must reject.
    if (token.len == 0) return error.InvalidToken;

    const path = try std.fmt.allocPrint(arena, "account/{s}", .{user_id});
    if (try fs.readFile(arena, path)) |account_data| {
        var diagnostics: zon.parse.Diagnostics = .{};

        var account = zon.parse.fromSliceAlloc(Account, arena, account_data, &diagnostics, .{}) catch {
            log.err("failed to parse account file:\n{s}:{f}", .{ path, diagnostics });
            return error.ParseFailed;
        };

        if (!identityMatches(account, user_id, token)) return error.TokenMismatch;

        const resolved_sex = resolveAccountSex(account.sex, sex);
        if (resolved_sex != account.sex) {
            account.sex = resolved_sex;
            var allocating = std.Io.Writer.Allocating.init(arena);
            try zon.stringify.serialize(account, .{}, &allocating.writer);
            fs.writeFile(path, allocating.written()) catch |err| {
                // Preserve the last valid account record if a streaming update
                // fails after the destination has already been truncated.
                fs.writeFile(path, account_data) catch |rollback_err| {
                    log.err("failed to restore account file {s} after profile-selection update failure: {t}", .{ path, rollback_err });
                };
                return err;
            };
        }
        return account;
    } else {
        const account: Account = .{
            .user_id = user_id,
            .user_name = user_name,
            .token = token,
            .sex = sex orelse 0,
        };

        var allocating = std.Io.Writer.Allocating.init(arena);
        try zon.stringify.serialize(account, .{}, &allocating.writer);
        fs.writeFile(path, allocating.written()) catch |err| {
            // Do not leave a truncated first-creation record that blocks retry.
            fs.deleteFile(path) catch |rollback_err| {
                log.err("failed to remove partial new account file {s}: {t}", .{ path, rollback_err });
            };
            return err;
        };

        return account;
    }
}

test "explicit protagonist selection refreshes the pre-profile account value" {
    try std.testing.expectEqual(@as(i32, 23), resolveAccountSex(0, 23));
    try std.testing.expectEqual(@as(i32, 23), resolveAccountSex(17, 23));
    try std.testing.expectEqual(@as(i32, 17), resolveAccountSex(17, null));
}

test "login account IDs cannot escape the account state directory" {
    try std.testing.expect(isSafeAccountId("player-01"));
    try std.testing.expect(isSafeAccountId("local_user.2@example"));
    try std.testing.expect(!isSafeAccountId(""));
    try std.testing.expect(!isSafeAccountId("."));
    try std.testing.expect(!isSafeAccountId(".."));
    try std.testing.expect(!isSafeAccountId("../other"));
    try std.testing.expect(!isSafeAccountId("user/other"));
    try std.testing.expect(!isSafeAccountId("user\\other"));
    try std.testing.expect(!isSafeAccountId("user?token"));
    const long_id: [129]u8 = @splat('a');
    try std.testing.expect(!isSafeAccountId(&long_id));
}

test "stored login identity must match requested account and token" {
    const account: Account = .{
        .user_id = "account-a",
        .user_name = "Account A",
        .token = "opaque-session-token",
    };

    try std.testing.expect(identityMatches(account, "account-a", "opaque-session-token"));
    try std.testing.expect(!identityMatches(account, "account-b", "opaque-session-token"));
    try std.testing.expect(!identityMatches(account, "account-a", "wrong-token"));
    try std.testing.expect(!identityMatches(account, "account-a", ""));
}
