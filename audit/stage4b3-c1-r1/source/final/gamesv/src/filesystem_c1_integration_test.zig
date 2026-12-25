const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const common = @import("common");
const FileSystem = common.FileSystem;
const Scene = @import("logic/Scene.zig");
const scene_handlers = @import("logic/handlers/scene.zig");

const io = testing.io;

const TempRoot = struct {
    tmp: testing.TmpDir,

    fn init() TempRoot {
        return .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    }

    fn cleanup(self: *TempRoot) void {
        self.tmp.cleanup();
    }

    fn absolutePath(self: *TempRoot, buf: []u8) ![]const u8 {
        const n = try self.tmp.dir.realPath(io, buf);
        return buf[0..n];
    }
};

fn openFs(root: *TempRoot) !FileSystem {
    var buf: [1024]u8 = undefined;
    return try FileSystem.init(testing.allocator, io, try root.absolutePath(&buf));
}

fn readDiskAlloc(root: *TempRoot, rel: []const u8) !?[]u8 {
    var file = root.tmp.dir.openFile(io, rel, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    var reader = file.reader(io, "");
    return try reader.interface.allocRemaining(testing.allocator, .unlimited);
}

fn expectDisk(root: *TempRoot, rel: []const u8, expected: []const u8) !void {
    const data = (try readDiskAlloc(root, rel)) orelse return error.TestExpectedFileOnDisk;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

fn expectDiskAbsent(root: *TempRoot, rel: []const u8) !void {
    if (try readDiskAlloc(root, rel)) |data| {
        testing.allocator.free(data);
        return error.TestUnexpectedFileOnDisk;
    }
}

fn expectRead(fs: *FileSystem, path: []const u8, expected: []const u8) !void {
    const data = (try fs.readFile(testing.allocator, path)) orelse return error.TestExpectedFile;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

fn expectReadNull(fs: *FileSystem, path: []const u8) !void {
    if (try fs.readFile(testing.allocator, path)) |data| {
        testing.allocator.free(data);
        return error.TestExpectedNull;
    }
}

test "C1-I01 Scene.clear_entities uses FileSystem root and clears entity cache" {
    var root = TempRoot.init();
    defer root.cleanup();
    var decoy = TempRoot.init();
    defer decoy.cleanup();
    var fs = try openFs(&root);
    defer fs.deinit();

    // Real state under custom root.
    try fs.writeFile("player/1/scene/2/instance", "scene-instance");
    try fs.writeFile("player/1/scene/2/entity/3/config", "e3");
    try fs.writeFile("player/1/scene/2/entity/10/config", "e10");
    try fs.writeFile("player/1/scene/2/entity/next", "11");
    try fs.writeFile("player/1/scene/20/entity/3/config", "other-scene");
    try expectRead(&fs, "player/1/scene/2/entity/3/config", "e3");
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "e10");
    try expectRead(&fs, "player/1/scene/2/entity/next", "11");

    // Decoy tree that would be hit if any code fell back to cwd "state".
    try decoy.tmp.dir.createDirPath(io, "player/1/scene/2/entity/3");
    {
        const f = try decoy.tmp.dir.createFile(io, "player/1/scene/2/entity/3/config", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "decoy-must-survive");
    }

    var scene: Scene = undefined;
    scene.player_id = 1;
    scene.instance_id = 2;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try Scene.clear_entities(&scene, &arena, &fs);

    try expectDiskAbsent(&root, "player/1/scene/2/entity/3/config");
    try expectDiskAbsent(&root, "player/1/scene/2/entity/10/config");
    try expectDiskAbsent(&root, "player/1/scene/2/entity/next");
    try expectReadNull(&fs, "player/1/scene/2/entity/3/config");
    try expectReadNull(&fs, "player/1/scene/2/entity/10/config");
    try testing.expect(!try fs.debugCacheContains("player/1/scene/2/entity/3/config"));
    try testing.expect(!try fs.debugCacheContains("player/1/scene/2/entity/10/config"));

    // Sibling scene and scene metadata files are not part of the entity dir.
    try expectDisk(&root, "player/1/scene/2/instance", "scene-instance");
    try expectDisk(&root, "player/1/scene/20/entity/3/config", "other-scene");
    try expectRead(&fs, "player/1/scene/20/entity/3/config", "other-scene");

    // Decoy untouched.
    try expectDisk(&decoy, "player/1/scene/2/entity/3/config", "decoy-must-survive");
}

test "C1-I02 Scene.delete removes only the target entity and its cache" {
    var root = TempRoot.init();
    defer root.cleanup();
    var decoy = TempRoot.init();
    defer decoy.cleanup();
    var fs = try openFs(&root);
    defer fs.deinit();

    try fs.writeFile("player/1/scene/2/entity/3/config", "target");
    try fs.writeFile("player/1/scene/2/entity/10/config", "neighbor-ten");
    try expectRead(&fs, "player/1/scene/2/entity/3/config", "target");
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "neighbor-ten");

    try decoy.tmp.dir.createDirPath(io, "player/1/scene/2/entity/3");
    {
        const f = try decoy.tmp.dir.createFile(io, "player/1/scene/2/entity/3/config", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "decoy");
    }

    try Scene.delete(&fs, 1, 2, 3);

    try expectDiskAbsent(&root, "player/1/scene/2/entity/3/config");
    try expectReadNull(&fs, "player/1/scene/2/entity/3/config");
    try testing.expect(!try fs.debugCacheContains("player/1/scene/2/entity/3/config"));

    // Adjacent entity id 10 (string prefix) must remain intact.
    try expectDisk(&root, "player/1/scene/2/entity/10/config", "neighbor-ten");
    try expectRead(&fs, "player/1/scene/2/entity/10/config", "neighbor-ten");
    try testing.expect(try fs.debugCacheContains("player/1/scene/2/entity/10/config"));

    // Deleting a missing entity is idempotent.
    try Scene.delete(&fs, 1, 2, 999);

    try expectDisk(&decoy, "player/1/scene/2/entity/3/config", "decoy");
}

test "C1-I03 has_scene_data reflects the FileSystem root, not cwd or argv fallback" {
    var root = TempRoot.init();
    defer root.cleanup();
    var decoy = TempRoot.init();
    defer decoy.cleanup();
    var fs = try openFs(&root);
    defer fs.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Decoy has scene data for player 1; real root does not.
    try decoy.tmp.dir.createDirPath(io, "player/1/scene/2");
    {
        const f = try decoy.tmp.dir.createFile(io, "player/1/scene/2/instance", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "decoy-instance");
    }
    try testing.expect(!(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1)));

    // Once real root has player/1/scene/<id> directory, result becomes true.
    try fs.writeFile("player/1/scene/2/instance", "i");
    try testing.expect(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1));

    // A scene directory that only contains files is not a persisted scene.
    try fs.writeFile("player/2/scene/only-file", "x");
    try testing.expect(!(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 2)));

    // Another player id is independent.
    try testing.expect(!(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 3)));

    // Removing the scene tree flips result back to false.
    try fs.deleteTree("player/1/scene");
    try testing.expect(!(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1)));

    // The decoy remains unchanged throughout.
    try expectDisk(&decoy, "player/1/scene/2/instance", "decoy-instance");
}

test "C1-I04 clear_entities, Scene.delete and has_scene_data share one hierarchy" {
    var root = TempRoot.init();
    defer root.cleanup();
    var fs = try openFs(&root);
    defer fs.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var data_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    var entity_dir_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    var entity_buf: [FileSystem.max_state_path_bytes]u8 = undefined;
    const scene_data_dir = try FileSystem.sceneDataDirPath(&data_buf, 1);
    const entity_dir = try FileSystem.sceneEntityDirPath(&entity_dir_buf, 1, 2);
    const entity3_dir = try FileSystem.entityDirPath(&entity_buf, 1, 2, 3);

    try fs.writeFile("player/1/scene/2/instance", "i");
    try fs.writeFile("player/1/scene/2/entity/3/config", "e3");
    try fs.writeFile("player/1/scene/2/entity/4/config", "e4");
    try expectRead(&fs, "player/1/scene/2/entity/3/config", "e3");

    try testing.expect(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1));
    try testing.expect(std.mem.startsWith(u8, entity3_dir, entity_dir));
    try testing.expect(std.mem.startsWith(u8, entity_dir, scene_data_dir));

    // Scene.delete removes one entity dir only.
    try Scene.delete(&fs, 1, 2, 3);
    try expectDiskAbsent(&root, "player/1/scene/2/entity/3/config");
    try expectDisk(&root, "player/1/scene/2/entity/4/config", "e4");
    try testing.expect(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1));

    // clear_entities removes the whole entity subtree while scene data remains.
    var scene: Scene = undefined;
    scene.player_id = 1;
    scene.instance_id = 2;
    try Scene.clear_entities(&scene, &arena, &fs);
    try expectDiskAbsent(&root, "player/1/scene/2/entity/4/config");
    try expectDisk(&root, "player/1/scene/2/instance", "i");
    try testing.expect(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1));

    // Removing the scene directory itself makes has_scene_data false.
    try fs.deleteTree("player/1/scene/2");
    try testing.expect(!(try scene_handlers.TestHooks.hasSceneData(&fs, arena.allocator(), 1)));
}
