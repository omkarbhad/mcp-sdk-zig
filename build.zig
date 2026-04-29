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
    mcp_async.addImport("mcp-schema", schema);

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

    const mcp_macros = b.addModule("mcp-macros", .{
        .root_source_file = b.path("src/mcp-macros/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_macros.addImport("mcp-schema", schema);

    const mcp_test = b.addModule("mcp-test", .{
        .root_source_file = b.path("src/mcp-test/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mcp_test.addImport("mcp", mcp);
    mcp_test.addImport("mcp-schema", schema);
    mcp_test.addImport("mcp-async", mcp_async);
    mcp_test.addImport("mcp-server", mcp_server);
    mcp_test.addImport("mcp-client", mcp_client);

    const test_step = b.step("test", "Run unit tests");

    const modules = .{
        .{ "mcp-schema", schema },
        .{ "mcp", mcp },
        .{ "mcp-async", mcp_async },
        .{ "mcp-server", mcp_server },
        .{ "mcp-client", mcp_client },
        .{ "mcp-macros", mcp_macros },
        .{ "mcp-test", mcp_test },
    };

    inline for (modules) |entry| {
        const t = b.addTest(.{
            .name = entry[0] ++ "-tests",
            .root_module = entry[1],
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // -----------------------------------------------------------------
    // Cookbook executables
    // -----------------------------------------------------------------

    const cookbook_step = b.step("cookbook", "Build cookbook examples");

    const echo_server_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/echo_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    echo_server_module.addImport("mcp", mcp);
    echo_server_module.addImport("mcp-schema", schema);
    echo_server_module.addImport("mcp-async", mcp_async);
    echo_server_module.addImport("mcp-server", mcp_server);
    const echo_server_exe = b.addExecutable(.{
        .name = "echo-server",
        .root_module = echo_server_module,
    });
    b.installArtifact(echo_server_exe);
    cookbook_step.dependOn(&echo_server_exe.step);

    const calc_server_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/calc_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    calc_server_module.addImport("mcp", mcp);
    calc_server_module.addImport("mcp-schema", schema);
    calc_server_module.addImport("mcp-async", mcp_async);
    calc_server_module.addImport("mcp-server", mcp_server);
    calc_server_module.addImport("mcp-macros", mcp_macros);
    const calc_server_exe = b.addExecutable(.{
        .name = "calc-server",
        .root_module = calc_server_module,
    });
    b.installArtifact(calc_server_exe);
    cookbook_step.dependOn(&calc_server_exe.step);

    const http_smoke_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/http_smoke.zig"),
        .target = target,
        .optimize = optimize,
    });
    http_smoke_module.addImport("mcp", mcp);
    http_smoke_module.addImport("mcp-schema", schema);
    http_smoke_module.addImport("mcp-async", mcp_async);
    http_smoke_module.addImport("mcp-server", mcp_server);
    http_smoke_module.addImport("mcp-client", mcp_client);
    http_smoke_module.addImport("mcp-macros", mcp_macros);
    const http_smoke_exe = b.addExecutable(.{
        .name = "http-smoke",
        .root_module = http_smoke_module,
    });
    b.installArtifact(http_smoke_exe);
    cookbook_step.dependOn(&http_smoke_exe.step);

    const sse_smoke_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/sse_smoke.zig"),
        .target = target,
        .optimize = optimize,
    });
    sse_smoke_module.addImport("mcp", mcp);
    sse_smoke_module.addImport("mcp-schema", schema);
    sse_smoke_module.addImport("mcp-async", mcp_async);
    sse_smoke_module.addImport("mcp-server", mcp_server);
    sse_smoke_module.addImport("mcp-macros", mcp_macros);
    const sse_smoke_exe = b.addExecutable(.{
        .name = "sse-smoke",
        .root_module = sse_smoke_module,
    });
    b.installArtifact(sse_smoke_exe);
    cookbook_step.dependOn(&sse_smoke_exe.step);

    const http_server_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/http_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    http_server_module.addImport("mcp", mcp);
    http_server_module.addImport("mcp-schema", schema);
    http_server_module.addImport("mcp-async", mcp_async);
    http_server_module.addImport("mcp-server", mcp_server);
    http_server_module.addImport("mcp-macros", mcp_macros);
    const http_server_exe = b.addExecutable(.{
        .name = "http-server",
        .root_module = http_server_module,
    });
    b.installArtifact(http_server_exe);
    cookbook_step.dependOn(&http_server_exe.step);

    const ws_smoke_module = b.createModule(.{
        .root_source_file = b.path("src/mcp-cookbook/ws_smoke.zig"),
        .target = target,
        .optimize = optimize,
    });
    ws_smoke_module.addImport("mcp", mcp);
    ws_smoke_module.addImport("mcp-schema", schema);
    ws_smoke_module.addImport("mcp-async", mcp_async);
    ws_smoke_module.addImport("mcp-server", mcp_server);
    const ws_smoke_exe = b.addExecutable(.{
        .name = "ws-smoke",
        .root_module = ws_smoke_module,
    });
    b.installArtifact(ws_smoke_exe);
    cookbook_step.dependOn(&ws_smoke_exe.step);

    // -----------------------------------------------------------------
    // Cookbook integration step — actually runs the smoke binaries so
    // they can't silently rot. http-smoke + sse-smoke self-assert and
    // exit 0 / non-zero. The stdio servers (echo-server, calc-server)
    // are exercised via piped JSON-RPC; we just check the binaries
    // run to clean EOF with exit 0.
    // -----------------------------------------------------------------

    const cookbook_test_step = b.step("cookbook-test", "Run cookbook smoke binaries");

    const run_http_smoke = b.addRunArtifact(http_smoke_exe);
    run_http_smoke.expectExitCode(0);
    cookbook_test_step.dependOn(&run_http_smoke.step);

    const run_sse_smoke = b.addRunArtifact(sse_smoke_exe);
    run_sse_smoke.expectExitCode(0);
    cookbook_test_step.dependOn(&run_sse_smoke.step);

    // Pipe a single JSON-RPC frame into echo-server / calc-server so we
    // exercise the stdio path. Each server reads to EOF and exits 0.
    const echo_input =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}
    ;
    const run_echo_server = b.addRunArtifact(echo_server_exe);
    run_echo_server.setStdIn(.{ .bytes = b.dupe(echo_input) });
    run_echo_server.expectExitCode(0);
    cookbook_test_step.dependOn(&run_echo_server.step);

    const calc_input =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}
    ;
    const run_calc_server = b.addRunArtifact(calc_server_exe);
    run_calc_server.setStdIn(.{ .bytes = b.dupe(calc_input) });
    run_calc_server.expectExitCode(0);
    cookbook_test_step.dependOn(&run_calc_server.step);

    // -----------------------------------------------------------------
    // External validation step — runs scripts/validate_http.sh which
    // spawns http-server and drives it with curl assertions covering
    // wire-shape compliance the in-process loopback tests can't reach.
    // -----------------------------------------------------------------

    const validate_http_step = b.step("validate-http", "Drive http-server with curl assertions");

    const run_validate = b.addSystemCommand(&.{
        "scripts/validate_http.sh",
    });
    run_validate.addArtifactArg(http_server_exe);
    run_validate.expectExitCode(0);
    validate_http_step.dependOn(&run_validate.step);
}
