//! Creates one buffer, maps it, writes and reads a pattern, then frees it.
//! No command stream runs on the GPU.

const std = @import("std");
const builtin = @import("builtin");
const adreno = @import("adreno");

pub const main = hostedMain;

const page_size = 4096;

fn say(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch return;
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.write(1, text.ptr, text.len),
        .macos => _ = @import("darwin").sys.write(1, text) catch {},
        else => comptime unreachable,
    }
}

const gpa: std.mem.Allocator = if (builtin.os.tag == .macos) @import("darwin").page.allocator else std.heap.page_allocator;

fn hostedMain() void {
    var device = adreno.Device.open(gpa) catch |err| {
        say("RESULT: SKIP no-adreno-device ({s})\n", .{@errorName(err)});
        return;
    };
    defer device.close();

    const buffer = adreno.bo.create(&device, page_size, adreno.uapi.Bo.write_combine) catch |err| {
        say("RESULT: FAIL gem_new {s}\n", .{@errorName(err)});
        return;
    };
    defer adreno.bo.destroy(&device, buffer) catch {};
    say("gem_new: handle {d} size {d}\n", .{ buffer.handle, buffer.size });

    if (adreno.bo.iova(&device, buffer)) |address| {
        say("iova: 0x{x}\n", .{address});
    } else |err| {
        say("RESULT: FAIL get_iova {s}\n", .{@errorName(err)});
        return;
    }

    const mapping = adreno.bo.map(&device, buffer) catch |err| {
        say("RESULT: FAIL mmap {s}\n", .{@errorName(err)});
        return;
    };
    defer adreno.bo.unmap(&device, mapping);

    for (mapping, 0..) |*byte, index| byte.* = @truncate(index *% 7 +% 3);
    for (mapping, 0..) |byte, index| {
        if (byte != @as(u8, @truncate(index *% 7 +% 3))) {
            say("RESULT: FAIL readback at {d}\n", .{index});
            return;
        }
    }
    say("RESULT: PASS\n", .{});
}
