//! The msm DRM user interface, from Mesa's include/drm-uapi/msm_drm.h (MIT).

const std = @import("std");
const builtin = @import("builtin");

const command_base = 0x40;

fn iowr(comptime nr: u8, comptime T: type) u32 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.IOCTL.IOWR('d', command_base + nr, T),
        .macos => @import("darwin").ioctl.iowr('d', command_base + nr, T),
        else => |t| @compileError("msm ioctls are not available on " ++ @tagName(t)),
    };
}

fn iow(comptime nr: u8, comptime T: type) u32 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.IOCTL.IOW('d', command_base + nr, T),
        .macos => @import("darwin").ioctl.iow('d', command_base + nr, T),
        else => |t| @compileError("msm ioctls are not available on " ++ @tagName(t)),
    };
}

pub const Pipe = struct {
    pub const none = 0x00;
    pub const @"2d0" = 0x01;
    pub const @"2d1" = 0x02;
    pub const @"3d0" = 0x10;
};

pub const Timespec = extern struct {
    sec: i64 = 0,
    nsec: i64 = 0,
};

pub const Param = enum(u32) {
    gpu_id = 0x01,
    gmem_size = 0x02,
    chip_id = 0x03,
    max_freq = 0x04,
    timestamp = 0x05,
    gmem_base = 0x06,
    priorities = 0x07,
    pp_pgtable = 0x08,
    faults = 0x09,
    suspends = 0x0a,
    sysprof = 0x0b,
    comm = 0x0c,
    cmdline = 0x0d,
    va_start = 0x0e,
    va_size = 0x0f,
    highest_bank_bit = 0x10,
    raytracing = 0x11,
    ubwc_swizzle = 0x12,
    macrotile_mode = 0x13,
    uche_trap_base = 0x14,
    has_prr = 0x15,
    en_vm_bind = 0x16,
    aqe = 0x17,
};

pub const GetParam = extern struct {
    pipe: u32 = Pipe.@"3d0",
    param: u32,
    value: u64 = 0,
    len: u32 = 0,
    pad: u32 = 0,

    pub const req = iowr(0x00, GetParam);
};

pub const SetParam = extern struct {
    pipe: u32 = Pipe.@"3d0",
    param: u32,
    value: u64 = 0,
    len: u32 = 0,
    pad: u32 = 0,

    pub const req = iow(0x01, SetParam);
};

pub const Bo = struct {
    pub const scanout = 0x00000001;
    pub const gpu_readonly = 0x00000002;
    pub const no_share = 0x00000004;
    pub const cache_mask = 0x000f0000;
    pub const cached = 0x00010000;
    pub const write_combine = 0x00020000;
    pub const uncached = 0x00040000;
    pub const cached_coherent = 0x080000;
};

pub const GemNew = extern struct {
    size: u64,
    flags: u32 = 0,
    handle: u32 = 0,

    pub const req = iowr(0x02, GemNew);
};

pub const Info = enum(u32) {
    get_offset = 0x00,
    get_iova = 0x01,
    set_name = 0x02,
    get_name = 0x03,
    set_iova = 0x04,
    get_flags = 0x05,
    set_metadata = 0x06,
    get_metadata = 0x07,
};

pub const GemInfo = extern struct {
    handle: u32,
    info: u32,
    value: u64 = 0,
    len: u32 = 0,
    pad: u32 = 0,

    pub const req = iowr(0x03, GemInfo);
};

pub const Prep = struct {
    pub const read = 0x01;
    pub const write = 0x02;
    pub const nosync = 0x04;
    pub const boost = 0x08;
};

pub const GemCpuPrep = extern struct {
    handle: u32,
    op: u32,
    timeout: Timespec = .{},

    pub const req = iow(0x04, GemCpuPrep);
};

pub const GemCpuFini = extern struct {
    handle: u32,

    pub const req = iow(0x05, GemCpuFini);
};

pub const Syncobj = extern struct {
    handle: u32,
    flags: u32 = 0,
    point: u64 = 0,

    pub const reset = 0x00000001;
};

pub const SubmitReloc = extern struct {
    submit_offset: u32,
    @"or": u32,
    shift: i32,
    reloc_idx: u32,
    reloc_offset: u64,
};

pub const SubmitCmd = extern struct {
    type: u32 = buf,
    submit_idx: u32 = 0,
    submit_offset: u32 = 0,
    size: u32,
    pad: u32 = 0,
    nr_relocs: u32 = 0,
    /// Relocation array pointer, or the command stream address on a VM_BIND context.
    relocs_or_iova: u64 = 0,

    pub const buf = 0x0001;
    pub const ib_target_buf = 0x0002;
    pub const ctx_restore_buf = 0x0003;
};

pub const SubmitBo = extern struct {
    flags: u32,
    handle: u32,
    presumed: u64 = 0,

    pub const read = 0x0001;
    pub const write = 0x0002;
    pub const dump = 0x0004;
    pub const no_implicit = 0x0008;
};

pub const Submit = struct {
    pub const no_implicit = 0x80000000;
    pub const fence_fd_in = 0x40000000;
    pub const fence_fd_out = 0x20000000;
    pub const sudo = 0x10000000;
    pub const syncobj_in = 0x08000000;
    pub const syncobj_out = 0x04000000;
    pub const fence_sn_in = 0x02000000;
};

pub const GemSubmit = extern struct {
    flags: u32,
    fence: u32 = 0,
    nr_bos: u32 = 0,
    nr_cmds: u32 = 0,
    bos: u64 = 0,
    cmds: u64 = 0,
    fence_fd: i32 = -1,
    queueid: u32 = 0,
    in_syncobjs: u64 = 0,
    out_syncobjs: u64 = 0,
    nr_in_syncobjs: u32 = 0,
    nr_out_syncobjs: u32 = 0,
    syncobj_stride: u32 = @sizeOf(Syncobj),
    pad: u32 = 0,

    pub const req = iowr(0x06, GemSubmit);
};

pub const WaitFence = extern struct {
    fence: u32,
    flags: u32 = 0,
    timeout: Timespec = .{},
    queueid: u32 = 0,

    pub const boost = 0x00000001;
    pub const req = iow(0x07, WaitFence);
};

pub const Madv = struct {
    pub const willneed = 0;
    pub const dontneed = 1;
};

pub const GemMadvise = extern struct {
    handle: u32,
    madv: u32,
    retained: u32 = 0,

    pub const req = iowr(0x08, GemMadvise);
};

pub const SubmitQueue = extern struct {
    flags: u32 = 0,
    prio: u32 = 0,
    id: u32 = 0,

    pub const allow_preempt = 0x00000001;
    pub const vm_bind = 0x00000002;
    pub const req = iowr(0x0a, SubmitQueue);
};

pub const SubmitQueueClose = extern struct {
    id: u32,

    pub const req = iow(0x0b, u32);
};

pub const VmBindOp = extern struct {
    op: u32,
    handle: u32 = 0,
    obj_offset: u64 = 0,
    iova: u64,
    range: u64,
    flags: u32 = 0,
    pad: u32 = 0,

    pub const unmap = 0;
    pub const map = 1;
    pub const map_null = 2;
};

pub const VmBind = extern struct {
    flags: u32 = 0,
    nr_ops: u32,
    fence_fd: i32 = -1,
    queue_id: u32,
    in_syncobjs: u64 = 0,
    out_syncobjs: u64 = 0,
    nr_in_syncobjs: u32 = 0,
    nr_out_syncobjs: u32 = 0,
    syncobj_stride: u32 = @sizeOf(Syncobj),
    op_stride: u32 = @sizeOf(VmBindOp),
    ops: extern union {
        /// Used when nr_ops is 1.
        op: VmBindOp,
        /// Pointer to an operation array otherwise.
        array: u64,
    },

    pub const req = iowr(0x0d, VmBind);
};

comptime {
    const sizes = .{
        .{ GetParam, 24 },
        .{ GemNew, 16 },
        .{ GemInfo, 24 },
        .{ GemCpuPrep, 24 },
        .{ Syncobj, 16 },
        .{ SubmitReloc, 24 },
        .{ SubmitCmd, 32 },
        .{ SubmitBo, 16 },
        .{ GemSubmit, 72 },
        .{ WaitFence, 32 },
        .{ GemMadvise, 12 },
        .{ SubmitQueue, 12 },
        .{ VmBindOp, 40 },
    };
    for (sizes) |entry| {
        if (@sizeOf(entry[0]) != entry[1]) @compileError(@typeName(entry[0]) ++ " has the wrong size");
    }
}

test "GET_PARAM request number matches DRM_IOCTL_MSM_GET_PARAM" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0xc0186440), GetParam.req);
}

test "GEM_SUBMIT request number matches DRM_IOCTL_MSM_GEM_SUBMIT" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0xc0486446), GemSubmit.req);
}

test "SUBMITQUEUE_CLOSE takes a plain u32" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0x4004644b), SubmitQueueClose.req);
}

test "GET_PARAM defaults to the 3D pipe the kernel requires" {
    const request: GetParam = .{ .param = @backingInt(Param.chip_id) };
    try std.testing.expectEqual(@as(u32, 0x10), request.pipe);
}

test "SUBMITQUEUE_NEW request number matches DRM_IOCTL_MSM_SUBMITQUEUE_NEW" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0xc00c644a), SubmitQueue.req);
}
