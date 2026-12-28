//! Transport over the msm render node, used on Linux and Darwin.

const std = @import("std");
const drm = @import("drm");
const Error = @import("../transport.zig").Error;
const builtin = @import("builtin");
const darwin = if (builtin.os.tag == .macos) @import("darwin") else void;

pub const Options = struct {};

pub const Transport = struct {
    node: drm.Node,

    pub fn open(gpa: std.mem.Allocator, options: Options) Error!Transport {
        _ = options;
        const node = drm.Node.openWithType(gpa, "msm", null, .render) catch return error.NoDevice;
        return .{ .node = node };
    }

    pub fn close(self: *Transport) void {
        self.node.deinit();
    }

    pub fn closeHandle(self: *Transport, handle: u32) Error!void {
        var request: drm.types.GemClose = .{ .handle = handle };
        request.close(self.node.fd) catch return error.InvalidArgument;
    }

    /// Maps `len` bytes of the render node at `offset`, readable and writable.
    pub fn map(self: *Transport, offset: u64, len: usize) Error![]u8 {
        switch (builtin.os.tag) {
            .linux => {
                const rc = std.os.linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, self.node.fd, @intCast(offset));
                return switch (std.os.linux.errno(rc)) {
                    .SUCCESS => @as([*]u8, @ptrFromInt(rc))[0..len],
                    .ACCES, .PERM => error.AccessDenied,
                    .INVAL => error.InvalidArgument,
                    else => error.Unexpected,
                };
            },
            .macos => {
                const ptr = darwin.sys.mmap(null, len, darwin.types.PROT.READ | darwin.types.PROT.WRITE, darwin.types.MAP.SHARED, self.node.fd, @intCast(offset)) catch |err| return switch (err) {
                    error.AccessDenied => error.AccessDenied,
                    error.InvalidArgument => error.InvalidArgument,
                    error.OutOfMemory, error.BadFileDescriptor, error.Unexpected => error.Unexpected,
                };
                return ptr[0..len];
            },
            else => comptime unreachable,
        }
    }

    pub fn unmap(self: *Transport, mapping: []u8) void {
        _ = self;
        switch (builtin.os.tag) {
            .linux => _ = std.os.linux.munmap(mapping.ptr, mapping.len),
            .macos => darwin.sys.munmap(mapping.ptr, mapping.len),
            else => comptime unreachable,
        }
    }

    /// Issues `T.req` with `arg`. The kernel may write results back into `arg`.
    pub fn ioctl(self: *Transport, comptime T: type, arg: *T) Error!void {
        self.node.ioctl(T.req, arg) catch |err| return switch (err) {
            error.InvalidArgument => error.InvalidArgument,
            error.AccessDenied => error.AccessDenied,
            error.Busy => error.Busy,
            error.TimedOut => error.TimedOut,
            error.NotSupported => error.NotSupported,
            error.NotOpenForWriting, error.NotFound, error.NotATerminal, error.Unexpected => error.Unexpected,
        };
    }
};
