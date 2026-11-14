//! Valve VDF (KeyValues) parser that deserializes into plain Zig structs via
//! comptime reflection.
//!
//! VDF is Valve's text config format:
//!
//! ```text
//! "key" "value"
//! "block"
//! {
//!     "nested" "value"
//! }
//! ```
//!
//! A "value" is a single quoted string or a `{ ... }` block. Lists are
//! expressed by repeating the same key:
//!
//! ```text
//! "item" { "name" "sword" }
//! "item" { "name" "shield" }
//! ```
//!
//! # Supported field types
//!
//!  * integers (`u8`..`u64`, `i8`..`i64`, `usize`, `isize`), floats, `bool`,
//!    and enums (matched by name or numeric tag)
//!  * strings: `[]const u8`, `[]u8`, `[N]u8`
//!  * nested structs
//!  * `?T` for fields that may be missing (`null`)
//!  * `*T` (allocated)
//!  * `[]T` lists (repeated keys) and `[N]T` fixed lists
//!  * string maps for `{ ... }` blocks with dynamic keys:
//!    `std.StringHashMap(V)` (managed), `std.StringHashMapUnmanaged(V)`, or
//!    `std.array_hash_map.String(V)` (unmanaged)
//!
//! A field that is absent from the input is filled with its declared comptime
//! default if it has one, `null` if it is an optional, or an empty list for
//! slice/array fields; otherwise the parse fails with `error.MissingField`.
//! Keys that don't match any field are skipped unless
//! `ParseOptions.ignore_unknown_fields` is set to `false`.
//!
//! Strings parsed via `parseFromSlice` are copied into the arena and never
//! NUL-terminated. All allocations live in the arena returned by
//! `parseFromSlice` and are freed by `Parsed(T).deinit`.
//!
//! Usage:
//!
//! ```zig
//! const parsed = try vdf.parseFromSlice(Config, allocator, source, .{});
//! defer parsed.deinit();
//! std.debug.print("{s}", .{parsed.value.title});
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    SyntaxError,
    InvalidNumber,
    InvalidEnumTag,
    Overflow,
    LengthMismatch,
    MissingField,
    DuplicateField,
    UnknownField,
    UnsupportedType,
    OutOfMemory,
};

pub const ParseOptions = struct {
    /// If `false`, keys that do not match a struct field produce
    /// `error.UnknownField` instead of being skipped.
    ignore_unknown_fields: bool = true,
};

const Token = union(enum) {
    string: []const u8,
    lbrace,
    rbrace,
    eof,
};

/// Streaming tokenizer used by the parser. Exposed so custom `vdfParse`
/// implementations can read tokens directly.
pub const Parser = struct {
    source: []const u8,
    pos: usize = 0,
    peeked: ?Token = null,
    /// Byte offset where the most recent error was detected (diagnostics).
    err_pos: usize = 0,
    /// When set, string values and map keys are copied into `allocator` so the
    /// parse result does not alias the source. `parseFromSlice` enables this;
    /// `parseFromValue` leaves it off so strings borrow the source.
    dupe_strings: bool = false,

    pub fn init(source: []const u8) Parser {
        var p = Parser{ .source = source };
        if (std.mem.startsWith(u8, source, "\xEF\xBB\xBF")) p.pos = 3;
        return p;
    }

    pub fn nextToken(self: *Parser) Error!Token {
        if (self.peeked) |tok| {
            self.peeked = null;
            return tok;
        }
        return self.scan();
    }

    pub fn peekToken(self: *Parser) Error!Token {
        if (self.peeked == null) self.peeked = try self.scan();
        return self.peeked.?;
    }

    fn scan(self: *Parser) Error!Token {
        try self.skipWhitespaceAndComments();
        if (self.pos >= self.source.len) return .eof;
        switch (self.source[self.pos]) {
            '{' => {
                self.pos += 1;
                return .lbrace;
            },
            '}' => {
                self.pos += 1;
                return .rbrace;
            },
            '"' => return self.scanString(),
            else => {
                self.err_pos = self.pos;
                return error.SyntaxError;
            },
        }
    }

    fn skipWhitespaceAndComments(self: *Parser) Error!void {
        while (self.pos < self.source.len) {
            switch (self.source[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                '/' => {
                    if (self.pos + 1 >= self.source.len) return;
                    if (self.source[self.pos + 1] == '/') {
                        while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
                    } else if (self.source[self.pos + 1] == '*') {
                        self.pos += 2;
                        var closed = false;
                        while (self.pos + 1 < self.source.len) {
                            if (self.source[self.pos] == '*' and self.source[self.pos + 1] == '/') {
                                self.pos += 2;
                                closed = true;
                                break;
                            }
                            self.pos += 1;
                        }
                        if (!closed) {
                            self.err_pos = self.pos;
                            return error.SyntaxError;
                        }
                    } else return;
                },
                // `#base "file.vdf"` directives and similar are skipped.
                '#' => {
                    while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
                },
                else => return,
            }
        }
    }

    fn scanString(self: *Parser) Error!Token {
        std.debug.assert(self.pos < self.source.len and self.source[self.pos] == '"');
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.source.len) {
            switch (self.source[self.pos]) {
                '\\' => {
                    if (self.pos + 1 >= self.source.len) break;
                    self.pos += 2;
                },
                '"' => {
                    const slice = self.source[start..self.pos];
                    self.pos += 1;
                    return .{ .string = slice };
                },
                else => self.pos += 1,
            }
        }
        self.err_pos = self.pos;
        return error.SyntaxError;
    }
};

/// Decodes VDF escape sequences (`\n`, `\t`, `\"`, `\\`, ...). Returns the
/// input unchanged (no allocation) when it contains no backslashes; otherwise
/// the decoded result is a fresh allocation owned by `allocator`.
pub fn unescape(allocator: Allocator, raw: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            switch (raw[i + 1]) {
                'n' => try buf.append(allocator, '\n'),
                't' => try buf.append(allocator, '\t'),
                'r' => try buf.append(allocator, '\r'),
                else => try buf.append(allocator, raw[i + 1]),
            }
            i += 2;
        } else {
            try buf.append(allocator, raw[i]);
            i += 1;
        }
    }
    return buf.toOwnedSlice(allocator);
}

inline fn isStringMap(comptime T: type) bool {
    return @hasDecl(T, "KV") and @hasDecl(T, "get") and (@hasDecl(T, "put") or @hasDecl(T, "count"));
}

fn mapValueType(comptime T: type) type {
    const info = @typeInfo(@field(T, "KV")).@"struct";
    inline for (info.field_names, info.field_types) |fName, fType| {
        if (std.mem.eql(u8, fName, "value")) return fType;
    }
    @compileError("vdf: " ++ @typeName(T) ++ " is not a string-keyed map");
}

inline fn isUnmanagedMap(comptime T: type) bool {
    return @hasDecl(T, "empty");
}

inline fn isRepeatable(comptime T: type) bool {
    return switch (@typeInfo(unwrapOptional(T))) {
        .pointer => |pi| pi.size == .slice and pi.child != u8,
        .array => |ai| ai.child != u8,
        else => false,
    };
}

inline fn unwrapOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |oi| unwrapOptional(oi.child),
        else => T,
    };
}

const Terminator = enum { brace, eof };

/// Parses a top-level document (a list of key/value pairs with no enclosing
/// braces) into `T`. Allocations use `allocator`.
pub fn parseFromValue(comptime T: type, allocator: Allocator, source: []const u8, options: ParseOptions) Error!T {
    comptime {
        if (@typeInfo(T) != .@"struct" or isStringMap(T))
            @compileError("vdf.parseFromValue expects a plain struct type, got " ++ @typeName(T));
    }
    var parser = Parser.init(source);
    return parseTopLevel(T, &parser, allocator, options);
}

pub fn Parsed(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            self.arena.deinit();
        }
    };
}

/// Parses a VDF document into `T`, allocating all owned data in an internal
/// arena. Free everything with `Parsed(T).deinit()`.
pub fn parseFromSlice(comptime T: type, allocator: Allocator, source: []const u8, options: ParseOptions) Error!Parsed(T) {
    comptime {
        if (@typeInfo(T) != .@"struct" or isStringMap(T))
            @compileError("vdf.parseFromSlice expects a plain struct type, got " ++ @typeName(T));
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var parser = Parser.init(source);
    parser.dupe_strings = true;
    const value = try parseTopLevel(T, &parser, a, options);
    return .{ .arena = arena, .value = value };
}

/// Public entry point for custom `vdfParse` implementations and other
/// callers that already have a live parser.
pub fn parseValue(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    return parseInto(T, parser, allocator, options);
}

fn parseTopLevel(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    return parseKeyValues(T, parser, allocator, options, .eof);
}

fn parseStruct(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    if ((try parser.nextToken()) != .lbrace) return error.SyntaxError;
    return parseKeyValues(T, parser, allocator, options, .brace);
}

fn parseMap(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    if ((try parser.nextToken()) != .lbrace) return error.SyntaxError;
    const V = mapValueType(T);
    const unmanaged = isUnmanagedMap(T);
    var map: T = if (unmanaged) .empty else T.init(allocator);
    errdefer if (unmanaged) map.deinit(allocator) else map.deinit();
    while (true) {
        switch (try parser.nextToken()) {
            .rbrace => break,
            .string => |raw| {
                const key = try ownedString(allocator, raw, parser.dupe_strings);
                const value = try parseInto(V, parser, allocator, options);
                if (unmanaged) {
                    try map.put(allocator, key, value);
                } else {
                    try map.put(key, value);
                }
            },
            else => return error.SyntaxError,
        }
    }
    return map;
}

fn parseKeyValues(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions, terminator: Terminator) Error!T {
    const info = @typeInfo(T).@"struct";
    var r: T = undefined;
    var seen: [info.field_names.len]bool = @splat(false);
    var counts: [info.field_names.len]usize = @splat(0);
    inline for (info.field_names, info.field_types) |fName, fType| {
        switch (@typeInfo(unwrapOptional(fType))) {
            .pointer => |pi| if (pi.size == .slice and pi.child != u8) {
                if (@typeInfo(fType) == .optional) {
                    @field(r, fName) = null;
                } else {
                    @field(r, fName) = try allocator.alloc(pi.child, 0);
                }
            } else {},
            .array => |ai| if (ai.child != u8) {
                @field(r, fName) = std.mem.zeroes(fType);
            } else {},
            else => {},
        }
    }

    while (true) {
        switch (try parser.nextToken()) {
            .rbrace => {
                if (terminator == .brace) break else return error.SyntaxError;
            },
            .eof => {
                if (terminator == .eof) break else return error.SyntaxError;
            },
            .lbrace => return error.SyntaxError,
            .string => |raw| {
                const key = try unescape(allocator, raw);
                var matched = false;
                inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fName, fType, fAttrs, i| {
                    if (fAttrs.@"comptime")
                        @compileError("vdf: comptime field " ++ @typeName(T) ++ "." ++ fName ++ " is not supported");
                    if (std.mem.eql(u8, fName, key)) {
                        matched = true;
                        switch (@typeInfo(unwrapOptional(fType))) {
                            .pointer => |pi| if (pi.size == .slice and pi.child != u8) {
                                const elem = pi.child;
                                const items = try parseArrayOccurrence(elem, parser, allocator, options);
                                defer allocator.free(items);
                                const cur: []const elem = if (@typeInfo(fType) == .optional)
                                    @field(r, fName) orelse &.{}
                                else
                                    @field(r, fName);
                                const out = try allocator.alloc(elem, cur.len + items.len);
                                @memcpy(out[0..cur.len], cur);
                                @memcpy(out[cur.len..], items);
                                @field(r, fName) = out;
                                counts[i] += items.len;
                            } else {
                                try setScalarField(T, fName, fType, &r, parser, allocator, options, &seen[i]);
                            },
                            .array => |ai| if (ai.child != u8) {
                                const items = try parseArrayOccurrence(ai.child, parser, allocator, options);
                                defer allocator.free(items);
                                if (counts[i] + items.len > ai.len) return error.LengthMismatch;
                                @memcpy(@field(r, fName)[counts[i]..][0..items.len], items);
                                counts[i] += items.len;
                            } else {
                                try setScalarField(T, fName, fType, &r, parser, allocator, options, &seen[i]);
                            },
                            else => {
                                try setScalarField(T, fName, fType, &r, parser, allocator, options, &seen[i]);
                            },
                        }
                    }
                }
                if (!matched) {
                    if (!options.ignore_unknown_fields) return error.UnknownField;
                    try skipValue(parser);
                }
            },
        }
    }

    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fName, fType, fAttrs, i| {
        if (!seen[i]) {
            if (isRepeatable(fType)) {
                // List fields default to empty.
            } else if (@typeInfo(fType) == .optional) {
                @field(r, fName) = null;
            } else if (fAttrs.defaultValue(fType)) |default| {
                @field(r, fName) = default;
            } else {
                return error.MissingField;
            }
        }
    }
    return r;
}

fn setScalarField(
    comptime T: type,
    comptime name: []const u8,
    comptime FT: type,
    r: *T,
    parser: *Parser,
    allocator: Allocator,
    options: ParseOptions,
    seen: *bool,
) Error!void {
    if (seen.*) return error.DuplicateField;
    seen.* = true;
    @field(r, name) = try parseInto(FT, parser, allocator, options);
}

/// Consumes and discards the value for an unknown key.
fn skipValue(parser: *Parser) Error!void {
    switch (try parser.nextToken()) {
        .string => {},
        .lbrace => {
            var depth: usize = 1;
            while (depth > 0) {
                switch (try parser.nextToken()) {
                    .lbrace => depth += 1,
                    .rbrace => depth -= 1,
                    .eof => return error.SyntaxError,
                    .string => {},
                }
            }
        },
        else => return error.SyntaxError,
    }
}

/// Parses one list element: either a single quoted string (scalar element) or
/// a `{ ... }` block (struct/map element). Returns a one-element slice.
fn parseArrayOccurrence(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error![]T {
    switch (try parser.peekToken()) {
        .string, .lbrace => {
            const item = try parseInto(T, parser, allocator, options);
            const out = try allocator.alloc(T, 1);
            out[0] = item;
            return out;
        },
        else => return error.SyntaxError,
    }
}

fn parseInto(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    const info = @typeInfo(T);
    return switch (info) {
        .optional => |oi| @as(T, try parseInto(oi.child, parser, allocator, options)),
        .pointer => |pi| switch (pi.size) {
            .one => {
                const child = pi.child;
                const p = try allocator.create(child);
                errdefer allocator.destroy(p);
                p.* = try parseInto(child, parser, allocator, options);
                return p;
            },
            .slice => if (pi.child == u8)
                parseString(T, parser, allocator)
            else
                parseArrayOccurrence(pi.child, parser, allocator, options),
            else => error.UnsupportedType,
        },
        .array => |ai| if (ai.child == u8)
            parseFixedString(T, parser, allocator)
        else
            parseFixedArray(T, parser, allocator, options),
        .@"struct" => |si| {
            if (si.is_tuple) return error.UnsupportedType;
            if (isStringMap(T)) return parseMap(T, parser, allocator, options);
            if (std.meta.hasFn(T, "vdfParse")) return T.vdfParse(allocator, parser, options);
            return parseStruct(T, parser, allocator, options);
        },
        .int => parseScalar(T, parser, allocator),
        .float => parseScalar(T, parser, allocator),
        .bool => parseScalar(T, parser, allocator),
        .@"enum" => parseScalar(T, parser, allocator),
        .comptime_int, .comptime_float => @compileError("vdf: field type " ++ @typeName(T) ++ " is not allowed"),
        else => error.UnsupportedType,
    };
}

fn parseScalar(comptime T: type, parser: *Parser, allocator: Allocator) Error!T {
    const raw = switch (try parser.nextToken()) {
        .string => |s| s,
        else => return error.SyntaxError,
    };
    const s = try unescape(allocator, raw);
    defer if (std.mem.indexOfScalar(u8, raw, '\\') != null) allocator.free(s);
    return parseScalarStr(T, s);
}

fn parseScalarStr(comptime T: type, s: []const u8) Error!T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, s, 10) catch |e| switch (e) {
            error.Overflow => return error.Overflow,
            else => return error.InvalidNumber,
        },
        .float => std.fmt.parseFloat(T, s) catch return error.InvalidNumber,
        .bool => parseBoolStr(s),
        .@"enum" => std.meta.stringToEnum(T, s) orelse return error.InvalidEnumTag,
        else => error.UnsupportedType,
    };
}

fn parseBoolStr(s: []const u8) Error!bool {
    if (std.mem.eql(u8, s, "1")) return true;
    if (std.mem.eql(u8, s, "0")) return false;
    if (std.mem.eql(u8, s, "true")) return true;
    if (std.mem.eql(u8, s, "false")) return false;
    return error.InvalidNumber;
}

/// Returns a string owned by `allocator` when `dupe` is set (always copies),
/// otherwise borrows `raw` unless it contains escapes (then allocates).
inline fn ownedString(allocator: Allocator, raw: []const u8, dupe: bool) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) {
        if (dupe) return allocator.dupe(u8, raw);
        return raw;
    }
    return unescape(allocator, raw);
}

fn parseString(comptime T: type, parser: *Parser, allocator: Allocator) Error!T {
    const raw = switch (try parser.nextToken()) {
        .string => |s| s,
        else => return error.SyntaxError,
    };
    const s = try ownedString(allocator, raw, parser.dupe_strings);
    if (T == []const u8) return s;
    if (T == []u8) return @constCast(s);
    @compileError("vdf: unsupported string type " ++ @typeName(T));
}

fn parseFixedString(comptime T: type, parser: *Parser, allocator: Allocator) Error!T {
    const raw = switch (try parser.nextToken()) {
        .string => |s| s,
        else => return error.SyntaxError,
    };
    const s = try unescape(allocator, raw);
    defer if (std.mem.indexOfScalar(u8, raw, '\\') != null) allocator.free(s);
    if (s.len != @typeInfo(T).array.len) return error.LengthMismatch;
    var r: T = undefined;
    @memcpy(r[0..], s);
    return r;
}

fn parseFixedArray(comptime T: type, parser: *Parser, allocator: Allocator, options: ParseOptions) Error!T {
    const items = try parseArrayOccurrence(@typeInfo(T).array.child, parser, allocator, options);
    defer allocator.free(items);
    if (items.len != @typeInfo(T).array.len) return error.LengthMismatch;
    var r: T = undefined;
    @memcpy(r[0..], items);
    return r;
}

test {
    _ = @import("vdf_test.zig");
}
