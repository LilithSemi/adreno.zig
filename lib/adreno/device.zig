//! An open Adreno GPU and its identity.

const std = @import("std");
const uapi = @import("uapi.zig");
const transport = @import("transport.zig");

pub const Error = transport.Error;

pub const Device = struct {
    transport: transport.Transport,

    pub fn open(gpa: std.mem.Allocator) Error!Device {
        return openWith(gpa, .{});
    }

    /// Opens the GPU with transport specific options. UEFI and freestanding need the firmware images here.
    pub fn openWith(gpa: std.mem.Allocator, options: transport.Options) Error!Device {
        return .{ .transport = try transport.Transport.open(gpa, options) };
    }

    pub fn close(self: *Device) void {
        self.transport.close();
    }

    /// Reads one GET_PARAM value. Parameters the GPU lacks return error.InvalidArgument.
    pub fn getParam(self: *Device, param: uapi.Param) Error!u64 {
        var request: uapi.GetParam = .{ .param = @backingInt(param) };
        try self.transport.ioctl(uapi.GetParam, &request);
        return request.value;
    }

    pub fn chipId(self: *Device) Error!u64 {
        return self.getParam(.chip_id);
    }
};
