//! `roots/list` request + response and the `Root` descriptor.

const std = @import("std");

pub const method_list_roots: []const u8 = "roots/list";

pub const Root = struct {
    uri: []const u8,
    name: ?[]const u8 = null,
};

pub const ListRootsResult = struct {
    roots: []const Root,
};

test "Root round-trips with optional name" {
    const src =
        \\{"uri":"file:///workspace","name":"workspace"}
    ;
    const parsed = try std.json.parseFromSlice(Root, std.testing.allocator, src, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("file:///workspace", parsed.value.uri);
    try std.testing.expectEqualStrings("workspace", parsed.value.name.?);
}

test "Root omits absent name" {
    const r: Root = .{ .uri = "file:///" };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "name") == null);
}

test "ListRootsResult round-trips" {
    const arr = [_]Root{.{ .uri = "file:///a" }};
    const r: ListRootsResult = .{ .roots = &arr };
    const out = try std.json.Stringify.valueAlloc(std.testing.allocator, r, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "file:///a") != null);
}
