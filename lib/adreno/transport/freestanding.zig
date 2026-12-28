//! Direct hardware transport for UEFI and freestanding targets. It answers the
//! msm requests itself and runs the GPU through `hw/session.zig`.

const std = @import("std");
const uapi = @import("../uapi.zig");
const session_module = @import("../hw/session.zig");
const timer = @import("../hw/timer.zig");
const Error = @import("../transport.zig").Error;

pub const Options = session_module.Options;

/// True after the secure world saw a zap call, also when open failed. Reset the system before another OS starts.
pub const secureStateDirty = session_module.secureStateDirty;

var live: session_module.Session = undefined;
var is_open = false;

fn mapped(err: session_module.Error) Error {
    return switch (err) {
        error.NoDevice => error.NoDevice,
        error.BadFirmware, error.InvalidArgument => error.InvalidArgument,
        error.Timeout => error.TimedOut,
        error.Busy, error.OutOfMemory => error.Busy,
        error.Unsupported => error.NotSupported,
        error.Hardware => error.Unexpected,
    };
}

pub const Transport = struct {
    session: *session_module.Session,

    pub fn open(gpa: std.mem.Allocator, options: Options) Error!Transport {
        if (is_open) return error.Busy;
        live = .{ .options = options, .gpa = gpa, .gmu_builder = undefined, .kernel_builder = undefined, .ring = undefined };
        live.start() catch |err| return mapped(err);
        is_open = true;
        return .{ .session = &live };
    }

    pub fn close(self: *Transport) void {
        self.session.stop();
        is_open = false;
    }

    pub fn closeHandle(self: *Transport, handle: u32) Error!void {
        self.session.destroyBuffer(handle) catch |err| return mapped(err);
    }

    /// The offset of a buffer is the address of its memory.
    pub fn map(self: *Transport, offset: u64, len: usize) Error![]u8 {
        _ = self;
        const pointer: [*]u8 = @ptrFromInt(offset);
        return pointer[0..len];
    }

    pub fn unmap(self: *Transport, mapping: []u8) void {
        _ = self;
        _ = mapping;
    }

    fn param(value: uapi.Param) Error!u64 {
        return switch (value) {
            .chip_id => session_module.chip_id,
            .gmem_size => 0x300000,
            .max_freq => 1_250_000_000,
            .gmem_base, .suspends, .faults, .raytracing, .aqe, .timestamp => 0,
            .priorities => 1,
            .va_start => 0x1_0000_0000,
            .va_size => 0xffff_0000_0000,
            .highest_bank_bit => 17,
            .ubwc_swizzle => 6,
            .macrotile_mode => 1,
            .uche_trap_base => 0x0001_ffff_ffff_f000,
            .has_prr => 1,
            .gpu_id => 743,
            else => error.InvalidArgument,
        };
    }

    /// Answers `T.req` with `arg`, as the kernel would.
    pub fn ioctl(self: *Transport, comptime T: type, arg: *T) Error!void {
        const s = self.session;
        switch (T) {
            uapi.GetParam => {
                const value = std.enums.fromInt(uapi.Param, arg.param) orelse return error.InvalidArgument;
                arg.value = try param(value);
            },
            uapi.GemNew => {
                const created = s.createBuffer(arg.size) catch |err| return mapped(err);
                arg.handle = created.handle;
            },
            uapi.GemInfo => {
                const found = s.find(arg.handle) orelse return error.InvalidArgument;
                const kind = std.enums.fromInt(uapi.Info, arg.info) orelse return error.InvalidArgument;
                switch (kind) {
                    .get_offset => arg.value = @intFromPtr(found.memory.ptr),
                    .get_iova => arg.value = found.address,
                    .get_flags => arg.value = 0,
                    .set_name, .set_metadata => {},
                    // Buffers sit in the kernel half of the address space. SET_IOVA needs user half
                    // page tables first, so the va_start parameter is not used for placement.
                    else => return error.NotSupported,
                }
            },
            uapi.GemCpuPrep, uapi.GemCpuFini => {},
            uapi.SubmitQueue => arg.id = 1,
            uapi.SubmitQueueClose => {},
            uapi.GemSubmit => try self.submit(arg),
            uapi.WaitFence => {
                const limit: u64 = @intCast(arg.timeout.sec * std.time.ns_per_s + arg.timeout.nsec);
                s.waitFence(arg.fence, limit) catch |err| return mapped(err);
            },
            else => return error.NotSupported,
        }
    }

    fn submit(self: *Transport, arg: *uapi.GemSubmit) Error!void {
        const max_streams = 8;
        if (arg.nr_cmds == 0 or arg.nr_cmds > max_streams or arg.nr_bos == 0 or arg.nr_bos > session_module.max_buffers) return error.InvalidArgument;
        const bos: [*]const uapi.SubmitBo = @ptrFromInt(arg.bos);
        const cmds: [*]const uapi.SubmitCmd = @ptrFromInt(arg.cmds);
        var handles: [session_module.max_buffers]u32 = undefined;
        for (0..arg.nr_bos) |index| handles[index] = bos[index].handle;

        var streams: [max_streams]session_module.Session.Stream = undefined;
        for (0..arg.nr_cmds) |index| {
            const cmd = cmds[index];
            if (cmd.submit_idx >= arg.nr_bos or cmd.size % 4 != 0) return error.InvalidArgument;
            const found = self.session.find(bos[cmd.submit_idx].handle) orelse return error.InvalidArgument;
            if (@as(u64, cmd.submit_offset) + cmd.size > found.memory.len) return error.InvalidArgument;
            streams[index] = .{ .address = found.address + cmd.submit_offset, .dwords = cmd.size / 4 };
        }
        arg.fence = self.session.submit(streams[0..arg.nr_cmds], handles[0..arg.nr_bos]) catch |err| return mapped(err);
    }
};

comptime {
    _ = timer;
}
