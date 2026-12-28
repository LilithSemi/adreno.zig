//! Submit queues, command submission and fences.

const std = @import("std");
const builtin = @import("builtin");
const uapi = @import("uapi.zig");
const Device = @import("device.zig").Device;
const Error = @import("device.zig").Error;

pub const Queue = struct {
    id: u32,
};

/// `priority` is below the `priorities` parameter. A lower value runs first.
pub fn createQueue(device: *Device, priority: u32, flags: u32) Error!Queue {
    var request: uapi.SubmitQueue = .{ .flags = flags, .prio = priority };
    try device.transport.ioctl(uapi.SubmitQueue, &request);
    return .{ .id = request.id };
}

pub fn destroyQueue(device: *Device, queue: Queue) Error!void {
    var request: uapi.SubmitQueueClose = .{ .id = queue.id };
    try device.transport.ioctl(uapi.SubmitQueueClose, &request);
}

/// Runs the command buffers in `cmds`. Every buffer they index must be in `bos`.
/// Returns the fence sequence number for `waitFence`.
pub fn submit(
    device: *Device,
    queue: Queue,
    bos: []const uapi.SubmitBo,
    cmds: []const uapi.SubmitCmd,
    flags: u32,
) Error!u32 {
    var request: uapi.GemSubmit = .{
        .flags = uapi.Pipe.@"3d0" | flags,
        .nr_bos = @intCast(bos.len),
        .nr_cmds = @intCast(cmds.len),
        .bos = @intFromPtr(bos.ptr),
        .cmds = @intFromPtr(cmds.ptr),
        .queueid = queue.id,
    };
    try device.transport.ioctl(uapi.GemSubmit, &request);
    return request.fence;
}

/// Waits for a fence. `limit` is an absolute CLOCK_MONOTONIC time.
pub fn waitFence(device: *Device, queue: Queue, fence: u32, limit: uapi.Timespec) Error!void {
    var request: uapi.WaitFence = .{ .fence = fence, .timeout = limit, .queueid = queue.id };
    try device.transport.ioctl(uapi.WaitFence, &request);
}

/// An absolute CLOCK_MONOTONIC time `timeout_ns` from now.
pub fn deadline(timeout_ns: u64) uapi.Timespec {
    const now_ns: u64 = switch (builtin.os.tag) {
        .linux => blk: {
            var now: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC, &now);
            break :blk @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
        },
        .macos => @import("darwin").time.now(.monotonic),
        .uefi, .freestanding => @import("hw/timer.zig").nanoseconds(),
        else => comptime unreachable,
    };
    const end = now_ns + timeout_ns;
    return .{ .sec = @intCast(end / std.time.ns_per_s), .nsec = @intCast(end % std.time.ns_per_s) };
}
