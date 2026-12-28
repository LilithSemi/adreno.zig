//! GMU start and forced stop. Register numbers are word offsets from the GPU base.

const std = @import("std");
const mmio = @import("mmio.zig");
const timer = @import("timer.zig");
const rscc = @import("rscc.zig");
const gmu_fw = @import("gmu_fw.zig");

pub const base: usize = 0x03d00000;
pub const cx_mem_e4: usize = 0x03d9e0e4;

pub const reg = struct {
    pub const itcm: u32 = 0x1b400;
    pub const dtcm: u32 = 0x1c400;
    pub const fw_version: u32 = 0x1d3f8;
    pub const icache: u32 = 0x1f400;
    pub const dcache: u32 = 0x1f401;
    pub const sys_bus: u32 = 0x1f40f;
    pub const sysreset: u32 = 0x1f800;
    pub const boot_config: u32 = 0x1f801;
    pub const fw_init_result: u32 = 0x1f81c;
    pub const cm3_cfg: u32 = 0x1f82d;
    pub const keepalive: u32 = 0x1f8c3;
    pub const fal: u32 = 0x1f8f0;
    pub const falnext: u32 = 0x1f8f1;
    pub const hfi_qtbl_info: u32 = 0x1f984;
    pub const hfi_qtbl_addr: u32 = 0x1f985;
    pub const gmu2host_mask: u32 = 0x1f993;
    pub const general_8: u32 = 0x1f9cd;
    pub const general_9: u32 = 0x1f9ce;
    pub const general_10: u32 = 0x1f9cf;
    pub const ao_intr_clr: u32 = 0x23b04;
    pub const ao_intr_mask: u32 = 0x23b06;
    pub const rscc_req: u32 = 0x23b07;
    pub const fence_ctrl: u32 = 0x23b10;
    pub const fence_range: u32 = 0x23b11;
    pub const fence_status: u32 = 0x23b13;
    pub const fence_clr: u32 = 0x23b14;
    pub const gbif_qsb_side0: u32 = 0x3c03;
    pub const power_counter_enable: u32 = 0x1f840;
    pub const power_counter_select_0: u32 = 0x1f841;
    pub const power_counter_select_1: u32 = 0x1f842;
    pub const cgc_mode: u32 = 0x23b09;
    pub const cgc_delay: u32 = 0x23b0a;
    pub const cgc_hyst: u32 = 0x23b0b;
    pub const cx_busy_status: u32 = 0x23b0c;
    pub const cx_busy_mask: u32 = 0x23b0e;
    pub const gbif_scache0: u32 = 0x3c01;
    pub const gbif_scache1: u32 = 0x3c02;
    pub const host2gmu_intr_set: u32 = 0x1f994;
    pub const gmu2host_intr_clr: u32 = 0x1f991;
    pub const gmu2host_intr_info: u32 = 0x1f992;
    pub const hfi_ctrl_status: u32 = 0x1f980;
    pub const hfi_ctrl_init: u32 = 0x1f986;
    pub const sptprac_status: u32 = 0x1f8d0;
    pub const rpmh_state: u32 = 0x1f8ec;
    pub const rbbm_gbif_halt: u32 = 0x16;
    pub const rbbm_gbif_halt_ack: u32 = 0x17;
    pub const rbbm_sw_reset: u32 = 0x43;
    pub const rbbm_status: u32 = 0x210;
    pub const gbif_halt: u32 = 0x3c45;
    pub const gbif_halt_ack: u32 = 0x3c46;
};

pub const itcm_end: u32 = 0x4000;
pub const dtcm_base: u32 = 0x1000_4000;
pub const dtcm_end: u32 = 0x1000_8000;
pub const hfi_table: u32 = 0x6000_8000;
pub const hfi_queue_words = 1024;
pub const queue_count = 3;
pub const table_words = 6 + queue_count * 12;

pub const Error = error{ Timeout, BadBlock };

pub fn read(word: u32) u32 {
    return mmio.read(u32, base + @as(usize, word) * 4);
}

pub fn write(word: u32, value: u32) void {
    mmio.write(u32, base + @as(usize, word) * 4, value);
}

/// Clears and masks the host interrupts. First access to the GMU window.
pub fn unmask() void {
    write(reg.ao_intr_clr, 0xffff_ffff);
    write(reg.ao_intr_mask, 0xffff_ffd6);
}

/// Opens the TCM windows. The TCM copy must come after this.
pub fn openTcm() u32 {
    const before = mmio.read(u32, cx_mem_e4);
    write(reg.falnext, 1);
    write(reg.fal, 1);
    mmio.write(u32, cx_mem_e4, 1);
    return before;
}

/// Copies one image block into a TCM window with aligned 32 bit stores.
/// Returns false when the block belongs to neither TCM.
pub fn copyTcm(block: gmu_fw.Block) bool {
    const end = @as(u64, block.address) + block.size;
    var window: u32 = undefined;
    var offset: u32 = undefined;
    if (end <= itcm_end) {
        window = reg.itcm;
        offset = block.address;
    } else if (block.address >= dtcm_base and end <= dtcm_end) {
        window = reg.dtcm;
        offset = block.address - dtcm_base;
    } else return false;

    var index: usize = 0;
    while (index < block.data.len) : (index += 4) {
        var bytes: [4]u8 = @splat(0);
        const chunk = block.data[index..@min(block.data.len, index + 4)];
        @memcpy(bytes[0..chunk.len], chunk);
        write(window + (offset + @as(u32, @intCast(index))) / 4, std.mem.readInt(u32, &bytes, .little));
    }
    return true;
}

/// Fills the HFI queue table that the GMU reads at start.
pub fn initQueueTable(words: *[table_words]u32) void {
    @memset(words, 0);
    words[1] = table_words * 4;
    words[2] = 6;
    words[3] = 12;
    words[4] = queue_count;
    words[5] = queue_count;
    for (0..queue_count) |queue| {
        const header = words[6 + queue * 12 ..][0..12];
        header[0] = 1;
        header[1] = hfi_table + 0x1000 * @as(u32, @intCast(queue + 1));
        header[2] = 0xa00 + @as(u32, @intCast(queue));
        header[3] = hfi_queue_words;
        header[6] = 1;
        header[7] = 1;
        header[8] = 1;
    }
}

pub const Started = struct {
    fw_version: u32,
    general_9: u32,
    cm3_cfg: u32,
};

/// Steps 3 to 13 of the start. Returns after the firmware reports init done.
pub fn boot(log_address: u32) Error!Started {
    const version = read(reg.fw_version);
    write(reg.fw_init_result, 0);
    write(reg.boot_config, 2);
    write(reg.hfi_qtbl_addr, hfi_table);
    write(reg.hfi_qtbl_info, 1);
    write(reg.fence_range, 0x80c8_08a0);
    write(reg.cm3_cfg, 0x4052);
    write(reg.general_10, 0x0705_0001);
    write(reg.general_8, log_address | 3);
    for (0..4) |side| write(reg.gbif_qsb_side0 + @as(u32, @intCast(side)), 0x0007_1620);
    write(reg.sys_bus, 1);
    write(reg.icache, 1);
    write(reg.dcache, 1);
    write(reg.sysreset, 1);
    write(reg.general_9, 0);
    write(reg.sysreset, 0);

    const limit = timer.deadline(200_000);
    while (read(reg.fw_init_result) != 0x100) {
        if (timer.expired(limit)) return error.Timeout;
    }
    return .{ .fw_version = version, .general_9 = read(reg.general_9), .cm3_cfg = read(reg.cm3_cfg) };
}

fn waitFor(word: u32, mask: u32, want: u32, microseconds: u64) Error!void {
    const limit = timer.deadline(microseconds);
    while (read(word) & mask != want) {
        if (timer.expired(limit)) return error.Timeout;
    }
}

pub fn startHfi() Error!void {
    write(reg.hfi_ctrl_init, 1);
    try waitFor(reg.hfi_ctrl_status, 1, 1, 10_000);
}

/// Asks the GMU to power GX and waits for the grant.
pub fn oobRequest() Error!void {
    write(reg.host2gmu_intr_set, 1 << 30);
    try waitFor(reg.gmu2host_intr_info, 1 << 31, 1 << 31, 100_000);
    write(reg.gmu2host_intr_clr, 1 << 31);
}

pub fn oobRelease() void {
    write(reg.host2gmu_intr_set, 1 << 31);
}

/// Halts the bus of the GX side. Only valid while GX is powered.
pub fn rbbmHalt() Error!void {
    write(reg.rbbm_gbif_halt, 1);
    try waitFor(reg.rbbm_gbif_halt_ack, 1, 1, 10_000);
}

/// Masks the interrupts and holds the CM3 in reset. First part of the forced stop.
pub fn stopCm3() void {
    write(reg.keepalive, 0);
    write(reg.ao_intr_mask, 0xffff_ffff);
    write(reg.gmu2host_mask, 0xffff_ffff);
    write(reg.falnext, 1);
    write(reg.fence_clr, 7);
    write(reg.fence_ctrl, 0);
    write(reg.sysreset, 1);
}

/// Requests a bus halt of the given kind and waits for the acknowledge bit.
pub fn gbifHalt(request: u32, ack_bit: u32) Error!void {
    write(reg.gbif_halt, request);
    const limit = timer.deadline(10_000);
    while (read(reg.gbif_halt_ack) & ack_bit == 0) {
        if (timer.expired(limit)) return error.Timeout;
    }
}

pub fn gbifRelease() void {
    write(reg.gbif_halt, 0);
}

/// The RSCC handshake that precedes the clock power off.
pub fn rsccHandshake() Error!void {
    write(reg.rscc_req, 1);
    const status = rscc.rscc_base + 0x10;
    const limit = timer.deadline(10_000);
    var result: Error!void = {};
    while (mmio.read(u32, status) & (1 << 16) == 0) {
        if (timer.expired(limit)) {
            result = error.Timeout;
            break;
        }
    }
    write(reg.rscc_req, 0);
    return result;
}

test "queue table matches the layout" {
    var words: [table_words]u32 = undefined;
    initQueueTable(&words);
    try std.testing.expectEqual(@as(u32, 168), words[1]);
    try std.testing.expectEqual(@as(u32, 0x6000_9000), words[7]);
    try std.testing.expectEqual(@as(u32, 0xa02), words[6 + 24 + 2]);
    try std.testing.expectEqual(@as(u32, 1), words[6 + 12 + 8]);
}
