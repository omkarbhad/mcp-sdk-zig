const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const schema = b.addModule("mcp-schema", .{
        .root_source_file = b.path("src/mcp-schema/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mcp = b.addModule("mcp", .{
        .root_source_file = b.path("src/mcp/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp.addImport("mcp-schema", schema);

    const mcp_async = b.addModule("mcp-async", .{
        .root_source_file = b.path("src/mcp-async/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_async.addImport("mcp", mcp);

    const mcp_server = b.addModule("mcp-server", .{
        .root_source_file = b.path("src/mcp-server/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_server.addImport("mcp", mcp);
    mcp_server.addImport("mcp-schema", schema);
    mcp_server.addImport("mcp-async", mcp_async);

    const mcp_client = b.addModule("mcp-client", .{
        .root_source_file = b.path("src/mcp-client/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_client.addImport("mcp", mcp);
    mcp_client.addImport("mcp-schema", schema);
    mcp_client.addImport("mcp-async", mcp_async);

    const mcp_test = b.addModule("mcp-test", .{
        .root_source_file = b.path("src/mcp-test/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_test.addImport("mcp", mcp);
    mcp_test.addImport("mcp-schema", schema);
    mcp_test.addImport("mcp-server", mcp_server);
    mcp_test.addImport("mcp-client", mcp_client);

    const test_step = b.step("test", "Run unit tests");

    const modules = .{
        .{ "mcp-schema", schema },
        .{ "mcp", mcp },
        .{ "mcp-async", mcp_async },
        .{ "mcp-server", mcp_server },
        .{ "mcp-client", mcp_client },
        .{ "mcp-test", mcp_test },
    };

    inline for (modules) |entry| {
        const t = b.addTest(.{
            .name = entry[0] ++ "-tests",
            .root_module = entry[1],
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
