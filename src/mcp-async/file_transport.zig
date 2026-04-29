//! File-handle-backed Transport.
//!
//! Wraps a pair of `std.Io.File` handles — typically `stdin` / `stdout`,
//! or the two ends of a child process's pipes — and frames JSON-RPC
//! messages over them. Synchronous: `readFrame` blocks until a whole frame
//! is available.
//!
//! `std.Io` in Zig 0.16 reaches the program through `std.process.Init` only,
//! so this transport cannot be exercised by `zig build test`. Coverage
//! happens in `pub fn main` binaries (see `mcp-cookbook` once it lands).

const std = @import("std");
const mcp = @import("mcp");
const LineDecoder = mcp.framer.LineDecoder;

const Transport = mcp.Transport;
const TransportFrame = mcp.TransportFrame;
const McpError = mcp.McpError;

const log = std.log.scoped(.mcp_file_transport);

pub const FileTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    reader: std.Io.File,
    writer: std.Io.File,
    /// When true, `close` releases both handles. Set `false` for stdin /
    /// stdout that the runtime owns.
    own_handles: bool,
    decoder: LineDecoder,
    closed: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        reader: std.Io.File,
        writer: std.Io.File,
        own_handles: bool,
    ) FileTransport {
        return .{
            .allocator = allocator,
            .io = io,
            .reader = reader,
            .writer = writer,
            .own_handles = own_handles,
            .decoder = LineDecoder.init(allocator),
        };
    }

    /// Convenience: build a transport over the process's stdin/stdout. The
    /// caller still owns the handles — we never close them.
    pub fn initStdio(allocator: std.mem.Allocator, io: std.Io) FileTransport {
        return init(allocator, io, std.Io.File.stdin(), std.Io.File.stdout(), false);
    }

    pub fn deinit(self: *FileTransport) void {
        self.decoder.deinit();
        if (self.own_handles) {
            self.reader.close(self.io);
            self.writer.close(self.io);
        }
    }

    pub fn transport(self: *FileTransport) Transport {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn writeFrame(ctx: *anyopaque, frame: TransportFrame) McpError!void {
        const self: *FileTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;

        self.writer.writeStreamingAll(self.io, frame.bytes) catch |err| {
            log.err("write payload failed: {s}", .{@errorName(err)});
            return error.TransportIo;
        };
        self.writer.writeStreamingAll(self.io, "\n") catch |err| {
            log.err("write delimiter failed: {s}", .{@errorName(err)});
            return error.TransportIo;
        };
    }

    fn readFrame(ctx: *anyopaque, allocator: std.mem.Allocator) McpError![]u8 {
        const self: *FileTransport = @ptrCast(@alignCast(ctx));
        if (self.closed) return error.TransportClosed;

        // Drain any frame already buffered from a prior read.
        if (try self.decoder.drain()) |frame| {
            var owned = frame;
            defer owned.deinit();
            return allocator.dupe(u8, owned.bytes) catch error.OutOfMemory;
        }

        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = self.reader.readStreaming(self.io, &.{&chunk}) catch |err| switch (err) {
                error.EndOfStream => {
                    self.decoder.markEof();
                    self.closed = true;
                    var trailing = self.decoder.flushEof() catch |e| return e;
                    defer trailing.deinit();
                    return allocator.dupe(u8, trailing.bytes) catch error.OutOfMemory;
                },
                else => {
                    log.err("read failed: {s}", .{@errorName(err)});
                    return error.TransportIo;
                },
            };
            if (n == 0) continue; // spurious empty read — keep waiting
            if (try self.decoder.feed(chunk[0..n])) |frame| {
                var owned = frame;
                defer owned.deinit();
                return allocator.dupe(u8, owned.bytes) catch error.OutOfMemory;
            }
        }
    }

    fn close(ctx: *anyopaque) void {
        const self: *FileTransport = @ptrCast(@alignCast(ctx));
        self.closed = true;
    }
};

const vtable: Transport.VTable = .{
    .write_frame = FileTransport.writeFrame,
    .read_frame = FileTransport.readFrame,
    .close = FileTransport.close,
};
