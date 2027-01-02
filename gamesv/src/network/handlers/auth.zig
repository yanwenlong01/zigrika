const std = @import("std");
const proto = @import("proto");
const encryption = @import("../encryption.zig");

const Io = std.Io;
const pb = proto.pb;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;

const Message = @import("../Message.zig");
const Connection = @import("../Connection.zig");
const Account = @import("../../fs/Account.zig");
const BasicInfo = @import("../../fs/BasicInfo.zig");
const Assets = @import("../../data/Assets.zig");
const RoleHelper = @import("../../logic/helpers/role.zig");
const file_util = @import("../../fs/file_util.zig");
const FileSystem = @import("common").FileSystem;

const proto_key_type: i32 = 2;
const reconnect_token_bytes = 32;

pub const PendingReconnect = struct {
    rpc_id: u16,
    last_server_seq_no: i32,
};

pub fn handleAuthGroupRequest(
    message: Message,
    conn: *Connection,
    fs: *FileSystem,
    assets: *const Assets,
    gpa: Allocator,
    io: Io,
    player_id: *?i32,
    enter: *bool,
    pending_reconnect: *?PendingReconnect,
) !void {
    if (std.meta.activeTag(message.header) != .request) return error.InvalidMessageType;
    const auth_message_type = std.enums.fromInt(AuthMessageType, message.header.request.msg_id) orelse return error.UnexpectedMessageId;

    switch (auth_message_type) {
        inline else => |msg| {
            inline for (comptime std.meta.declarations(@This())) |decl| {
                switch (@typeInfo(@TypeOf(@field(@This(), decl.name)))) {
                    .@"fn" => |f| {
                        if (f.params.len != 6) continue;
                        const Context = f.params[0].type.?;
                        if (!@hasDecl(Context, "Request")) continue;

                        if (comptime !std.mem.eql(u8, @tagName(msg), @typeName(Context.Request)[3..])) continue;

                        var arena = ArenaAllocator.init(gpa);
                        defer arena.deinit();

                        var reader = Io.Reader.fixed(message.payload);
                        const request = try proto.decodeMessage(&reader, arena.allocator(), Context.Request, proto.pb_desc);

                        try @field(@This(), decl.name)(.{
                            .rpc_id = message.header.request.rpc_id,
                            .request = request,
                            .conn = conn,
                            .player_id = player_id,
                            .enter = enter,
                            .pending_reconnect = pending_reconnect,
                        }, arena.allocator(), fs, assets, gpa, io);
                    },
                    else => {},
                }
            }
        },
    }
}

const AuthMessageType = blk: {
    var names: []const []const u8 = &.{};

    for (std.meta.declarations(@This())) |decl| {
        switch (@typeInfo(@TypeOf(@field(@This(), decl.name)))) {
            .@"fn" => |f| {
                if (f.params.len != 6) continue;
                const Context = f.params[0].type.?;

                if (!@hasDecl(Context, "Request")) continue;

                names = names ++ .{@typeName(Context.Request)[3..]};
            },
            else => {},
        }
    }

    var msg_ids: [names.len]u16 = @splat(0);
    for (names, 0..) |name, i| {
        msg_ids[i] = @field(proto.pb_desc, name).msg_id;
    }

    break :blk @Enum(u16, .exhaustive, names, &msg_ids);
};

fn AuthContext(comptime R: type) type {
    return struct {
        pub const Request = R;

        rpc_id: u16,
        request: Request,
        conn: *Connection,
        player_id: *?i32,
        enter: *bool,
        pending_reconnect: *?PendingReconnect,

        pub fn respond(ac: @This(), gpa: Allocator, io: Io, response: anytype) !void {
            try ac.conn.respond(gpa, io, ac.rpc_id, response);
        }
    };
}

pub fn handleProtoKeyRequest(ac: AuthContext(pb.ProtoKeyRequest), arena: Allocator, fs: *FileSystem, _: *const Assets, gpa: Allocator, io: Io) !void {
    const log = std.log.scoped(.proto_key);
    log.debug("request: {}", .{ac.request});

    var session_key: [32]u8 = undefined;
    Io.random(fs.io, &session_key);

    const public_key_der = try fs.readFile(arena, "gateway/client_public_key.der") orelse return error.NoClientPublicKey;

    var encrypted_key: [encryption.pkcsv1_5_padded_size]u8 = undefined;
    try encryption.rsaEncrypt(public_key_der, session_key[0..], encrypted_key[0..], fs.io);

    try ac.respond(gpa, io, pb.ProtoKeyResponse{
        .Type = proto_key_type,
        .Key = encrypted_key[0..],
    });

    ac.conn.session_key = session_key;
}

fn hasPersistedPlayerEntries(entry_count: usize) bool {
    return entry_count != 0;
}

/// A failed streaming write to a new profile may leave a truncated prefix on
/// disk. Only classify a strictly shorter prefix as partial; a complete write
/// or unrelated existing content must never be removed by this recovery path.
fn isPartialInitialProfileWrite(current: []const u8, intended: []const u8) bool {
    return current.len < intended.len and std.mem.startsWith(u8, intended, current);
}

test "initial profile write cleanup recognizes only a truncated intended prefix" {
    try std.testing.expect(isPartialInitialProfileWrite("", "complete profile"));
    try std.testing.expect(isPartialInitialProfileWrite("complete", "complete profile"));
    try std.testing.expect(!isPartialInitialProfileWrite("complete profile", "complete profile"));
    try std.testing.expect(!isPartialInitialProfileWrite("other data", "complete profile"));
    try std.testing.expect(!isPartialInitialProfileWrite("complete profile plus", "complete profile"));
}

test "nested player save directories count as persisted player state" {
    try std.testing.expect(!hasPersistedPlayerEntries(0));
    try std.testing.expect(hasPersistedPlayerEntries(1));
}

fn playerHasPersistedFiles(fs: *FileSystem, arena: Allocator, player_id: i32) !bool {
    const player_dir = try std.fmt.allocPrint(arena, "player/{d}", .{player_id});
    const dir = try fs.readDir(player_dir) orelse return false;
    defer dir.deinit();

    // A player directory containing only subdirectories is still persisted
    // state (for example, role/<id> records). Treating it as empty would let
    // first-login initialization create a fresh basic_info profile beside
    // existing character data, masking an incomplete/corrupt save as a new
    // player. Any entry therefore blocks first-time profile materialization.
    return hasPersistedPlayerEntries(dir.entries.len);
}

fn loginGender(account_gender: i32, existing_profile_gender: ?i32) i32 {
    // A persisted player profile is authoritative. Older login-account files
    // predate the optional sex field and deserialize it as zero; that legacy
    // default must not override a valid gender already stored in basic_info.
    return existing_profile_gender orelse account_gender;
}

test "existing player profile gender takes precedence over legacy login-account default" {
    try std.testing.expectEqual(@as(i32, 23), loginGender(0, 23));
    try std.testing.expectEqual(@as(i32, 17), loginGender(17, null));
}

pub fn handleLoginRequest(ac: AuthContext(pb.LoginRequest), arena: Allocator, fs: *FileSystem, assets: *const Assets, gpa: Allocator, io: Io) !void {
    const log = std.log.scoped(.login);
    log.debug("login request: account_present: {}", .{ac.request.Account.len != 0});

    // Serialize account-link resolution and first-profile materialization as
    // one transaction. Otherwise a concurrent login can retain a player ID
    // whose newly-created link was rolled back by the other request.
    try fs.account_lock.lock(fs.io);
    var account_lock_held = true;
    defer if (account_lock_held) fs.account_lock.unlock(fs.io);

    const account = try Account.loadOrCreateLocked(arena, fs, ac.request.Account, ac.request.Token);

    // Materialize the initial profile only when no profile exists. Existing
    // profiles remain authoritative, including legacy accounts whose login
    // record predates the optional sex field and therefore defaults to zero.
    const basic_info_path = try std.fmt.allocPrint(arena, "player/{}/basic_info", .{account.player_id});
    const existing_basic_info = fs.readFile(arena, basic_info_path) catch |err| {
        Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
            log.err("failed to roll back new account link after basic-info read failure: {t}", .{rollback_err});
        };
        return err;
    };
    const persisted_gender = if (existing_basic_info) |data| blk: {
        const existing = file_util.parseZon(BasicInfo, arena, data, basic_info_path) catch |err| {
            // A newly-created account link must not survive a failed parse of
            // pre-existing player data. Otherwise the next login would bind
            // the account permanently to a player whose profile cannot load.
            Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
                log.err("failed to roll back new account link after basic-info parse failure: {t}", .{rollback_err});
            };
            return err;
        };
        break :blk existing.attributes.sex;
    } else null;
    const selected_gender = loginGender(account.sex, persisted_gender);
    if (!RoleHelper.hasMainRoleForGender(assets, selected_gender)) {
        log.warn("login rejected for player candidate {d}: no protagonist role config for gender {d}", .{ account.player_id, selected_gender });
        Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
            log.err("failed to roll back new account link after invalid protagonist selection: {t}", .{rollback_err});
        };
        try ac.respond(gpa, io, pb.LoginResponse{
            .ErrorCode = .RequestParamError,
        });
        return;
    }

    if (existing_basic_info == null) {
        const has_persisted_data = playerHasPersistedFiles(fs, arena, account.player_id) catch |err| {
            Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
                log.err("failed to roll back new account link after player-state inspection failure: {t}", .{rollback_err});
            };
            return err;
        };
        if (has_persisted_data) {
            Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
                log.err("failed to roll back new account link for incomplete player state: {t}", .{rollback_err});
            };
            return error.MissingPlayerBasicInfo;
        }

        const basic_info = BasicInfo.newPlayer(selected_gender);
        const serialized = file_util.serializeZon(arena, basic_info) catch |err| {
            Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
                log.err("failed to roll back new account link after profile serialization failure: {t}", .{rollback_err});
            };
            return err;
        };
        fs.writeFile(basic_info_path, serialized) catch |err| {
            // writeFile may have created a truncated file before returning an
            // I/O error. This path was confirmed absent immediately above, so
            // remove it only when its bytes are a strict prefix of this exact
            // initial-profile payload. Never delete a complete or unrelated file.
            if (fs.readFile(arena, basic_info_path)) |maybe_partial| {
                if (maybe_partial) |partial| {
                    if (isPartialInitialProfileWrite(partial, serialized)) {
                        fs.deleteFile(basic_info_path) catch |cleanup_err| {
                            log.err("failed to remove partial initial profile {s}: {t}", .{ basic_info_path, cleanup_err });
                        };
                    }
                }
            } else |read_err| {
                log.err("failed to inspect initial profile after write failure: {t}", .{read_err});
            }

            Account.rollbackNewLinkLocked(arena, fs, ac.request.Account, account) catch |rollback_err| {
                log.err("failed to roll back new account link after profile write failure: {t}", .{rollback_err});
            };
            return err;
        };
    }

    const reconnect_token = try issueReconnectToken(arena, fs, account.player_id);
    log.info("login accepted for player {d}, gender {d}, existing_profile: {}", .{ account.player_id, selected_gender, existing_basic_info != null });
    fs.account_lock.unlock(fs.io);
    account_lock_held = false;
    ac.player_id.* = account.player_id;
    try ac.respond(gpa, io, pb.LoginResponse{
        .ReconnectToken = reconnect_token,
        .Timestamp = Io.Clock.real.now(fs.io).toMilliseconds(),
    });
}

pub fn handleReconnectRequest(ac: AuthContext(pb.ReconnectRequest), arena: Allocator, fs: *FileSystem, _: *const Assets, gpa: Allocator, io: Io) !void {
    const log = std.log.scoped(.reconnect);
    log.debug("reconnect request: player_id: {}, last_server_seq_no: {}, token_present: {}", .{ ac.request.PlayerId, ac.request.LastSvrSeqNo, ac.request.ReconnectToken.len != 0 });

    if (ac.request.PlayerId <= 0) {
        try ac.respond(gpa, io, pb.ReconnectResponse{
            .ErrorCode = .ErrReconnectGwgetGatePlayerFailed,
            .Timestamp = Io.Clock.real.now(fs.io).toMilliseconds(),
            .IsPermittedSilentLogin = true,
        });
        return;
    }

    const basic_info_path = try std.fmt.allocPrint(arena, "player/{}/basic_info", .{ac.request.PlayerId});
    if (try fs.readFile(arena, basic_info_path) == null) {
        try ac.respond(gpa, io, pb.ReconnectResponse{
            .ErrorCode = .ErrReconnectGwgetGatePlayerFailed,
            .Timestamp = Io.Clock.real.now(fs.io).toMilliseconds(),
            .IsPermittedSilentLogin = true,
        });
        return;
    }

    if (!try validateReconnectToken(arena, fs, ac.request.PlayerId, ac.request.ReconnectToken)) {
        try ac.respond(gpa, io, pb.ReconnectResponse{
            .ErrorCode = .ErrReconnectGwgetGatePlayerFailed,
            .Timestamp = Io.Clock.real.now(fs.io).toMilliseconds(),
            .IsPermittedSilentLogin = true,
        });
        return;
    }

    log.info("reconnect accepted for player {d}", .{ac.request.PlayerId});
    ac.player_id.* = ac.request.PlayerId;
    ac.enter.* = true;
    ac.pending_reconnect.* = .{
        .rpc_id = ac.rpc_id,
        .last_server_seq_no = ac.request.LastSvrSeqNo,
    };
}

fn hasAuthenticatedPlayer(player_id: ?i32) bool {
    return if (player_id) |id| id > 0 else false;
}

test "enter-game transition requires an authenticated positive player ID" {
    try std.testing.expect(!hasAuthenticatedPlayer(null));
    try std.testing.expect(!hasAuthenticatedPlayer(0));
    try std.testing.expect(!hasAuthenticatedPlayer(-1));
    try std.testing.expect(hasAuthenticatedPlayer(12345));
}

pub fn handleEnterGameRequest(ac: AuthContext(pb.EnterGameRequest), _: Allocator, _: *FileSystem, _: *const Assets, gpa: Allocator, io: Io) !void {
    const log = std.log.scoped(.enter_game);
    log.debug("request: {}", .{ac.request});

    if (!hasAuthenticatedPlayer(ac.player_id.*)) {
        try ac.respond(gpa, io, pb.EnterGameResponse{
            .ErrorCode = .InvalidUserId,
        });
        return;
    }

    log.info("enter-game request accepted for authenticated player {d}", .{ac.player_id.*.?});
    ac.enter.* = true; // switch state
    try ac.respond(gpa, io, pb.EnterGameResponse{
        .ErrorCode = .Success,
    });
}

fn issueReconnectToken(arena: Allocator, fs: *FileSystem, player_id: i32) ![]const u8 {
    var random: [reconnect_token_bytes]u8 = undefined;
    Io.random(fs.io, &random);

    const token_hex = std.fmt.bytesToHex(random, .lower);
    const token = try arena.dupe(u8, &token_hex);
    try fs.writeFile(try reconnectTokenPath(arena, player_id), token);
    return token;
}

fn validateReconnectToken(arena: Allocator, fs: *FileSystem, player_id: i32, token: []const u8) !bool {
    if (token.len != reconnect_token_bytes * 2) return false;
    const saved = try fs.readFile(arena, try reconnectTokenPath(arena, player_id)) orelse return false;
    return std.mem.eql(u8, saved, token);
}

fn reconnectTokenPath(arena: Allocator, player_id: i32) ![]const u8 {
    return std.fmt.allocPrint(arena, "player/{}/reconnect_token", .{player_id});
}
