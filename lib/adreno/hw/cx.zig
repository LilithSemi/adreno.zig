//! CX power domain and the GCC votes that go with it, for the X1E80100.
//! Each step is one function, so a caller can log between steps.

const mmio = @import("mmio.zig");

pub const gcc_base: usize = 0x100000;
pub const gpucc_base: usize = 0x3d90000;

pub const gcc = struct {
    pub const cfg_ahb: usize = 0x71004;
    pub const memnoc_gfx: usize = 0x71010;
    pub const snoc_dvm_gfx: usize = 0x71018;
};

pub const gpucc = struct {
    pub const cx_gdsc: usize = 0x9108;
    pub const cx_gdsc_status: usize = 0x953c;
    pub const smmu_vote: usize = 0x7000;
    pub const ahb_clk: usize = 0x911c;
};

pub const Error = error{Timeout};

const poll_limit = 200_000;

fn gccRead(offset: usize) u32 {
    return mmio.read32(gcc_base + offset);
}

fn gccWrite(offset: usize, value: u32) void {
    mmio.write32(gcc_base + offset, value);
}

pub fn gpuccRead(offset: usize) u32 {
    return mmio.read32(gpucc_base + offset);
}

fn gpuccWrite(offset: usize, value: u32) void {
    mmio.write32(gpucc_base + offset, value);
}

/// Bit 31 of a branch status word means the clock is off.
fn clockOff(value: u32) bool {
    return value & 0x8000_0000 != 0;
}

pub fn cfgAhbRunning() bool {
    return !clockOff(gccRead(gcc.cfg_ahb));
}

pub fn gdscState() u32 {
    return gpuccRead(gpucc.cx_gdsc);
}

pub fn gdscOn() bool {
    return gdscState() & 0x8000_0000 != 0;
}

/// Requests the CX GDSC on and waits for the power good bit.
pub fn powerOn() Error!void {
    gpuccWrite(gpucc.cx_gdsc, gpuccRead(gpucc.cx_gdsc) & ~@as(u32, 1));
    var count: u32 = 0;
    while (gpuccRead(gpucc.cx_gdsc_status) & 0x8000_0000 == 0) : (count += 1) {
        if (count == poll_limit) return error.Timeout;
    }
}

/// Votes for the clocks that sit behind the CX GDSC.
pub fn votesOn() void {
    gpuccWrite(gpucc.smmu_vote, 0x8000_0001);
    gccWrite(gcc.memnoc_gfx, 0x3);
    gccWrite(gcc.snoc_dvm_gfx, 0x8200_0001);
    gpuccWrite(gpucc.ahb_clk, 0x1);
}

pub fn clocksRunning() Error!void {
    var count: u32 = 0;
    while (clockOff(gccRead(gcc.memnoc_gfx)) or clockOff(gccRead(gcc.snoc_dvm_gfx))) : (count += 1) {
        if (count == poll_limit) return error.Timeout;
    }
}

/// Undoes votesOn in reverse order.
pub fn votesOff() void {
    gccWrite(gcc.snoc_dvm_gfx, 0);
    gccWrite(gcc.memnoc_gfx, 0x2);
    gpuccWrite(gpucc.smmu_vote, 0);
}

pub fn powerOff() Error!void {
    gpuccWrite(gpucc.cx_gdsc, gpuccRead(gpucc.cx_gdsc) | 1);
    var count: u32 = 0;
    while (gdscOn()) : (count += 1) {
        if (count == poll_limit) return error.Timeout;
    }
}

/// Puts the two GCC votes back to the values the firmware left.
pub fn restoreFirmwareVotes() void {
    gccWrite(gcc.memnoc_gfx, 0x3);
    gccWrite(gcc.snoc_dvm_gfx, 0x8200_0001);
}

pub const pll0: usize = 0x0000;
pub const pll1: usize = 0x1000;

pub const clk = struct {
    pub const gmu_cmd: usize = 0x9318;
    pub const gmu_cfg: usize = 0x931c;
    pub const hub_cmd: usize = 0x93ec;
    pub const hub_cfg: usize = 0x93f0;
    pub const cx_gmu: usize = 0x913c;
    pub const cxo: usize = 0x9144;
    pub const hub_cx_int: usize = 0x9148;
    pub const demet: usize = 0x900c;
    pub const ddrss_gpu_axi: usize = 0x7115c;
    pub const gpll0_vote: usize = 0x52000;
};

/// The word that stopped the last poll, for the caller to log.
pub var last_poll: u32 = 0;

pub fn gccReadWord(offset: usize) u32 {
    return gccRead(offset);
}

/// PLL1 is untouched when the firmware leaves its reset state.
pub fn pll1Pristine() bool {
    return gpuccRead(pll1) == 0x100 and gpuccRead(pll1 + 4) == 0;
}

fn parkGmuClock() void {
    gpuccWrite(clk.gmu_cmd, 0x8000_0002);
    gpuccWrite(clk.gmu_cfg, 0);
    gpuccWrite(clk.gmu_cmd, 0x13);
    gpuccWrite(clk.gmu_cmd, 0);
}

/// Writes the PLL configuration and parks the GMU clock source. Run with the CX GDSC off.
pub fn configure() void {
    gpuccWrite(pll0 + 0x04, 0x29);
    gpuccWrite(pll0 + 0x08, 0xa000);
    gpuccWrite(pll0 + 0x14, 0x0824_0800);
    gpuccWrite(pll0 + 0x18, 0x0500_8001);
    gpuccWrite(pll0 + 0x10, 0x0200_0000);
    _ = gpuccRead(pll0);
    gpuccWrite(pll0 + 0x30, 0);
    gpuccWrite(pll0, 0x4);

    gpuccWrite(pll1 + 0x10, 0x0044_0016);
    gpuccWrite(pll1 + 0x14, 0x0000_eaaa);
    gpuccWrite(pll1 + 0x20, 0x2048_5699);
    gpuccWrite(pll1 + 0x24, 0x0018_2261);
    gpuccWrite(pll1 + 0x28, 0x82aa_299c);
    gpuccWrite(pll1 + 0x1c, 0x5);
    gpuccWrite(pll1 + 0x30, 0x3);
    gpuccWrite(pll1 + 0x34, 0x9000);
    gpuccWrite(pll1 + 0x38, 0x34);
    gpuccWrite(pll1 + 0x04, 0);
    gpuccWrite(pll1, 0x104);
    parkGmuClock();
}

fn pollEquals(offset: usize, mask: u32, want: u32) Error!void {
    var count: u32 = 0;
    while (true) : (count += 1) {
        last_poll = gpuccRead(offset);
        if (last_poll & mask == want) return;
        if (count == poll_limit) return error.Timeout;
    }
}

/// The clocks in front of the GMU. Needs the CX GDSC and the votes on.
pub fn clocksOn() Error!void {
    gpuccWrite(pll1 + 0x14, 0xeaab);
    gpuccWrite(pll1, 0x4004);
    _ = gpuccRead(pll1);
    gpuccWrite(pll1, 0x2004);
    gpuccWrite(pll1, 0x104);

    gccWrite(clk.gpll0_vote, gccRead(clk.gpll0_vote) | 0x8000);
    gpuccWrite(clk.hub_cfg, 0x505);
    gpuccWrite(clk.hub_cmd, 0x11);
    try pollEquals(clk.hub_cmd, 0xffff_ffff, 0);

    gpuccWrite(pll1 + 4, 1);
    try pollEquals(pll1, 0xc000_0004, 0xc000_0004);
    gpuccWrite(pll1 + 0x18, 7);
    gpuccWrite(pll1, 0xc000_0005);

    gpuccWrite(clk.gmu_cmd, 0x2);
    gpuccWrite(clk.gmu_cfg, 0x303);
    gpuccWrite(clk.gmu_cmd, 0x13);
    try pollEquals(clk.gmu_cmd, 0x1, 0);
    gpuccWrite(clk.gmu_cmd, 0);

    gpuccWrite(clk.cx_gmu, gpuccRead(clk.cx_gmu) | 1);
    gpuccWrite(clk.cxo, 0x8000_0001);
    gccWrite(clk.ddrss_gpu_axi, 0x0030_0003);
    gpuccWrite(clk.hub_cx_int, gpuccRead(clk.hub_cx_int) | 1);
    gpuccWrite(clk.demet, gpuccRead(clk.demet) | 1);
}

/// Waits for bit 31 of a branch word to clear.
pub fn branchUp(offset: usize, in_gcc: bool) bool {
    var count: u32 = 0;
    while (count < poll_limit) : (count += 1) {
        const value = if (in_gcc) gccRead(offset) else gpuccRead(offset);
        if (!clockOff(value)) return true;
    }
    return false;
}

/// Undoes clocksOn in the order of a normal power off.
pub fn clocksOff() void {
    gpuccWrite(clk.cxo, 0);
    gccWrite(clk.ddrss_gpu_axi, 0x0030_0003);
    parkGmuClock();
    gpuccWrite(pll1, 0xe000_0004);
    gpuccWrite(pll1 + 0x18, 0);
    gpuccWrite(pll1 + 4, 0);
    gccWrite(clk.gpll0_vote, gccRead(clk.gpll0_vote) & ~@as(u32, 0x8000));
}

const gpll0_gpu_bit: u32 = 1 << 20;

/// Sets the GPLL0 GPU vote bit when it is clear. Returns true when this call set it.
pub fn gpllVoteOn() bool {
    const value = gccRead(clk.gpll0_vote);
    if (value & gpll0_gpu_bit != 0) return false;
    gccWrite(clk.gpll0_vote, value | gpll0_gpu_bit);
    return true;
}

pub fn gpllVoteOff() void {
    gccWrite(clk.gpll0_vote, gccRead(clk.gpll0_vote) & ~gpll0_gpu_bit);
}

pub fn axiOff() void {
    gccWrite(clk.ddrss_gpu_axi, 0x0030_0002);
}

/// Forces the GX GDSC off after the GMU stopped. Does nothing when it is off.
pub fn gxGdscForceOff() Error!void {
    const gx_gdsc: usize = 0x905c;
    const value = gpuccRead(gx_gdsc);
    if (value & 0x8000_0000 == 0) return;
    gpuccWrite(gx_gdsc, value | 1);
    try pollEquals(gx_gdsc, 0x8000_0000, 0);
    gpuccWrite(0x9504, gpuccRead(0x9504) | 1);
}
