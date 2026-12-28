//! GEM buffer objects.

const uapi = @import("uapi.zig");
const Device = @import("device.zig").Device;
const Error = @import("device.zig").Error;

pub const Bo = struct {
    handle: u32,
    size: u64,
};

/// Creates a buffer. `flags` is a mask of `uapi.Bo` values. `size` must be a multiple of the page size.
pub fn create(device: *Device, size: u64, flags: u32) Error!Bo {
    var request: uapi.GemNew = .{ .size = size, .flags = flags };
    try device.transport.ioctl(uapi.GemNew, &request);
    return .{ .handle = request.handle, .size = size };
}

pub fn destroy(device: *Device, bo: Bo) Error!void {
    try device.transport.closeHandle(bo.handle);
}

fn info(device: *Device, bo: Bo, kind: uapi.Info) Error!u64 {
    var request: uapi.GemInfo = .{ .handle = bo.handle, .info = @backingInt(kind) };
    try device.transport.ioctl(uapi.GemInfo, &request);
    return request.value;
}

/// The GPU address the kernel assigned to the buffer.
pub fn iova(device: *Device, bo: Bo) Error!u64 {
    return info(device, bo, .get_iova);
}

/// The offset to pass to mmap on the render node to map the buffer.
pub fn mmapOffset(device: *Device, bo: Bo) Error!u64 {
    return info(device, bo, .get_offset);
}

/// Pins the GPU address of the buffer. Fails if the address is taken or out of range.
pub fn setIova(device: *Device, bo: Bo, address: u64) Error!void {
    var request: uapi.GemInfo = .{ .handle = bo.handle, .info = @backingInt(uapi.Info.set_iova), .value = address };
    try device.transport.ioctl(uapi.GemInfo, &request);
}

/// Waits until the GPU finished with the buffer. `limit` is an absolute CLOCK_MONOTONIC time.
pub fn prepare(device: *Device, bo: Bo, op: u32, limit: uapi.Timespec) Error!void {
    var request: uapi.GemCpuPrep = .{ .handle = bo.handle, .op = op, .timeout = limit };
    try device.transport.ioctl(uapi.GemCpuPrep, &request);
}

pub fn finish(device: *Device, bo: Bo) Error!void {
    var request: uapi.GemCpuFini = .{ .handle = bo.handle };
    try device.transport.ioctl(uapi.GemCpuFini, &request);
}

/// Maps the whole buffer into the process. Release it with `unmap`.
pub fn map(device: *Device, bo: Bo) Error![]u8 {
    const offset = try mmapOffset(device, bo);
    return device.transport.map(offset, @intCast(bo.size));
}

pub fn unmap(device: *Device, mapping: []u8) void {
    device.transport.unmap(mapping);
}
