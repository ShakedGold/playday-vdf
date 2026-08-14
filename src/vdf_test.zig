const std = @import("std");
const vdf = @import("vdf.zig");
const Allocator = std.mem.Allocator;
const Parser = vdf.Parser;

const Player = struct {
    name: []const u8,
    level: u32,
    hp: f32,
    alive: bool,
    class: Class = .scout,
    perks: ?[]const []const u8 = null,
};

const Class = enum { scout, soldier, pyro, heavy };

test "scalars and enums" {
    const src =
        \\"name" "shadowfox"
        \\"level" "12"
        \\"hp" "99.5"
        \\"alive" "1"
        \\"class" "pyro"
    ;
    var parsed = try vdf.parseFromSlice(Player, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("shadowfox", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 12), parsed.value.level);
    try std.testing.expectEqual(@as(f32, 99.5), parsed.value.hp);
    try std.testing.expect(parsed.value.alive);
    try std.testing.expectEqual(Class.pyro, parsed.value.class);
    try std.testing.expect(parsed.value.perks == null);
}

test "optional string list" {
    const src =
        \\"name" "x"
        \\"perks" "fast"
        \\"perks" "loud"
    ;
    const T = struct { name: []const u8, perks: ?[]const []const u8 = null };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.perks.?.len);
    try std.testing.expectEqualStrings("fast", parsed.value.perks.?[0]);
    try std.testing.expectEqualStrings("loud", parsed.value.perks.?[1]);
}

const Stats = struct {
    kills: u32,
    deaths: u32 = 0,
};

const Server = struct {
    name: []const u8,
    stats: Stats,
    region: ?Stats,
};

test "nested and optional structs" {
    const src =
        \\"name" "eu-central"
        \\"stats"
        \\{
        \\    "kills" "100"
        \\}
    ;
    var parsed = try vdf.parseFromSlice(Server, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("eu-central", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 100), parsed.value.stats.kills);
    try std.testing.expectEqual(@as(u32, 0), parsed.value.stats.deaths);
    try std.testing.expect(parsed.value.region == null);
}

const Loadout = struct {
    weapons: []const []const u8,
    ammo: []const u32,
};

test "array of scalars via repeated keys" {
    const src =
        \\"weapons" "knife"
        \\"weapons" "gun"
        \\"weapons" "bomb"
        \\"ammo" "1"
        \\"ammo" "2"
    ;
    var parsed = try vdf.parseFromSlice(Loadout, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed.value.weapons.len);
    try std.testing.expectEqualStrings("knife", parsed.value.weapons[0]);
    try std.testing.expectEqualStrings("gun", parsed.value.weapons[1]);
    try std.testing.expectEqualStrings("bomb", parsed.value.weapons[2]);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, parsed.value.ammo);
}

const Item = struct {
    name: []const u8,
    damage: u32,
};

const Inventory = struct {
    items: []Item,
};

test "array of structs via repeated keys" {
    const src =
        \\"items"
        \\{
        \\    "name" "sword"
        \\    "damage" "10"
        \\}
        \\"items"
        \\{
        \\    "name" "shield"
        \\    "damage" "5"
        \\}
    ;
    var parsed = try vdf.parseFromSlice(Inventory, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.items.len);
    try std.testing.expectEqualStrings("sword", parsed.value.items[0].name);
    try std.testing.expectEqual(@as(u32, 10), parsed.value.items[0].damage);
    try std.testing.expectEqualStrings("shield", parsed.value.items[1].name);
    try std.testing.expectEqual(@as(u32, 5), parsed.value.items[1].damage);
}

const Weapon = struct { damage: u32 };

test "string hash map of structs" {
    const src =
        \\"armory"
        \\{
        \\    "sword"
        \\    {
        \\        "damage" "10"
        \\    }
        \\    "bow"
        \\    {
        \\        "damage" "8"
        \\    }
        \\}
    ;
    const T = struct { armory: std.StringHashMap(Weapon) };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.armory.count());
    try std.testing.expectEqual(@as(u32, 10), parsed.value.armory.get("sword").?.damage);
    try std.testing.expectEqual(@as(u32, 8), parsed.value.armory.get("bow").?.damage);
}

test "string array hash map of strings" {
    const src =
        \\"meta"
        \\{
        \\    "title" "hello"
        \\    "author" "world"
        \\}
    ;
    const T = struct { meta: std.array_hash_map.String([]const u8) };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.meta.count());
    try std.testing.expectEqualStrings("hello", parsed.value.meta.get("title").?);
    try std.testing.expectEqualStrings("world", parsed.value.meta.get("author").?);
}

test "escaped strings" {
    const src =
        \\"greeting" "hi \"you\"\n\tbye"
        \\"path" "C:\\games\\valve"
    ;
    const T = struct { greeting: []const u8, path: []const u8 };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("hi \"you\"\n\tbye", parsed.value.greeting);
    try std.testing.expectEqualStrings("C:\\games\\valve", parsed.value.path);
}

test "comments and #base directives" {
    const src =
        \\// line comment
        \\/* block
        \\   comment */
        \\#base "common.vdf"
        \\"name" "x" // trailing comment
        \\/* another */ "level" "5"
    ;
    const T = struct { name: []const u8, level: u32 };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 5), parsed.value.level);
}

test "unknown keys are skipped by default" {
    const src =
        \\"known" "1"
        \\"extra" "1"
        \\"extra_block"
        \\{
        \\    "a" "1"
        \\}
        \\"extra" "2"
    ;
    const T = struct { known: u32 };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 1), parsed.value.known);
}

test "unknown keys are an error in strict mode" {
    const src = "\"known\" \"1\"\n\"extra\" \"2\"";
    const T = struct { known: u32 };
    try std.testing.expectError(
        error.UnknownField,
        vdf.parseFromSlice(T, std.testing.allocator, src, .{ .ignore_unknown_fields = false }),
    );
}

test "default values for missing fields" {
    const src = "\"name\" \"x\"";
    const T = struct {
        name: []const u8,
        count: u32 = 42,
        tag: []const u8 = "none",
    };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 42), parsed.value.count);
    try std.testing.expectEqualStrings("none", parsed.value.tag);
}

test "missing required field errors" {
    const src = "\"name\" \"x\"";
    const T = struct { name: []const u8, level: u32 };
    try std.testing.expectError(
        error.MissingField,
        vdf.parseFromSlice(T, std.testing.allocator, src, .{}),
    );
}

test "duplicate non-list field errors" {
    const src =
        \\"name" "a"
        \\"name" "b"
    ;
    const T = struct { name: []const u8 };
    try std.testing.expectError(
        error.DuplicateField,
        vdf.parseFromSlice(T, std.testing.allocator, src, .{}),
    );
}

test "invalid number errors" {
    try std.testing.expectError(
        error.InvalidNumber,
        vdf.parseFromSlice(struct { a: u32 }, std.testing.allocator, "\"a\" \"banana\"", .{}),
    );
}

test "syntax errors" {
    const T = struct { a: []const u8 };
    try std.testing.expectError(error.SyntaxError, vdf.parseFromSlice(T, std.testing.allocator, "unquoted", .{}));
    try std.testing.expectError(error.SyntaxError, vdf.parseFromSlice(T, std.testing.allocator, "\"a\" {", .{}));
    try std.testing.expectError(error.SyntaxError, vdf.parseFromSlice(T, std.testing.allocator, "\"a\"", .{}));
    try std.testing.expectError(error.SyntaxError, vdf.parseFromSlice(T, std.testing.allocator, "\"a\" \"v\" \"extra\"", .{}));
}

test "pointer field" {
    const src =
        \\"name" "x"
        \\"stats"
        \\{
        \\    "kills" "7"
        \\}
    ;
    const T = struct { name: []const u8, stats: *Stats };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value.name);
    try std.testing.expectEqual(@as(u32, 7), parsed.value.stats.kills);
}

test "fixed-size string and array" {
    const src =
        \\"code" "ABCD"
        \\"dmg" "1"
        \\"dmg" "2"
        \\"dmg" "3"
    ;
    const T = struct { code: [4]u8, dmg: [3]u32 };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, "ABCD", &parsed.value.code);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &parsed.value.dmg);
}

test "fixed-size array length mismatch" {
    const src =
        \\"dmg" "1"
        \\"dmg" "2"
        \\"dmg" "3"
        \\"dmg" "4"
    ;
    const T = struct { dmg: [3]u32 };
    try std.testing.expectError(
        error.LengthMismatch,
        vdf.parseFromSlice(T, std.testing.allocator, src, .{}),
    );
}

test "parseFromValue with scalar-only struct" {
    const src =
        \\"a" "3"
        \\"b" "0"
    ;
    const v = try vdf.parseFromValue(struct { a: u32, b: bool }, std.testing.allocator, src, .{});
    try std.testing.expectEqual(@as(u32, 3), v.a);
    try std.testing.expect(!v.b);
}

test "empty input yields defaults" {
    const T = struct { count: u32 = 7, tags: []const []const u8 };
    var parsed = try vdf.parseFromSlice(T, std.testing.allocator, "", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 7), parsed.value.count);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.tags.len);
}

test "BOM is stripped" {
    const src = "\xEF\xBB\xBF\"name\" \"x\"";
    var parsed = try vdf.parseFromSlice(struct { name: []const u8 }, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("x", parsed.value.name);
}

const Wrapped = struct {
    inner: u32,

    pub fn vdfParse(allocator: Allocator, parser: *Parser, options: vdf.ParseOptions) vdf.Error!Wrapped {
        _ = allocator;
        _ = options;
        const raw = switch (try parser.nextToken()) {
            .string => |s| s,
            else => return error.SyntaxError,
        };
        return .{ .inner = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidNumber };
    }
};

test "custom vdfParse hook" {
    const src = "\"num\" \"123\"";
    var parsed = try vdf.parseFromSlice(struct { num: Wrapped }, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u32, 123), parsed.value.num.inner);
}

const GameInfo = struct {
    game: []const u8,
    file_system: FileSystem,

    const FileSystem = struct {
        search_paths: SearchPaths,
        map_files: std.StringHashMap([]const u8),

        const SearchPaths = struct {
            game: []const []const u8,
            mod: ?[]const []const u8 = null,
        };
    };
};

test "realistic gameinfo-style VDF" {
    const src =
        \\"game" "Counter-Strike: Global Offensive"
        \\"file_system"
        \\{
        \\    "search_paths"
        \\    {
        \\        "game" "|gameinfo_path|."
        \\        "game" "|gameinfo_path|../platform"
        \\        "mod" "|gameinfo_path|../csgo"
        \\    }
        \\    "map_files"
        \\    {
        \\        "de_dust2" "maps/de_dust2.bsp"
        \\        "de_mirage" "maps/de_mirage.bsp"
        \\    }
        \\}
    ;
    var parsed = try vdf.parseFromSlice(GameInfo, std.testing.allocator, src, .{});
    defer parsed.deinit();
    const fs = parsed.value.file_system;
    try std.testing.expectEqualStrings("Counter-Strike: Global Offensive", parsed.value.game);
    try std.testing.expectEqual(@as(usize, 2), fs.search_paths.game.len);
    try std.testing.expectEqualStrings("|gameinfo_path|.", fs.search_paths.game[0]);
    try std.testing.expectEqualStrings("|gameinfo_path|../platform", fs.search_paths.game[1]);
    try std.testing.expectEqualStrings("|gameinfo_path|../csgo", fs.search_paths.mod.?[0]);
    try std.testing.expectEqual(@as(usize, 2), fs.map_files.count());
    try std.testing.expectEqualStrings("maps/de_mirage.bsp", fs.map_files.get("de_mirage").?);
}
