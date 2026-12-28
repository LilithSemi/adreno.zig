//! GPU SMMU setup for the GMU stream, stream id 5 through context bank 1.

const mmio = @import("mmio.zig");
const timer = @import("timer.zig");

pub const base: usize = 0x03da0000;
const gr1 = base + 0x1000;
const cb1 = base + 0x20000 + 0x1000;

const scr0 = base + 0x0;
const sgfsr = base + 0x48;
const tlbiallnsnh = base + 0x68;
const tlbiallh = base + 0x6c;
const tlbgsync = base + 0x70;
const tlbgstatus = base + 0x74;
const smr2 = base + 0x800 + 8;
const s2cr2 = base + 0xc00 + 8;
const cbar1 = gr1 + 4;
const cba2r1 = gr1 + 0x800 + 4;

const cb = struct {
    const sctlr = cb1 + 0x0;
    const actlr = cb1 + 0x4;
    const tcr2 = cb1 + 0x10;
    const ttbr0 = cb1 + 0x20;
    const ttbr1 = cb1 + 0x28;
    const tcr = cb1 + 0x30;
    const mair0 = cb1 + 0x38;
    const mair1 = cb1 + 0x3c;
    const fsr = cb1 + 0x58;
};

const fsr_clear: u32 = 0xc00001fe;

pub const Error = error{Timeout};

pub const Saved = struct {
    scr0: u32,
    smr2: u32,
    s2cr2: u32,
    cbar1: u32,
    cba2r1: u32,
};

pub fn save() Saved {
    return .{
        .scr0 = mmio.read(u32, scr0),
        .smr2 = mmio.read(u32, smr2),
        .s2cr2 = mmio.read(u32, s2cr2),
        .cbar1 = mmio.read(u32, cbar1),
        .cba2r1 = mmio.read(u32, cba2r1),
    };
}

fn write64(address: usize, value: u64) void {
    mmio.write(u32, address, @truncate(value));
    mmio.write(u32, address + 4, @intCast(value >> 32));
}

fn sync() Error!void {
    mmio.write(u32, tlbgsync, 0);
    const limit = timer.deadline(1000);
    while (mmio.read(u32, tlbgstatus) & 1 != 0) {
        if (timer.expired(limit)) return error.Timeout;
    }
}

/// Programs context bank 1 with a table at the given physical address.
pub fn program(table: u64) Error!void {
    mmio.write(u32, sgfsr, 0);
    mmio.write(u32, cb.sctlr, 0);
    mmio.write(u32, cb.fsr, fsr_clear);
    mmio.write(u32, smr2, 0x8000_0005);
    mmio.write(u32, s2cr2, 1);
    mmio.write(u32, cba2r1, 1);
    mmio.write(u32, cbar1, 0x0001_f300);
    mmio.write(u32, cb.tcr2, 0x0003_8012);
    mmio.write(u32, cb.tcr, 0x0080_3510);
    write64(cb.ttbr0, table | (@as(u64, 1) << 48));
    write64(cb.ttbr1, 0x0001_0000_0000_0000);
    mmio.write(u32, cb.mair0, 0xf404_ff44);
    mmio.write(u32, cb.mair1, 0xffff_ffff);
    mmio.write(u32, cb.sctlr, 0x1167);
    mmio.write(u32, cb.fsr, fsr_clear);
    mmio.write(u32, cb.actlr, 0x303);
    mmio.write(u32, tlbiallh, 0xffff_ffff);
    mmio.write(u32, tlbiallnsnh, 0xffff_ffff);
    try sync();
    mmio.write(u32, scr0, 0x002b_1c36);
}

pub fn detach() void {
    mmio.write(u32, s2cr2, 0x0002_0000);
    mmio.write(u32, smr2, 0);
}

pub fn disableBank() void {
    mmio.write(u32, cb.sctlr, 0);
    mmio.write(u32, cb.fsr, fsr_clear);
}

pub fn flush() Error!void {
    mmio.write(u32, tlbiallh, 0xffff_ffff);
    mmio.write(u32, tlbiallnsnh, 0xffff_ffff);
    try sync();
}

pub const Readback = struct {
    scr0: u32,
    smr2: u32,
    s2cr2: u32,
    cbar1: u32,
    cba2r1: u32,
    sctlr: u32,
    tcr: u32,
    ttbr0_lo: u32,
    ttbr0_hi: u32,
    ttbr1_hi: u32,
    mair0: u32,
    actlr: u32,
    fsr: u32,
};

pub fn readback() Readback {
    return .{
        .scr0 = mmio.read(u32, scr0),
        .smr2 = mmio.read(u32, smr2),
        .s2cr2 = mmio.read(u32, s2cr2),
        .cbar1 = mmio.read(u32, cbar1),
        .cba2r1 = mmio.read(u32, cba2r1),
        .sctlr = mmio.read(u32, cb.sctlr),
        .tcr = mmio.read(u32, cb.tcr),
        .ttbr0_lo = mmio.read(u32, cb.ttbr0),
        .ttbr0_hi = mmio.read(u32, cb.ttbr0 + 4),
        .ttbr1_hi = mmio.read(u32, cb.ttbr1 + 4),
        .mair0 = mmio.read(u32, cb.mair0),
        .actlr = mmio.read(u32, cb.actlr),
        .fsr = mmio.read(u32, cb.fsr),
    };
}

pub const Fault = struct {
    sgfsr: u32,
    fsr: u32,
    far_lo: u32,
    far_hi: u32,
    fsynr0: u32,
};

pub fn fault() Fault {
    return .{
        .sgfsr = mmio.read(u32, sgfsr),
        .fsr = mmio.read(u32, cb.fsr),
        .far_lo = mmio.read(u32, cb1 + 0x60),
        .far_hi = mmio.read(u32, cb1 + 0x64),
        .fsynr0 = mmio.read(u32, cb1 + 0x68),
    };
}

const cb0 = base + 0x20000;
const smr0 = base + 0x800;
const smr1 = base + 0x804;
const s2cr0 = base + 0xc00;
const s2cr1 = base + 0xc04;
const cbar0 = gr1;
const cba2r0 = gr1 + 0x800;

/// Programs context bank 0, for the GPU streams 0 and 1, with a kernel table in TTBR1.
/// Run before `program`, which flushes the TLB and enables the unit.
pub fn programGpu(kernel_table: u64) void {
    mmio.write(u32, cb0 + 0x0, 0);
    mmio.write(u32, cb0 + 0x58, fsr_clear);
    mmio.write(u32, s2cr0, 0);
    mmio.write(u32, smr0, 0x8000_0000);
    mmio.write(u32, s2cr1, 0);
    mmio.write(u32, smr1, 0x8000_0001);
    mmio.write(u32, cba2r0, 1);
    mmio.write(u32, cbar0, 0x0001_f300);
    mmio.write(u32, cb0 + 0x10, 0x0003_8012);
    mmio.write(u32, cb0 + 0x30, 0xb510_0080);
    write64(cb0 + 0x20, 0);
    write64(cb0 + 0x28, kernel_table);
    mmio.write(u32, cb0 + 0x38, 0xf404_ff44);
    mmio.write(u32, cb0 + 0x3c, 0xffff_ffff);
    mmio.write(u32, cb0 + 0x0, 0x1167);
    mmio.write(u32, cb0 + 0x58, fsr_clear);
    mmio.write(u32, cb0 + 0x4, 0x303);
}

pub fn detachGpu() void {
    mmio.write(u32, s2cr0, 0x0002_0000);
    mmio.write(u32, smr0, 0);
    mmio.write(u32, s2cr1, 0x0002_0000);
    mmio.write(u32, smr1, 0);
}

pub fn disableGpuBank() void {
    mmio.write(u32, cb0 + 0x0, 0);
    mmio.write(u32, cb0 + 0x58, fsr_clear);
}

pub const GpuFault = struct { sctlr: u32, fsr: u32, far_lo: u32, far_hi: u32, fsynr0: u32 };

pub fn gpuFault() GpuFault {
    return .{
        .sctlr = mmio.read(u32, cb0),
        .fsr = mmio.read(u32, cb0 + 0x58),
        .far_lo = mmio.read(u32, cb0 + 0x60),
        .far_hi = mmio.read(u32, cb0 + 0x64),
        .fsynr0 = mmio.read(u32, cb0 + 0x68),
    };
}
