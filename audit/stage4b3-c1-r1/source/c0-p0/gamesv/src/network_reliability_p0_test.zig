const std = @import("std");
const proto = @import("proto");
const network = @import("network.zig");
const Connection = @import("network/Connection.zig");
const Message = @import("network/Message.zig");

const Io = std.Io;
const testing = std.testing;
const ConnectionHandle = network.ConnectionHandle;
const OwnedFrame = network.OwnedFrame;

fn jsPatchMsgId() u16 {
    return @field(proto.pb_desc, "JSPatchNotify").msg_id;
}

fn pushHeader(seq_no: u32, msg_id: u16) Message.Header {
    return .{ .push = .{ .seq_no = seq_no, .msg_id = msg_id } };
}

const TestHandle = struct {
    handle: ConnectionHandle = undefined,
    transport_work: Io.Event = .unset,
    completions_buffer: [1]*ConnectionHandle = undefined,
    completions: Io.Queue(*ConnectionHandle) = undefined,

    fn init(self: *TestHandle) void {
        self.transport_work = .unset;
        self.completions = Io.Queue(*ConnectionHandle).init(&self.completions_buffer);
        const address = Io.net.IpAddress.parseLiteral("127.0.0.1:7777") catch unreachable;
        self.handle.init(undefined, address, 0, &self.transport_work, &self.completions);
    }
};

fn decodeFrame(frame: OwnedFrame, key: ?[32]u8) !Message {
    var reader = Io.Reader.fixed(frame.bytes[3..]);
    var message = try Message.decode(&reader);
    if (key) |session_key| message.decrypt(session_key);
    return message;
}

// ---------------------------------------------------------------------------
// P0-1: Message.encodeAlloc allocation failure handling
// ---------------------------------------------------------------------------

test "stage4b3 P0-1 A-T1 protobuf encode allocation failure is not swallowed" {
    const header = pushHeader(1, jsPatchMsgId());
    // Longer than the initial 14-byte header + Allocating growth capacity, so
    // the second allocation happens while protobuf bytes are being drained.
    const long_content = "stage4b3 A-T1 protobuf encode growth must fail cleanly " ** 4;
    const message = proto.pb.JSPatchNotify{ .Content = long_content };

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.WriteFailed, Message.encodeAlloc(header, message, failing.allocator(), null));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "stage4b3 P0-1 A-T2 encryption scratch buffer OOM returns OutOfMemory" {
    const header = pushHeader(2, jsPatchMsgId());
    const key: [32]u8 = @splat(0x5a);
    const message = proto.pb.JSPatchNotify{ .Content = "stage4b3 A-T2 encryption scratch buffer" };

    // Allocation 0 is the Allocating backing buffer for the header; allocation
    // 1 is the direct gpa.alloc of the ECB writer scratch buffer.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, Message.encodeAlloc(header, message, failing.allocator(), key));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "stage4b3 P0-1 A-T3 encryption write allocation failure returns error" {
    const header = pushHeader(3, jsPatchMsgId());
    const key: [32]u8 = @splat(0x3c);
    const message = proto.pb.JSPatchNotify{ .Content = "stage4b3 A-T3 encrypted output growth failure payload " ** 3 };

    // Allocation 0: header buffer; 1: ECB scratch buffer; 2: growth of the
    // output buffer while encrypted blocks are written.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    try testing.expectError(error.WriteFailed, Message.encodeAlloc(header, message, failing.allocator(), key));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "stage4b3 P0-1 A-T4 finalize-stage output growth failure returns error" {
    const header = pushHeader(4, jsPatchMsgId());
    const key: [32]u8 = @splat(0x51);
    // Allocation 0: header buffer; 1: ECB scratch buffer.
    // Content length 112 -> protobuf plaintext is 114 bytes (field tag + len + content).
    // On x86_64 the Allocating header buffer capacity is 14 + 124 >= 138 bytes:
    // 14 header bytes + seven encrypted blocks = 126 bytes fit, so the eighth
    // block written by finish() forces the first growth. Failing that remap and
    // the fallback raw allocation injects an error inside finish().
    const message = proto.pb.JSPatchNotify{ .Content = "0123456789abcdef" ** 7 };

    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 2,
        .resize_fail_index = 0,
    });
    try testing.expectError(error.WriteFailed, Message.encodeAlloc(header, message, failing.allocator(), key));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "stage4b3 P0-1 A-T5 every allocation failure returns an error without leaks" {
    const header = pushHeader(4, jsPatchMsgId());
    const key: [32]u8 = @splat(0x77);
    const message = proto.pb.JSPatchNotify{ .Content = "stage4b3 A-T4 finalize and A-T5 leak-free sweep payload" };

    var probe = testing.FailingAllocator.init(testing.allocator, .{});
    const encoded = try Message.encodeAlloc(header, message, probe.allocator(), key);
    probe.allocator().free(encoded);
    try testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    try testing.expect(probe.alloc_index > 0);

    var saw_out_of_memory = false;
    var saw_write_failed = false;
    for (0..probe.alloc_index) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = Message.encodeAlloc(header, message, failing.allocator(), key);
        if (result) |bytes| {
            failing.allocator().free(bytes);
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.OutOfMemory => saw_out_of_memory = true,
            error.WriteFailed => saw_write_failed = true,
            else => return err,
        }
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
    try testing.expect(saw_out_of_memory);
    try testing.expect(saw_write_failed);
}

test "stage4b3 P0-1 A-T6 encoded encrypted frame remains protocol compatible" {
    const header = pushHeader(5, jsPatchMsgId());
    const key: [32]u8 = @splat(0x7c);
    const bytes = try Message.encodeAlloc(
        header,
        proto.pb.JSPatchNotify{ .Content = "stage4b3 A-T6 compatible frame" },
        testing.allocator,
        key,
    );
    defer testing.allocator.free(bytes);

    try testing.expectEqual(@as(u24, @intCast(bytes.len - 3)), std.mem.readInt(u24, bytes[0..3], .little));

    var reader = Io.Reader.fixed(bytes[3..]);
    var decoded = try Message.decode(&reader);
    try testing.expectEqual(@as(u32, 5), decoded.header.getSeqNo());
    try testing.expectEqual(@as(u16, jsPatchMsgId()), decoded.header.getMessageId());
    decoded.decrypt(key);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var payload_reader = Io.Reader.fixed(decoded.payload);
    const notify = try proto.decodeMessage(
        &payload_reader,
        arena.allocator(),
        proto.pb.JSPatchNotify,
        proto.pb_desc,
    );
    try testing.expectEqualStrings("stage4b3 A-T6 compatible frame", notify.Content);
}

// ---------------------------------------------------------------------------
// P0-2: non-optional ConnectionHandle binding
// ---------------------------------------------------------------------------

test "stage4b3 P0-2 B-T1 production Connection requires a non-optional handle" {
    const fields = @typeInfo(Connection).@"struct".fields;
    try testing.expect(fields.len == 3);
    try testing.expectEqualStrings("handle", fields[0].name);
    try testing.expect(fields[0].type == *ConnectionHandle);
    try testing.expect(fields[0].default_value_ptr == null);
    inline for (fields) |field| {
        try testing.expect(!std.mem.eql(u8, field.name, "outbound"));
        try testing.expect(!std.mem.eql(u8, field.name, "transport_work"));
    }
}

test "stage4b3 P0-2 B-T2 gameplay state binds and sends through the provided handle" {
    var harness: TestHandle = undefined;
    harness.init();
    var gameplay = Connection.GameplayState.init(&harness.handle);
    try testing.expect(gameplay.connection.handle == &harness.handle);

    try gameplay.connection.respond(testing.allocator, testing.io, 3, proto.pb.HeartbeatResponse{});
    const frame = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(frame.bytes);
    const decoded = try decodeFrame(frame, null);
    try testing.expectEqual(@as(u32, 1), decoded.header.getSeqNo());
    try testing.expectEqual(@as(u16, 3), decoded.header.response.rpc_id);
}

test "stage4b3 P0-2 B-T3 send after handle close is rejected" {
    var harness: TestHandle = undefined;
    harness.init();
    var gameplay = Connection.GameplayState.init(&harness.handle);
    harness.handle.close(testing.io, .idle_timeout);

    try testing.expectError(
        error.Closed,
        gameplay.connection.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "late callback" }),
    );
    try testing.expect(harness.handle.closeReason() == .idle_timeout);
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-2 B-T4 gameplay connection does not own or outlive the handle" {
    var harness: TestHandle = undefined;
    harness.init();
    {
        var gameplay = Connection.GameplayState.init(&harness.handle);
        try gameplay.connection.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "scoped connection" });
    }
    // The Connection is gone; the handle still exists and closes cleanly.
    harness.handle.close(testing.io, .gameplay_exit);
    try testing.expect(harness.handle.closeReason() == .gameplay_exit);
    const frame = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(frame.bytes);
    const decoded = try decodeFrame(frame, null);
    try testing.expectEqual(@as(u32, 1), decoded.header.getSeqNo());
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-2 B-T5 independent handles do not share close state" {
    var first: TestHandle = undefined;
    first.init();
    var second: TestHandle = undefined;
    second.init();
    var first_conn: Connection = .{ .handle = &first.handle };
    var second_conn: Connection = .{ .handle = &second.handle };
    try testing.expect(first_conn.handle != second_conn.handle);

    try first_conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "first" });
    try second_conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "second" });
    first.handle.close(testing.io, .send_failed);

    try testing.expectError(
        error.Closed,
        first_conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "first again" }),
    );
    try testing.expect(second.handle.closeReason() == .active);
    try second_conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "second again" });
    try testing.expect(second.handle.closeReason() == .active);

    const first_frame = try first.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(first_frame.bytes);
    try testing.expectError(error.Closed, first.handle.outbound.getOne(testing.io));

    const second_frame = try second.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(second_frame.bytes);
    const third_frame = try second.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(third_frame.bytes);
}

test "stage4b3 P0-2 B-T6 test fixture initializes explicit close state" {
    var harness: TestHandle = undefined;
    harness.init();
    try testing.expect(harness.handle.closeReason() == .active);
    try testing.expect(!harness.handle.closed_event.isSet());
    try testing.expect(!harness.handle.isAuthenticated());
    try testing.expectEqual(@as(u32, 0), harness.handle.conv_id);
}

// ---------------------------------------------------------------------------
// P0-3: Connection.enqueue fail-closed behavior
// ---------------------------------------------------------------------------

test "stage4b3 P0-3 C-T1 putOne Closed fails closed and records send_failed" {
    var harness: TestHandle = undefined;
    harness.init();
    var conn: Connection = .{ .handle = &harness.handle };
    try testing.expect(harness.handle.closeReason() == .active);

    harness.handle.outbound.close(testing.io);
    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "closed queue" }),
    );
    try testing.expect(harness.handle.closeReason() == .send_failed);
    try testing.expect(harness.handle.closed_event.isSet());
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-3 C-T2 putOne Canceled closes an active handle" {
    var outbound_buffer: [1]OwnedFrame = undefined;
    var harness: TestHandle = undefined;
    harness.init();
    harness.handle.outbound = Io.Queue(OwnedFrame).init(&outbound_buffer);
    var conn: Connection = .{ .handle = &harness.handle };
    try conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "filler" });
    try testing.expect(harness.handle.closeReason() == .active);

    const Producer = struct {
        fn run(connection: *Connection, started: *Io.Event) !void {
            started.set(testing.io);
            try connection.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "blocked then canceled" });
        }
    };
    var started: Io.Event = .unset;
    var producer = testing.io.concurrent(Producer.run, .{ &conn, &started }) catch
        testing.io.async(Producer.run, .{ &conn, &started });
    try started.wait(testing.io);

    try testing.expectError(error.Canceled, producer.cancel(testing.io));
    try testing.expect(harness.handle.closeReason() == .send_failed);
    try testing.expect(harness.handle.closed_event.isSet());

    const filler = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(filler.bytes);
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "after cancel" }),
    );
}

test "stage4b3 P0-3 C-T3 closing handle wakes blocked producer and keeps first reason" {
    var outbound_buffer: [1]OwnedFrame = undefined;
    var harness: TestHandle = undefined;
    harness.init();
    harness.handle.outbound = Io.Queue(OwnedFrame).init(&outbound_buffer);
    var conn: Connection = .{ .handle = &harness.handle };
    try conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "filler" });

    const Producer = struct {
        fn run(connection: *Connection, started: *Io.Event) !void {
            started.set(testing.io);
            try connection.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "blocked" });
        }
    };
    var started: Io.Event = .unset;
    var producer = testing.io.concurrent(Producer.run, .{ &conn, &started }) catch
        testing.io.async(Producer.run, .{ &conn, &started });
    try started.wait(testing.io);

    harness.handle.close(testing.io, .idle_timeout);
    try testing.expectError(error.Closed, producer.await(testing.io));
    try testing.expect(harness.handle.closeReason() == .idle_timeout);

    const filler = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(filler.bytes);
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-3 C-T4 queued frame persists after immediate close without new sends" {
    var harness: TestHandle = undefined;
    harness.init();
    var conn: Connection = .{ .handle = &harness.handle };
    try conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "queued before close" });
    try testing.expect(!harness.handle.closed_event.isSet());

    harness.handle.close(testing.io, .shutdown);
    try testing.expect(harness.handle.closeReason() == .shutdown);
    try testing.expect(harness.handle.closed_event.isSet());
    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "after close" }),
    );

    const frame = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(frame.bytes);
    const decoded = try decodeFrame(frame, null);
    try testing.expectEqual(@as(u32, 1), decoded.header.getSeqNo());
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-3 C-T5 frame taken by transport is unaffected by later close" {
    var harness: TestHandle = undefined;
    harness.init();
    var conn: Connection = .{ .handle = &harness.handle };
    try conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "taken by transport" });
    const taken = try harness.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(taken.bytes);

    harness.handle.close(testing.io, .transport_error);
    try testing.expect(harness.handle.closeReason() == .transport_error);
    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "after transport took frame" }),
    );

    const decoded = try decodeFrame(taken, null);
    try testing.expectEqual(@as(u32, 1), decoded.header.getSeqNo());
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-3 C-T6 death response encode failure rejects later EntityRemoveNotify" {
    var harness: TestHandle = undefined;
    harness.init();
    var conn: Connection = .{ .handle = &harness.handle };
    conn.session_key = @splat(0x42);

    const death_response = proto.pb.CombatSendPackResponse{
        .ErrorCode = .Success,
        .ReceivePackNotify = .{ .Data = .empty },
    };
    // Allocation 0 is the header buffer; allocation 1 is the encryption scratch buffer.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(error.OutOfMemory, conn.respond(failing.allocator(), testing.io, 4242, death_response));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try testing.expect(harness.handle.closeReason() == .send_failed);
    try testing.expect(harness.handle.closed_event.isSet());

    const remove_notify = proto.pb.EntityRemoveNotify{
        .IsRemove = true,
        .RemoveInfos = .empty,
    };
    try testing.expectError(error.Closed, conn.push(testing.allocator, testing.io, remove_notify));
    try testing.expectError(error.Closed, harness.handle.outbound.getOne(testing.io));
}

test "stage4b3 P0-3 C-T7 first close reason is never overwritten" {
    var harness: TestHandle = undefined;
    harness.init();
    var conn: Connection = .{ .handle = &harness.handle };
    harness.handle.outbound.close(testing.io);
    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "fail once" }),
    );
    try testing.expect(harness.handle.closeReason() == .send_failed);

    harness.handle.close(testing.io, .gameplay_exit);
    harness.handle.close(testing.io, .idle_timeout);
    try testing.expect(harness.handle.closeReason() == .send_failed);

    try testing.expectError(
        error.Closed,
        conn.push(testing.allocator, testing.io, proto.pb.JSPatchNotify{ .Content = "after first close reason" }),
    );
    try testing.expect(harness.handle.closeReason() == .send_failed);
}

test "stage4b3 P0-3 C-T8 failure on player A does not close player B" {
    var first: TestHandle = undefined;
    first.init();
    var second: TestHandle = undefined;
    second.init();
    var first_conn: Connection = .{ .handle = &first.handle };
    var second_conn: Connection = .{ .handle = &second.handle };
    first_conn.session_key = @splat(0x11);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    try testing.expectError(
        error.OutOfMemory,
        first_conn.push(failing.allocator(), testing.io, proto.pb.JSPatchNotify{ .Content = "player A failure" }),
    );
    try testing.expect(failing.has_induced_failure);
    try testing.expect(first.handle.closeReason() == .send_failed);
    try testing.expectError(error.Closed, first.handle.outbound.getOne(testing.io));

    try testing.expect(second.handle.closeReason() == .active);
    try second_conn.respond(testing.allocator, testing.io, 2, proto.pb.HeartbeatResponse{});
    try testing.expect(second.handle.closeReason() == .active);

    const frame = try second.handle.outbound.getOne(testing.io);
    defer testing.allocator.free(frame.bytes);
    const decoded = try decodeFrame(frame, null);
    try testing.expectEqual(@as(u16, 2), decoded.header.response.rpc_id);
}
