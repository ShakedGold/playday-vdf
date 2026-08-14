# Playday VDF (Steam file format)

NOTE: This entire repo is written entirely by AI, I did this because I could not find any implementation of a vdf parser in zigare there zig libraries that can parse VDF files, and I did not want to start a whole new project while working on playday

A Valve VDF (KeyValues) parser for Zig that deserializes directly into plain Zig structs via comptime reflection.

* Zero dependencies, requires **Zig 0.16.0+**
* Strings point into the source/arena — no NUL-terminated copies
* All owned allocations live in one arena, freed with `deinit()`
* Handles `//` and `/* */` comments, `#` directives, and UTF-8 BOMs

## Usage

```zig
const std = @import("std");
const vdf = @import("playday_vdf");

const GameInfo = struct {
    game: []const u8,
    file_system: FileSystem,

    const FileSystem = struct {
        search_paths: SearchPaths,
        map_files: std.StringHashMap([]const u8), // dynamic-key block

        const SearchPaths = struct {
            game: []const []const u8, // repeated keys -> list
            mod: ?[]const []const u8 = null, // optional, defaults to null
        };
    };
};

// Input VDF:
//   "game" "Counter-Strike: Global Offensive"
//   "file_system"
//   {
//       "search_paths"
//       {
//           "game" "|gameinfo_path|."
//           "game" "|gameinfo_path|../platform"
//       }
//       "map_files"
//       {
//           "de_dust2" "maps/de_dust2.bsp"
//       }
//   }
var gpa = std.heap.DebugAllocator(.{}){};
defer _ = gpa.deinit();
const allocator = gpa.allocator();

const source = try std.fs.cwd().readFileAlloc(allocator, "gameinfo.txt", 10 * 1024 * 1024);
defer allocator.free(source);

var parsed = try vdf.parseFromSlice(GameInfo, allocator, source, .{});
defer parsed.deinit();

std.debug.print("game: {s}\n", .{parsed.value.game});
std.debug.print("path: {s}\n", .{parsed.value.file_system.search_paths.game[0]});
std.debug.print("map:  {s}\n", .{parsed.value.file_system.map_files.get("de_dust2").?});
```

### Supported field types

* integers (`u8`..`u64`, `i8`..`i64`, `usize`, `isize`), floats, `bool`,
  and enums (matched by name or numeric tag)
* strings: `[]const u8`, `[]u8`, `[N]u8`
* nested structs
* `?T` for fields that may be missing (`null`)
* `*T` (allocated)
* `[]T` lists (repeated keys) and `[N]T` fixed lists
* string maps: `std.StringHashMap(V)` (managed), `std.StringHashMapUnmanaged(V)`,
  or `std.array_hash_map.String(V)` (unmanaged)

A field absent from the input is filled with its declared comptime default if it
has one, `null` if optional, or an empty list for slice/array fields; otherwise
the parse fails with `error.MissingField`. Keys that don't match any field are
skipped by default; pass `.ignore_unknown_fields = false` to get
`error.UnknownField` instead.

### Custom parsing

Give your type a `vdfParse(allocator, *Parser, ParseOptions) vdf.Error!T` method
to parse it yourself from raw tokens:

```zig
const Wrapped = struct {
    inner: u32,

    pub fn vdfParse(allocator: Allocator, parser: *vdf.Parser, options: vdf.ParseOptions) vdf.Error!Wrapped {
        _ = allocator;
        _ = options;
        const raw = switch (try parser.nextToken()) {
            .string => |s| s,
            else => return error.SyntaxError,
        };
        return .{ .inner = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidNumber };
    }
};
```

## Using as a library

### Add the dependency

The package's **name and module are both `playday_vdf`** — that's what you use
everywhere: the dependency key in `build.zig.zon`, `b.dependency(...)`, the
import name, and `@import("playday_vdf")`.

**From a git URL** (fetches and saves it in `build.zig.zon`):

```
zig fetch --save git+https://github.com/ShakedGold/playday_vdf
```

Because the package's `.name` is `.playday_vdf`, `zig fetch --save` saves it
under the matching key automatically:

```zig
.dependencies = .{
    .playday_vdf = .{ .url = "git+https://github.com/ShakedGold/playday_vdf", .hash = "...", },
},
```

**From a local path** — add to `.dependencies` in your `build.zig.zon`:

```zig
.dependencies = .{
    .playday_vdf = .{ .path = "../playday_vdf" }, // path to your checkout
},
```

### Wire it up in `build.zig`

```zig
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Get the dependency and its module.
    const vdf = b.dependency("playday_vdf", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "myapp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "playday_vdf", .module = vdf.module("playday_vdf") },
            },
        }),
    });
    b.installArtifact(exe);
}
```

Then `const vdf = @import("playday_vdf");` in your code.

## Building and testing

```
zig build test   # run the unit tests
zig build        # compile the module (validates it builds)
```