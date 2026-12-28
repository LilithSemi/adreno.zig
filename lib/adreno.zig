//! Userspace driver for Qualcomm Adreno GPUs.

const std = @import("std");

pub const uapi = @import("adreno/uapi.zig");
pub const transport = @import("adreno/transport.zig");
pub const device = @import("adreno/device.zig");
pub const bo = @import("adreno/bo.zig");
pub const submit = @import("adreno/submit.zig");
pub const cmd = @import("adreno/cmd.zig");
pub const mmio = @import("adreno/hw/mmio.zig");
pub const cx = @import("adreno/hw/cx.zig");
pub const gmu_fw = @import("adreno/hw/gmu_fw.zig");
pub const hfi = @import("adreno/hw/hfi.zig");
pub const rscc = @import("adreno/hw/rscc.zig");
pub const cache = @import("adreno/hw/cache.zig");
pub const pagetable = @import("adreno/hw/pagetable.zig");
pub const smmu = @import("adreno/hw/smmu.zig");
pub const timer = @import("adreno/hw/timer.zig");
pub const gmu = @import("adreno/hw/gmu.zig");
pub const a7xx = @import("adreno/hw/a7xx.zig");
pub const gpu = @import("adreno/hw/gpu.zig");
pub const smc = @import("adreno/hw/smc.zig");
pub const zap = @import("adreno/hw/zap.zig");
pub const session = @import("adreno/hw/session.zig");

pub const Device = device.Device;
pub const Error = device.Error;

test {
    std.testing.refAllDecls(@This());
}
