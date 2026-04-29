//! Comptime helpers that mirror what rmcp's proc macros produce.
//!
//! Today: `defineTool(Handler)` builds a `schema.Tool` whose
//! `inputSchema` is a JSON Schema fragment generated from `Handler.Params`
//! at comptime. The output is allocated by the caller's arena so it can
//! be registered with `Server.registerTool` in one line:
//!
//!   try server.registerTool(
//!       try defineTool(MyTool, arena.allocator()),
//!       &my_tool,
//!       MyTool.invoke,
//!   );

const std = @import("std");
const schema = @import("mcp-schema");

pub const ToolOptions = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    title: ?[]const u8 = null,
};

/// Build a `Tool` descriptor for `Handler`. `Handler` must define a
/// public `Params` type whose fields map to JSON Schema.
pub fn defineTool(
    comptime Handler: type,
    arena: std.mem.Allocator,
    opts: ToolOptions,
) !schema.Tool {
    const schema_value = try buildSchema(Handler.Params, arena);
    return .{
        .name = opts.name,
        .description = opts.description,
        .title = opts.title,
        .inputSchema = .{ .value = schema_value },
    };
}

/// Build a JSON Schema fragment for any struct, primitive, slice, or
/// optional. The output is a `std.json.Value` allocated against `arena`.
///
/// Mapping:
///   * struct          → object with named properties + required[]
///   * optional T      → schema(T) (the field appears in `required` only
///                        when the parent struct's field type is non-optional)
///   * []const u8      → string
///   * []T (other)     → array
///   * bool            → boolean
///   * int / float     → integer / number
///   * void            → empty object
pub fn buildSchema(comptime T: type, arena: std.mem.Allocator) !std.json.Value {
    const info = @typeInfo(T);
    switch (info) {
        .void => return objectValue(arena, &.{}),

        .bool => return primitiveValue(arena, "boolean"),

        .int => return primitiveValue(arena, "integer"),

        .float => return primitiveValue(arena, "number"),

        .optional => |o| return buildSchema(o.child, arena),

        .pointer => |p| {
            // []const u8 → string
            if (p.size == .slice and p.child == u8) {
                return primitiveValue(arena, "string");
            }
            if (p.size == .slice) {
                var obj: std.json.ObjectMap = .empty;
                try obj.put(arena, "type", .{ .string = "array" });
                try obj.put(arena, "items", try buildSchema(p.child, arena));
                return .{ .object = obj };
            }
            return primitiveValue(arena, "object");
        },

        .@"struct" => |s| {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "type", .{ .string = "object" });

            var properties: std.json.ObjectMap = .empty;
            var required = std.json.Array.init(arena);

            inline for (s.fields) |field| {
                const field_schema = try buildSchema(field.type, arena);
                try properties.put(arena, field.name, field_schema);

                // Required = no default and not an optional.
                const is_optional = @typeInfo(field.type) == .optional;
                const has_default = field.default_value_ptr != null;
                if (!is_optional and !has_default) {
                    try required.append(.{ .string = field.name });
                }
            }

            try obj.put(arena, "properties", .{ .object = properties });
            if (required.items.len > 0) {
                try obj.put(arena, "required", .{ .array = required });
            }
            return .{ .object = obj };
        },

        .@"enum" => |e| {
            // Enumerate the wire-string variants (the names).
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "type", .{ .string = "string" });

            var values = std.json.Array.init(arena);
            inline for (e.fields) |f| {
                try values.append(.{ .string = f.name });
            }
            try obj.put(arena, "enum", .{ .array = values });
            return .{ .object = obj };
        },

        else => return primitiveValue(arena, "object"),
    }
}

fn primitiveValue(arena: std.mem.Allocator, type_name: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "type", .{ .string = type_name });
    return .{ .object = obj };
}

fn objectValue(arena: std.mem.Allocator, _: []const []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "type", .{ .string = "object" });
    return .{ .object = obj };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const ScalarHandler = struct {
    pub const Params = struct {
        a: i64,
        b: f64,
        flag: bool,
        label: []const u8,
    };
    pub const Result = void;
    pub fn invoke(_: *anyopaque, _: std.mem.Allocator, _: ?schema.RawValue) !schema.CallToolResult {
        return .{ .content = &.{}, .isError = false };
    }
};

test "buildSchema produces object with correct types and required list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try buildSchema(ScalarHandler.Params, arena.allocator());
    try testing.expectEqualStrings("object", v.object.get("type").?.string);

    const props = v.object.get("properties").?.object;
    try testing.expectEqualStrings("integer", props.get("a").?.object.get("type").?.string);
    try testing.expectEqualStrings("number", props.get("b").?.object.get("type").?.string);
    try testing.expectEqualStrings("boolean", props.get("flag").?.object.get("type").?.string);
    try testing.expectEqualStrings("string", props.get("label").?.object.get("type").?.string);

    const required = v.object.get("required").?.array;
    try testing.expectEqual(@as(usize, 4), required.items.len);
}

const OptionalHandler = struct {
    pub const Params = struct {
        a: i64,
        maybe: ?[]const u8 = null,
    };
    pub const Result = void;
};

test "optional fields drop out of required" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try buildSchema(OptionalHandler.Params, arena.allocator());
    const required = v.object.get("required").?.array;
    try testing.expectEqual(@as(usize, 1), required.items.len);
    try testing.expectEqualStrings("a", required.items[0].string);
}

const ArrayHandler = struct {
    pub const Params = struct { items: []const i64 };
    pub const Result = void;
};

test "slice fields produce array schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try buildSchema(ArrayHandler.Params, arena.allocator());
    const items = v.object.get("properties").?.object.get("items").?;
    try testing.expectEqualStrings("array", items.object.get("type").?.string);
    try testing.expectEqualStrings("integer", items.object.get("items").?.object.get("type").?.string);
}

test "defineTool wires name, description, and schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try defineTool(ScalarHandler, arena.allocator(), .{
        .name = "scalar",
        .description = "test tool",
    });
    try testing.expectEqualStrings("scalar", t.name);
    try testing.expectEqualStrings("test tool", t.description.?);
    try testing.expectEqualStrings("object", t.inputSchema.value.object.get("type").?.string);
}

const Color = enum { red, green, blue };
const EnumHandler = struct {
    pub const Params = struct { color: Color };
    pub const Result = void;
};

test "enum fields produce string schema with enum values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try buildSchema(EnumHandler.Params, arena.allocator());
    const color = v.object.get("properties").?.object.get("color").?;
    try testing.expectEqualStrings("string", color.object.get("type").?.string);
    const values = color.object.get("enum").?.array;
    try testing.expectEqual(@as(usize, 3), values.items.len);
    try testing.expectEqualStrings("red", values.items[0].string);
}
