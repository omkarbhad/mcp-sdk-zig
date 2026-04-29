//! `elicitation/create` request + response, plus the typed JSON Schema
//! surface MCP defines for the `requestedSchema` field. Mirrors
//! rmcp's `model/elicitation_schema.rs`.
//!
//! Top-level shape: an object whose `properties` map values to one of
//! five primitive variants — string, number, integer, boolean, enum.
//! Enums are further split into single-select / multi-select with both
//! a titled (oneOf/anyOf with const+title pairs) and untitled (`enum`
//! array of bare strings) form.

const std = @import("std");
const RawValue = @import("serde_util.zig").RawValue;

pub const method_create_elicitation: []const u8 = "elicitation/create";

// =========================================================================
// Action / response
// =========================================================================

pub const ElicitationAction = enum {
    accept,
    decline,
    cancel,

    pub fn jsonStringify(self: ElicitationAction, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ElicitationAction {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(ElicitationAction).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ElicitationAction {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const CreateElicitationRequestParams = struct {
    message: []const u8,
    requestedSchema: ElicitationSchema,
};

pub const CreateElicitationResult = struct {
    action: ElicitationAction,
    /// When `action == .accept`, the user's answer matching
    /// `requestedSchema`. Null on decline / cancel.
    content: ?RawValue = null,
};

// =========================================================================
// String format enumeration (RFC 3986 / 5322 / 8601 subset)
// =========================================================================

pub const StringFormat = enum {
    email,
    uri,
    date,
    @"date-time",

    pub fn jsonStringify(self: StringFormat, jw: anytype) !void {
        try jw.write(@tagName(self));
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !StringFormat {
        _ = allocator;
        _ = options;
        if (source != .string) return error.UnexpectedToken;
        const fields = @typeInfo(StringFormat).@"enum".fields;
        inline for (fields) |f| {
            if (std.mem.eql(u8, f.name, source.string)) return @enumFromInt(f.value);
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !StringFormat {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

// =========================================================================
// Primitive schemas
// =========================================================================

pub const StringSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    minLength: ?u32 = null,
    maxLength: ?u32 = null,
    format: ?StringFormat = null,
    default: ?[]const u8 = null,

    pub fn jsonStringify(self: StringSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

pub const NumberSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    minimum: ?f64 = null,
    maximum: ?f64 = null,
    default: ?f64 = null,

    pub fn jsonStringify(self: NumberSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("number");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

pub const IntegerSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    minimum: ?i64 = null,
    maximum: ?i64 = null,
    default: ?i64 = null,

    pub fn jsonStringify(self: IntegerSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("integer");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

pub const BooleanSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    default: ?bool = null,

    pub fn jsonStringify(self: BooleanSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("boolean");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

/// `{ const: "value", title: "Display name" }` pair used inside
/// `oneOf`/`anyOf` for titled enum variants.
pub const ConstTitle = struct {
    @"const": []const u8,
    title: []const u8,
};

/// Untitled single-select: `{type:"string", enum:[...]}`.
pub const UntitledSingleSelectEnumSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    @"enum": []const []const u8,
    default: ?[]const u8 = null,

    pub fn jsonStringify(self: UntitledSingleSelectEnumSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

/// Titled single-select: `{type:"string", oneOf:[{const,title},...]}`.
pub const TitledSingleSelectEnumSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    oneOf: []const ConstTitle,
    default: ?[]const u8 = null,

    pub fn jsonStringify(self: TitledSingleSelectEnumSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        try writeOptionalFields(jw, self);
        try jw.endObject();
    }
};

pub const SingleSelectEnumSchema = union(enum) {
    untitled: UntitledSingleSelectEnumSchema,
    titled: TitledSingleSelectEnumSchema,

    pub fn jsonStringify(self: SingleSelectEnumSchema, jw: anytype) !void {
        switch (self) {
            .untitled => |u| try jw.write(u),
            .titled => |t| try jw.write(t),
        }
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !SingleSelectEnumSchema {
        if (source != .object) return error.UnexpectedToken;
        var sub = options;
        sub.ignore_unknown_fields = true;
        if (source.object.contains("oneOf")) {
            return .{ .titled = try std.json.parseFromValueLeaky(TitledSingleSelectEnumSchema, allocator, source, sub) };
        }
        return .{ .untitled = try std.json.parseFromValueLeaky(UntitledSingleSelectEnumSchema, allocator, source, sub) };
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !SingleSelectEnumSchema {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

/// `{ type:"string", enum:[...] }` items for untitled multi-select.
pub const UntitledItems = struct {
    @"enum": []const []const u8,

    pub fn jsonStringify(self: UntitledItems, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("string");
        try jw.objectField("enum");
        try jw.write(self.@"enum");
        try jw.endObject();
    }
};

/// `{ anyOf:[{const,title},...] }` items for titled multi-select.
pub const TitledItems = struct {
    anyOf: []const ConstTitle,
};

pub const UntitledMultiSelectEnumSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    minItems: ?u64 = null,
    maxItems: ?u64 = null,
    items: UntitledItems,
    default: ?[]const []const u8 = null,

    pub fn jsonStringify(self: UntitledMultiSelectEnumSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("array");
        try writeOptionalFields(jw, self);
        try jw.objectField("items");
        try jw.write(self.items);
        try jw.endObject();
    }
};

pub const TitledMultiSelectEnumSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    minItems: ?u64 = null,
    maxItems: ?u64 = null,
    items: TitledItems,
    default: ?[]const []const u8 = null,

    pub fn jsonStringify(self: TitledMultiSelectEnumSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("array");
        try writeOptionalFields(jw, self);
        try jw.objectField("items");
        try jw.write(self.items);
        try jw.endObject();
    }
};

pub const MultiSelectEnumSchema = union(enum) {
    untitled: UntitledMultiSelectEnumSchema,
    titled: TitledMultiSelectEnumSchema,

    pub fn jsonStringify(self: MultiSelectEnumSchema, jw: anytype) !void {
        switch (self) {
            .untitled => |u| try jw.write(u),
            .titled => |t| try jw.write(t),
        }
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !MultiSelectEnumSchema {
        if (source != .object) return error.UnexpectedToken;
        var sub = options;
        sub.ignore_unknown_fields = true;
        // Detect titled vs. untitled by looking inside `items`.
        const items_v = source.object.get("items") orelse return error.MissingField;
        if (items_v == .object and items_v.object.contains("anyOf")) {
            return .{ .titled = try std.json.parseFromValueLeaky(TitledMultiSelectEnumSchema, allocator, source, sub) };
        }
        return .{ .untitled = try std.json.parseFromValueLeaky(UntitledMultiSelectEnumSchema, allocator, source, sub) };
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !MultiSelectEnumSchema {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

pub const EnumSchema = union(enum) {
    single: SingleSelectEnumSchema,
    multi: MultiSelectEnumSchema,

    pub fn jsonStringify(self: EnumSchema, jw: anytype) !void {
        switch (self) {
            .single => |s| try jw.write(s),
            .multi => |m| try jw.write(m),
        }
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !EnumSchema {
        if (source != .object) return error.UnexpectedToken;
        const t = source.object.get("type") orelse return error.MissingField;
        if (t != .string) return error.UnexpectedToken;
        if (std.mem.eql(u8, t.string, "array")) {
            return .{ .multi = try MultiSelectEnumSchema.jsonParseFromValue(allocator, source, options) };
        }
        return .{ .single = try SingleSelectEnumSchema.jsonParseFromValue(allocator, source, options) };
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !EnumSchema {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

// =========================================================================
// PrimitiveSchema — tagged union over the 5 allowed property types.
// On the wire it's untagged; the discriminator is the `type` field
// (plus enum-shape for titled enums which use `oneOf`/`anyOf`).
// =========================================================================

pub const PrimitiveSchema = union(enum) {
    string: StringSchema,
    number: NumberSchema,
    integer: IntegerSchema,
    boolean: BooleanSchema,
    @"enum": EnumSchema,

    pub fn jsonStringify(self: PrimitiveSchema, jw: anytype) !void {
        switch (self) {
            .string => |s| try jw.write(s),
            .number => |n| try jw.write(n),
            .integer => |i| try jw.write(i),
            .boolean => |b| try jw.write(b),
            .@"enum" => |e| try jw.write(e),
        }
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !PrimitiveSchema {
        if (source != .object) return error.UnexpectedToken;
        var sub = options;
        sub.ignore_unknown_fields = true;
        const obj = source.object;

        // Enum shapes: anything carrying an `enum`, `oneOf`, or `anyOf`
        // field (or an array `type` whose items hold the same).
        const has_enum = obj.contains("enum");
        const has_oneof = obj.contains("oneOf");

        const t = obj.get("type") orelse return error.MissingField;
        if (t != .string) return error.UnexpectedToken;

        if (std.mem.eql(u8, t.string, "array")) {
            return .{ .@"enum" = try EnumSchema.jsonParseFromValue(allocator, source, sub) };
        }
        if (std.mem.eql(u8, t.string, "string")) {
            if (has_enum or has_oneof) {
                return .{ .@"enum" = try EnumSchema.jsonParseFromValue(allocator, source, sub) };
            }
            return .{ .string = try std.json.parseFromValueLeaky(StringSchema, allocator, source, sub) };
        }
        if (std.mem.eql(u8, t.string, "number")) {
            return .{ .number = try std.json.parseFromValueLeaky(NumberSchema, allocator, source, sub) };
        }
        if (std.mem.eql(u8, t.string, "integer")) {
            return .{ .integer = try std.json.parseFromValueLeaky(IntegerSchema, allocator, source, sub) };
        }
        if (std.mem.eql(u8, t.string, "boolean")) {
            return .{ .boolean = try std.json.parseFromValueLeaky(BooleanSchema, allocator, source, sub) };
        }
        return error.UnknownField;
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !PrimitiveSchema {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

// =========================================================================
// Top-level ElicitationSchema
// =========================================================================

pub const PropertyEntry = struct {
    name: []const u8,
    schema: PrimitiveSchema,
};

pub const ElicitationSchema = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// Property list. We use an ordered slice rather than a hash map so
    /// the wire order is stable and callers don't need extra helpers.
    properties: []const PropertyEntry,
    required: ?[]const []const u8 = null,

    pub fn jsonStringify(self: ElicitationSchema, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("object");
        if (self.title) |t| {
            try jw.objectField("title");
            try jw.write(t);
        }
        if (self.description) |d| {
            try jw.objectField("description");
            try jw.write(d);
        }
        try jw.objectField("properties");
        try jw.beginObject();
        for (self.properties) |p| {
            try jw.objectField(p.name);
            try jw.write(p.schema);
        }
        try jw.endObject();
        if (self.required) |r| {
            try jw.objectField("required");
            try jw.write(r);
        }
        try jw.endObject();
    }

    pub fn jsonParseFromValue(
        allocator: std.mem.Allocator,
        source: std.json.Value,
        options: std.json.ParseOptions,
    ) !ElicitationSchema {
        if (source != .object) return error.UnexpectedToken;
        const obj = source.object;

        const title: ?[]const u8 = if (obj.get("title")) |v|
            (if (v == .string) try allocator.dupe(u8, v.string) else null)
        else
            null;
        const description: ?[]const u8 = if (obj.get("description")) |v|
            (if (v == .string) try allocator.dupe(u8, v.string) else null)
        else
            null;

        const props_v = obj.get("properties") orelse return error.MissingField;
        if (props_v != .object) return error.UnexpectedToken;
        const entries = try allocator.alloc(PropertyEntry, props_v.object.count());
        var i: usize = 0;
        var it = props_v.object.iterator();
        while (it.next()) |e| : (i += 1) {
            entries[i] = .{
                .name = try allocator.dupe(u8, e.key_ptr.*),
                .schema = try PrimitiveSchema.jsonParseFromValue(allocator, e.value_ptr.*, options),
            };
        }

        const required: ?[]const []const u8 = if (obj.get("required")) |rv| blk: {
            if (rv != .array) break :blk null;
            const arr = try allocator.alloc([]const u8, rv.array.items.len);
            for (rv.array.items, 0..) |item, idx| {
                if (item != .string) return error.UnexpectedToken;
                arr[idx] = try allocator.dupe(u8, item.string);
            }
            break :blk arr;
        } else null;

        return .{
            .title = title,
            .description = description,
            .properties = entries,
            .required = required,
        };
    }

    pub fn jsonParse(
        allocator: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !ElicitationSchema {
        const v = try std.json.innerParse(std.json.Value, allocator, source, options);
        return jsonParseFromValue(allocator, v, options);
    }
};

// =========================================================================
// Builder helpers (rmcp-equivalent ergonomics)
// =========================================================================

pub const Builder = struct {
    arena: std.mem.Allocator,
    properties: std.ArrayListUnmanaged(PropertyEntry) = .empty,
    required: std.ArrayListUnmanaged([]const u8) = .empty,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,

    pub fn init(arena: std.mem.Allocator) Builder {
        return .{ .arena = arena };
    }

    pub fn withTitle(self: *Builder, title: []const u8) *Builder {
        self.title = title;
        return self;
    }

    pub fn withDescription(self: *Builder, desc: []const u8) *Builder {
        self.description = desc;
        return self;
    }

    pub fn requiredString(self: *Builder, name: []const u8, schema: StringSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .string = schema } });
        try self.required.append(self.arena, name);
        return self;
    }

    pub fn optionalString(self: *Builder, name: []const u8, schema: StringSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .string = schema } });
        return self;
    }

    pub fn requiredInteger(self: *Builder, name: []const u8, schema: IntegerSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .integer = schema } });
        try self.required.append(self.arena, name);
        return self;
    }

    pub fn optionalInteger(self: *Builder, name: []const u8, schema: IntegerSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .integer = schema } });
        return self;
    }

    pub fn requiredNumber(self: *Builder, name: []const u8, schema: NumberSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .number = schema } });
        try self.required.append(self.arena, name);
        return self;
    }

    pub fn requiredBool(self: *Builder, name: []const u8, schema: BooleanSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .boolean = schema } });
        try self.required.append(self.arena, name);
        return self;
    }

    pub fn optionalBool(self: *Builder, name: []const u8, schema: BooleanSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .boolean = schema } });
        return self;
    }

    pub fn requiredEnum(self: *Builder, name: []const u8, schema: EnumSchema) !*Builder {
        try self.properties.append(self.arena, .{ .name = name, .schema = .{ .@"enum" = schema } });
        try self.required.append(self.arena, name);
        return self;
    }

    pub fn build(self: *Builder) ElicitationSchema {
        return .{
            .title = self.title,
            .description = self.description,
            .properties = self.properties.items,
            .required = if (self.required.items.len > 0) self.required.items else null,
        };
    }
};

// =========================================================================
// Internal — emit every non-null optional field of a struct.
// =========================================================================

fn writeOptionalFields(jw: anytype, value: anytype) !void {
    const T = @TypeOf(value);
    inline for (@typeInfo(T).@"struct".fields) |field| {
        if (comptime std.mem.eql(u8, field.name, "items")) continue;
        if (@typeInfo(field.type) == .optional) {
            const v = @field(value, field.name);
            if (v) |inner| {
                try jw.objectField(field.name);
                try jw.write(inner);
            }
        } else {
            // Required non-type fields (e.g. `enum`, `oneOf`).
            try jw.objectField(field.name);
            try jw.write(@field(value, field.name));
        }
    }
}

// =========================================================================
// Tests
// =========================================================================

const testing = std.testing;

test "ElicitationAction round-trips" {
    const out = try std.json.Stringify.valueAlloc(testing.allocator, ElicitationAction.accept, .{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("\"accept\"", out);
    const p = try std.json.parseFromSlice(ElicitationAction, testing.allocator, "\"cancel\"", .{});
    defer p.deinit();
    try testing.expectEqual(ElicitationAction.cancel, p.value);
}

test "StringSchema with format and length serializes correctly" {
    const s: StringSchema = .{ .format = .email, .minLength = 3, .maxLength = 64 };
    const out = try std.json.Stringify.valueAlloc(testing.allocator, s, .{});
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"string\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"format\":\"email\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"minLength\":3") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"maxLength\":64") != null);
}

test "IntegerSchema round-trips through PrimitiveSchema" {
    const src =
        \\{"type":"integer","minimum":0,"maximum":120,"description":"age"}
    ;
    const p = try std.json.parseFromSlice(PrimitiveSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expect(p.value == .integer);
    try testing.expectEqual(@as(i64, 0), p.value.integer.minimum.?);
    try testing.expectEqual(@as(i64, 120), p.value.integer.maximum.?);
}

test "Untitled single-select enum parses" {
    const src =
        \\{"type":"string","enum":["red","green","blue"],"default":"red"}
    ;
    const p = try std.json.parseFromSlice(PrimitiveSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expect(p.value == .@"enum");
    try testing.expect(p.value.@"enum" == .single);
    try testing.expect(p.value.@"enum".single == .untitled);
    try testing.expectEqual(@as(usize, 3), p.value.@"enum".single.untitled.@"enum".len);
}

test "Titled single-select enum parses" {
    const src =
        \\{"type":"string","oneOf":[{"const":"r","title":"Red"},{"const":"g","title":"Green"}]}
    ;
    const p = try std.json.parseFromSlice(PrimitiveSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expect(p.value.@"enum".single == .titled);
    try testing.expectEqualStrings("Red", p.value.@"enum".single.titled.oneOf[0].title);
}

test "Multi-select untitled enum parses" {
    const src =
        \\{"type":"array","items":{"type":"string","enum":["a","b","c"]},"minItems":1,"maxItems":3}
    ;
    const p = try std.json.parseFromSlice(PrimitiveSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expect(p.value.@"enum".multi == .untitled);
    try testing.expectEqual(@as(usize, 3), p.value.@"enum".multi.untitled.items.@"enum".len);
}

test "Multi-select titled enum parses" {
    const src =
        \\{"type":"array","items":{"anyOf":[{"const":"a","title":"A"},{"const":"b","title":"B"}]}}
    ;
    const p = try std.json.parseFromSlice(PrimitiveSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expect(p.value.@"enum".multi == .titled);
    try testing.expectEqual(@as(usize, 2), p.value.@"enum".multi.titled.items.anyOf.len);
}

test "ElicitationSchema round-trips a small form" {
    const src =
        \\{"type":"object","title":"Sign up","properties":{"email":{"type":"string","format":"email"},"age":{"type":"integer","minimum":0}},"required":["email"]}
    ;
    const p = try std.json.parseFromSlice(ElicitationSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expectEqualStrings("Sign up", p.value.title.?);
    try testing.expectEqual(@as(usize, 2), p.value.properties.len);
    try testing.expectEqualStrings("email", p.value.required.?[0]);

    // Find email property; PropertyEntry keeps insertion order.
    const email_idx = for (p.value.properties, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, "email")) break i;
    } else unreachable;
    try testing.expect(p.value.properties[email_idx].schema == .string);
    try testing.expectEqual(StringFormat.email, p.value.properties[email_idx].schema.string.format.?);
}

test "Builder produces a populated schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b = Builder.init(arena.allocator());
    _ = try (try (try b.requiredString("email", .{ .format = .email })).requiredInteger("age", .{ .minimum = 0, .maximum = 150 })).optionalBool("newsletter", .{ .default = false });
    _ = b.withTitle("Form");
    const schema = b.build();
    try testing.expectEqualStrings("Form", schema.title.?);
    try testing.expectEqual(@as(usize, 3), schema.properties.len);
    try testing.expectEqual(@as(usize, 2), schema.required.?.len);
}

test "BooleanSchema with default round-trips" {
    const src =
        \\{"type":"boolean","default":true,"description":"opt-in"}
    ;
    const p = try std.json.parseFromSlice(BooleanSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expectEqual(true, p.value.default.?);
}

test "NumberSchema with min/max round-trips" {
    const src =
        \\{"type":"number","minimum":-1.5,"maximum":1.5}
    ;
    const p = try std.json.parseFromSlice(NumberSchema, testing.allocator, src, .{});
    defer p.deinit();
    try testing.expectEqual(@as(f64, -1.5), p.value.minimum.?);
}
