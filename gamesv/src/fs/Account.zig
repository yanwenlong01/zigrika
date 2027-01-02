const Account = @This();
const std = @import("std");
const common = @import("common");
const DataTables = @import("../data/DataTables.zig");
const incr = @import("incr.zig");
const file_util = @import("file_util.zig");

const Allocator = std.mem.Allocator;
const FileSystem = common.FileSystem;

player_id: i32,
sex: i32 = 0,
created_link: bool = false,

const AccountLink = struct {
    player_id: i32,
};

const LoginAccount = struct {
    user_id: []const u8,
    user_name: []const u8,
    token: []const u8,
    sex: i32 = 0,
};

/// Validate an account identifier before using it as a state path component.
/// Login IDs are opaque, but must never be able to escape account/ or account/link/.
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

fn loginIdentityMatches(account: LoginAccount, user_id: []const u8, token: []const u8) bool {
    return isSafeAccountId(user_id) and
        token.len != 0 and
        std.mem.eql(u8, account.user_id, user_id) and
        std.mem.eql(u8, account.token, token);
}

fn isValidPlayerId(player_id: i32) bool {
    return player_id > 0;
}

fn nextPlayerCounterFloor(max_player_id: i32) !i32 {
    if (max_player_id < 0) return error.InvalidPlayerId;
    // nextStartingAt persists allocated_id + 1 after returning the ID.
    // Leave room for that write instead of allowing an overflowing counter.
    if (max_player_id >= std.math.maxInt(i32) - 1) return error.PlayerIdExhausted;
    return @max(DataTables.Config.default_uid, max_player_id + 1);
}

/// Return the ID only for a direct numeric child directory of player/.
/// The recursive directory walker also reports nested role/scene directories;
/// those must not be mistaken for player IDs.
fn persistedPlayerDirectoryId(entry: FileSystem.ReadDir.Entry) !?i32 {
    if (entry.kind != .directory or !std.mem.startsWith(u8, entry.path, "player/")) return null;

    const basename = entry.basename();
    if (entry.path.len != "player/".len + basename.len) return null;

    const player_id = std.fmt.parseInt(i32, basename, 10) catch return null;
    if (!isValidPlayerId(player_id)) return error.InvalidPlayerId;
    return player_id;
}

test "persisted player directory scan accepts only direct positive numeric IDs" {
    try std.testing.expectEqual(@as(?i32, 12345), try persistedPlayerDirectoryId(.{
        .path = "player/12345",
        .kind = .directory,
    }));
    try std.testing.expectEqual(@as(?i32, null), try persistedPlayerDirectoryId(.{
        .path = "player/12345/role",
        .kind = .directory,
    }));
    try std.testing.expectEqual(@as(?i32, null), try persistedPlayerDirectoryId(.{
        .path = "player/next",
        .kind = .file,
    }));
    try std.testing.expectEqual(@as(?i32, null), try persistedPlayerDirectoryId(.{
        .path = "player/cache",
        .kind = .directory,
    }));
    try std.testing.expectError(error.InvalidPlayerId, persistedPlayerDirectoryId(.{
        .path = "player/0",
        .kind = .directory,
    }));
    try std.testing.expectError(error.InvalidPlayerId, persistedPlayerDirectoryId(.{
        .path = "player/-1",
        .kind = .directory,
    }));
}

/// Keep the global player counter ahead of every persisted account link and
/// every existing player directory. Links alone are insufficient: after a
/// counter rollback or migration, an orphaned player directory may have no
/// account/link record yet. Reusing that ID would silently attach a new local
/// account to the orphan's existing profile and save data.
fn ensurePlayerIdCounterIsFresh(arena: Allocator, fs: *FileSystem) !void {
    var max_player_id: i32 = 0;
    if (try fs.readDir("account/link")) |links| {
        defer links.deinit();
        for (links.entries) |entry| {
            if (entry.kind != .file) continue;

            const link = (try file_util.loadZon(
                AccountLink,
                arena,
                arena,
                fs,
                "{s}",
                .{entry.path},
            )) orelse return error.Corrupted;
            if (!isValidPlayerId(link.player_id)) return error.Corrupted;
            max_player_id = @max(max_player_id, link.player_id);
        }
    }

    if (try fs.readDir("player")) |players| {
        defer players.deinit();
        for (players.entries) |entry| {
            if (try persistedPlayerDirectoryId(entry)) |player_id| {
                max_player_id = @max(max_player_id, player_id);
            }
        }
    }

    // Apply the configured floor even when no links or player directories
    // exist, so a stale counter cannot allocate below the intended range.
    const next_player_id = try nextPlayerCounterFloor(max_player_id);
    try incr.ensureAtLeast(i32, fs, "player/next", next_player_id);
}

/// Resolve a game player only after validating the account/token issued by loginsv.
/// The previous implementation created a player link for any arbitrary Account string
/// and ignored LoginRequest.Token, allowing a client to claim another account name.
pub fn loadOrCreate(arena: Allocator, fs: *FileSystem, name: []const u8, token: []const u8) !Account {
    try fs.account_lock.lock(fs.io);
    defer fs.account_lock.unlock(fs.io);
    return loadOrCreateLocked(arena, fs, name, token);
}

/// Caller must hold fs.account_lock for the complete account/profile transaction.
pub fn loadOrCreateLocked(arena: Allocator, fs: *FileSystem, name: []const u8, token: []const u8) !Account {
    const log = std.log.scoped(.account_load);
    if (!isSafeAccountId(name)) return error.InvalidAccountId;

    const login_account = (try file_util.loadZon(
        LoginAccount,
        arena,
        arena,
        fs,
        "account/{s}",
        .{name},
    )) orelse return error.LoginAccountNotFound;

    if (!loginIdentityMatches(login_account, name, token)) {
        log.warn("login rejected: account identity or token mismatch", .{});
        return error.InvalidCredentials;
    }

    const account_file_path = try std.fmt.allocPrint(arena, "account/link/{s}", .{name});
    if (try fs.readFile(arena, account_file_path)) |account_data| {
        const account = file_util.parseZon(AccountLink, arena, account_data, account_file_path) catch {
            log.err("account link for '{s}' is corrupted", .{name});
            return error.Corrupted;
        };
        if (!isValidPlayerId(account.player_id)) {
            log.err("account link for '{s}' contains an invalid player ID", .{name});
            return error.Corrupted;
        }
        return .{ .player_id = account.player_id, .sex = login_account.sex };
    }

    try ensurePlayerIdCounterIsFresh(arena, fs);
    const player_id = try incr.nextStartingAt(i32, fs, "player/next", DataTables.Config.default_uid);
    if (!isValidPlayerId(player_id)) return error.InvalidPlayerId;
    const link: AccountLink = .{ .player_id = player_id };
    const data = try file_util.serializeZon(arena, link);
    fs.writeFile(account_file_path, data) catch |err| {
        // A failed streaming write may have created a partial link file.
        // Remove it so the next login can retry allocation instead of treating
        // a truncated record as a permanently corrupted account link.
        fs.deleteFile(account_file_path) catch |rollback_err| {
            log.err("failed to remove partial account link {s}: {t}", .{ account_file_path, rollback_err });
        };
        return err;
    };
    return .{ .player_id = player_id, .sex = login_account.sex, .created_link = true };
}

/// Removes a just-created account link only if no profile has since been
/// materialized. This closes the partial-first-login failure window without
/// deleting a link that a concurrent login has already made usable.
pub fn rollbackNewLink(arena: Allocator, fs: *FileSystem, user_id: []const u8, account: Account) !void {
    try fs.account_lock.lock(fs.io);
    defer fs.account_lock.unlock(fs.io);
    try rollbackNewLinkLocked(arena, fs, user_id, account);
}

/// Caller must hold fs.account_lock for the complete account/profile transaction.
pub fn rollbackNewLinkLocked(arena: Allocator, fs: *FileSystem, user_id: []const u8, account: Account) !void {
    if (!account.created_link) return;

    const link_path = try std.fmt.allocPrint(arena, "account/link/{s}", .{user_id});
    const profile_path = try std.fmt.allocPrint(arena, "player/{d}/basic_info", .{account.player_id});
    if (try fs.readFile(arena, profile_path) != null) return;

    const link_data = try fs.readFile(arena, link_path) orelse return;
    const link = try file_util.parseZon(AccountLink, arena, link_data, link_path);
    if (link.player_id != account.player_id) return;

    try fs.deleteFile(link_path);
}

pub fn syncLoginSexForPlayer(arena: Allocator, fs: *FileSystem, player_id: i32, sex: i32) !void {
    try fs.account_lock.lock(fs.io);
    defer fs.account_lock.unlock(fs.io);

    const link_dir = try fs.readDir("account/link") orelse return;
    defer link_dir.deinit();

    for (link_dir.entries) |entry| {
        if (entry.kind != .file) continue;

        const link = (try file_util.loadZon(AccountLink, arena, arena, fs, "{s}", .{entry.path})) orelse continue;
        if (link.player_id != player_id) continue;

        const account_path = try std.fmt.allocPrint(arena, "account/{s}", .{entry.basename()});
        const original_content = try fs.readFile(arena, account_path) orelse return;
        var login_account = try file_util.parseZon(
            LoginAccount,
            arena,
            original_content,
            account_path,
        );
        login_account.sex = sex;

        const updated_content = try file_util.serializeZon(arena, login_account);
        fs.writeFile(account_path, updated_content) catch |err| {
            fs.writeFile(account_path, original_content) catch |rollback_err| {
                std.log.err(
                    "failed to restore login account file {s} after gender sync error: {t}",
                    .{ account_path, rollback_err },
                );
            };
            return err;
        };
        return;
    }
}

test "account IDs cannot escape their state directory" {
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

test "game login requires matching login-service identity and token" {
    const account: LoginAccount = .{
        .user_id = "account-a",
        .user_name = "Account A",
        .token = "opaque-session-token",
    };

    try std.testing.expect(loginIdentityMatches(account, "account-a", "opaque-session-token"));
    try std.testing.expect(!loginIdentityMatches(account, "account-b", "opaque-session-token"));
    try std.testing.expect(!loginIdentityMatches(account, "account-a", "wrong-token"));
    try std.testing.expect(!loginIdentityMatches(account, "account-a", ""));
}

test "legacy account links remain readable after login gender propagation" {
    const link = try file_util.parseZon(
        AccountLink,
        std.testing.allocator,
        ".{ .player_id = 12345 }",
        "legacy account link",
    );
    try std.testing.expectEqual(@as(i32, 12345), link.player_id);
}

test "account links require a positive player ID" {
    try std.testing.expect(isValidPlayerId(1));
    try std.testing.expect(isValidPlayerId(12345));
    try std.testing.expect(!isValidPlayerId(0));
    try std.testing.expect(!isValidPlayerId(-1));
}

test "player counter floor preserves the configured start and existing link maximum" {
    try std.testing.expectEqual(DataTables.Config.default_uid, try nextPlayerCounterFloor(0));
    try std.testing.expectEqual(DataTables.Config.default_uid, try nextPlayerCounterFloor(100));
    try std.testing.expectEqual(DataTables.Config.default_uid + 1, try nextPlayerCounterFloor(DataTables.Config.default_uid));
    try std.testing.expectEqual(@as(i32, 1001), try nextPlayerCounterFloor(1000));
    try std.testing.expectError(error.PlayerIdExhausted, nextPlayerCounterFloor(std.math.maxInt(i32) - 1));
}

test "login account gender is preserved and legacy records default safely" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const selected = try file_util.parseZon(
        LoginAccount,
        arena,
        ".{ .user_id = \"account-a\", .user_name = \"Account A\", .token = \"token-a\", .sex = 23 }",
        "login account with selected gender",
    );
    try std.testing.expectEqual(@as(i32, 23), selected.sex);

    const legacy = try file_util.parseZon(
        LoginAccount,
        arena,
        ".{ .user_id = \"account-b\", .user_name = \"Account B\", .token = \"token-b\" }",
        "legacy login account",
    );
    try std.testing.expectEqual(@as(i32, 0), legacy.sex);
}
